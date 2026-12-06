#!/usr/bin/env bash
set -euo pipefail

# Install the AMDGPU warm-reboot workaround for systemd.
# The service arms at boot and requests high performance when stopped.
# An orderly reboot or poweroff runs the same stop hook as a manual stop.

# Check privileges and the init system before touching system files.
if [[ "${EUID}" -ne 0 ]]; then
    echo "Please run this script with sudo or as root."
    exit 1
fi

if ! command -v systemctl >/dev/null 2>&1; then
    echo "systemctl not found. This installer expects a systemd-based distro."
    exit 1
fi

HELPER=/usr/local/bin/amdgpu-pre-reboot.sh
CONFIG=/etc/amdgpu-pre-reboot.conf
UNIT=/etc/systemd/system/amdgpu-pre-reboot.service

# Optional override for unattended installation.
#   sudo AMDGPU_PCI_BDF=0000:03:00.0 ./install-amdgpu-warm-reboot-systemd.sh
OVERRIDE_BDF="${AMDGPU_PCI_BDF:-}"

# Accept full PCI addresses so the selected device can be saved unambiguously.
is_valid_bdf() {
    [[ "$1" =~ ^[[:xdigit:]]{4}:[[:xdigit:]]{2}:[[:xdigit:]]{2}\.[0-7]$ ]]
}

# List AMDGPU devices that expose the power control, with VRAM for identification.
find_amdgpu_candidates() {
    local power_path device_dir driver_path bdf vendor vram

    shopt -s nullglob
    for power_path in /sys/class/drm/card*/device/power_dpm_force_performance_level; do
        device_dir="$(dirname "$power_path")"
        driver_path="$device_dir/driver"

        [[ -L "$driver_path" ]] || continue
        [[ "$(basename "$(readlink -f "$driver_path")")" == "amdgpu" ]] || continue

        vendor=""
        [[ -r "$device_dir/vendor" ]] && read -r vendor < "$device_dir/vendor"
        [[ "$vendor" == "0x1002" ]] || continue

        bdf="$(basename "$(readlink -f "$device_dir")")"
        is_valid_bdf "$bdf" || continue

        vram=0
        if [[ -r "$device_dir/mem_info_vram_total" ]]; then
            read -r vram < "$device_dir/mem_info_vram_total" || vram=0
            [[ "$vram" =~ ^[0-9]+$ ]] || vram=0
        fi

        printf '%s\t%s\t%s\n' "$vram" "$bdf" "$power_path"
    done
}

mapfile -t CANDIDATES < <(find_amdgpu_candidates)

if (( ${#CANDIDATES[@]} == 0 )); then
    cat >&2 <<'EOF'
No usable AMDGPU power-control device was found.
Expected a writable driver interface at:
  /sys/class/drm/card*/device/power_dpm_force_performance_level

Install/run this only while amdgpu is loaded and the GPU is in a healthy state.
EOF
    exit 1
fi

# Show the numbered list. PCI model names are optional because lspci may be absent.
echo "Detected AMDGPU devices:"
for index in "${!CANDIDATES[@]}"; do
    IFS=$'\t' read -r vram bdf power_path <<< "${CANDIDATES[index]}"

    description=""
    if command -v lspci >/dev/null 2>&1; then
        description="$(LC_ALL=C lspci -D -s "$bdf" 2>/dev/null)" || description=""
        description="${description#*: }"
    fi

    vram_label=unknown
    if (( vram > 0 )); then
        vram_gib="$(LC_NUMERIC=C awk -v bytes="$vram" 'BEGIN { printf "%.1f", bytes / 1073741824 }')"
        vram_label="$vram_gib GiB"
    fi

    printf '  %s) %s%s  VRAM: %s  (%s)\n' \
        "$((index + 1))" "$bdf" "${description:+  $description}" "$vram_label" "$power_path"
done

# Resolve an explicit override, a single candidate, or an interactive choice.
selected_candidate=""
if [[ -n "$OVERRIDE_BDF" ]]; then
    if ! is_valid_bdf "$OVERRIDE_BDF"; then
        echo "Invalid AMDGPU_PCI_BDF: $OVERRIDE_BDF" >&2
        echo "Expected a PCI address such as 0000:03:00.0" >&2
        exit 1
    fi

    for candidate in "${CANDIDATES[@]}"; do
        IFS=$'\t' read -r _vram bdf _power_path <<< "$candidate"
        if [[ "$bdf" == "${OVERRIDE_BDF,,}" ]]; then
            selected_candidate="$candidate"
            break
        fi
    done

    if [[ -z "$selected_candidate" ]]; then
        echo "Requested AMDGPU device $OVERRIDE_BDF was not found among the detected devices." >&2
        exit 1
    fi
elif (( ${#CANDIDATES[@]} == 1 )); then
    selected_candidate="${CANDIDATES[0]}"
else
    if [[ ! -t 0 ]]; then
        echo "Multiple AMD GPUs were detected. Run interactively or set AMDGPU_PCI_BDF to a listed address." >&2
        exit 1
    fi

    while [[ -z "$selected_candidate" ]]; do
        printf 'Select an AMD GPU by number, or q to cancel: ' >&2
        if ! read -r choice || [[ "$choice" == [qQ] ]]; then
            echo "Installation cancelled." >&2
            exit 1
        fi

        for index in "${!CANDIDATES[@]}"; do
            if [[ "$choice" == "$((index + 1))" ]]; then
                selected_candidate="${CANDIDATES[index]}"
                break
            fi
        done

        if [[ -z "$selected_candidate" ]]; then
            echo "Enter a listed number." >&2
        fi
    done
fi

IFS=$'\t' read -r _vram TARGET_BDF TARGET_POWER_PATH <<< "$selected_candidate"

echo
echo "Selected AMDGPU device: $TARGET_BDF"
echo "Power-control path:     $TARGET_POWER_PATH"

if [[ ! -w "$TARGET_POWER_PATH" ]]; then
    echo "Selected AMDGPU power-control path is not writable: $TARGET_POWER_PATH" >&2
    exit 1
fi

echo "Installing AMDGPU pre-reboot power-state hook..."

# Install the saved PCI address, runtime helper, and service definition.
install -d -m 0755 /usr/local/bin
install -d -m 0755 /etc/systemd/system

cat > "$CONFIG" <<EOF
# Generated by install-amdgpu-warm-reboot-systemd.sh
# PCI BDF of the Radeon that should be prepared before a warm reboot.
AMDGPU_PCI_BDF='$TARGET_BDF'
EOF
chmod 0644 "$CONFIG"

# Write the helper used for policy checks and shutdown preparation.
cat > "$HELPER" <<'EOF'
#!/usr/bin/env bash
set -u

CONFIG=/etc/amdgpu-pre-reboot.conf

usage() {
    echo "Usage: $0 --check | --prepare" >&2
    exit 2
}

# Load the saved PCI address before looking for the device in sysfs.
if [[ ! -r "$CONFIG" ]]; then
    echo "Missing configuration: $CONFIG" >&2
    exit 1
fi

# The config file is root-owned and generated by the installer.
# shellcheck disable=SC1091
source "$CONFIG"

if [[ -z "${AMDGPU_PCI_BDF:-}" ]] || \
   [[ ! "$AMDGPU_PCI_BDF" =~ ^[[:xdigit:]]{4}:[[:xdigit:]]{2}:[[:xdigit:]]{2}\.[0-7]$ ]]; then
    echo "Invalid AMDGPU_PCI_BDF in $CONFIG" >&2
    exit 1
fi

# Resolve the PCI address again because DRM card numbers can change across boots.
find_target_power_path() {
    local power_path device_dir driver_path vendor bdf

    shopt -s nullglob
    for power_path in /sys/class/drm/card*/device/power_dpm_force_performance_level; do
        device_dir="$(dirname "$power_path")"
        driver_path="$device_dir/driver"

        [[ -L "$driver_path" ]] || continue
        [[ "$(basename "$(readlink -f "$driver_path")")" == "amdgpu" ]] || continue

        vendor=""
        [[ -r "$device_dir/vendor" ]] && read -r vendor < "$device_dir/vendor"
        [[ "$vendor" == "0x1002" ]] || continue

        bdf="$(basename "$(readlink -f "$device_dir")")"
        if [[ "$bdf" == "$AMDGPU_PCI_BDF" ]]; then
            printf '%s\n' "$power_path"
            return 0
        fi
    done

    return 1
}

POWER_PATH="$(find_target_power_path)" || {
    echo "AMDGPU device $AMDGPU_PCI_BDF is not available in sysfs." >&2
    exit 1
}

# Keep installation checks read-only. The shutdown action writes the performance level.
case "${1:-}" in
    --check)
        if [[ ! -r "$POWER_PATH" ]]; then
            echo "Cannot read $POWER_PATH" >&2
            exit 1
        fi
        read -r current < "$POWER_PATH"
        echo "AMDGPU $AMDGPU_PCI_BDF is available; performance level: $current"
        ;;

    --prepare)
        if [[ ! -w "$POWER_PATH" ]]; then
            echo "Cannot write $POWER_PATH" >&2
            exit 1
        fi

        read -r before < "$POWER_PATH" || before="unknown"
        echo "Preparing AMDGPU $AMDGPU_PCI_BDF for shutdown/reboot (current: $before)"

        if ! printf '%s\n' high > "$POWER_PATH"; then
            echo "Failed to set high performance level on $AMDGPU_PCI_BDF" >&2
            exit 1
        fi

        # Poll for the reported performance policy before continuing shutdown.
        current=""
        for _ in 1 2 3 4 5; do
            read -r current < "$POWER_PATH" || current=""
            [[ "$current" == "high" ]] && break
            sleep 0.1
        done

        if [[ "$current" != "high" ]]; then
            echo "AMDGPU did not report 'high' after the request (reported: ${current:-unreadable})." >&2
            exit 1
        fi

        # Give the GPU one second to settle before shutdown continues.
        sleep 1
        echo "AMDGPU $AMDGPU_PCI_BDF prepared successfully (performance level: high)."
        ;;

    *)
        usage
        ;;
esac
EOF
chmod 0755 "$HELPER"

cat > "$UNIT" <<'EOF'
[Unit]
Description=Prepare AMDGPU power state before shutdown or warm reboot
# Keep the unit active during normal uptime.  On shutdown, its conflict/order
# against shutdown.target causes systemd to stop it first, which runs ExecStop
# while the normal userspace/sysfs environment is still available.
Conflicts=shutdown.target
Before=shutdown.target

[Service]
Type=oneshot
ExecStart=/usr/bin/true
ExecStop=/usr/local/bin/amdgpu-pre-reboot.sh --prepare
RemainAfterExit=yes
TimeoutStopSec=5s

[Install]
WantedBy=multi-user.target
EOF

# Remove the two units installed by older revisions of this script.  They are
# no longer wanted: the boot unit pinned the GPU high for the whole session,
# and the shutdown unit tried to start too late in the shutdown transaction.
systemctl disable amdgpu-force-high-boot.service >/dev/null 2>&1 || true
systemctl disable amdgpu-force-high-shutdown.service >/dev/null 2>&1 || true
rm -f /etc/systemd/system/amdgpu-force-high-boot.service
rm -f /etc/systemd/system/amdgpu-force-high-shutdown.service

# The old helper is not used by the new service.
rm -f /usr/local/bin/force-amdgpu-high.sh

systemctl daemon-reload

# Validate the helper without changing the power state.
echo
echo "Checking selected GPU without modifying its DPM state..."
"$HELPER" --check

if command -v systemd-analyze >/dev/null 2>&1; then
    systemd-analyze verify "$UNIT"
fi

# Enable future boots and arm the hook for the current session.
systemctl enable amdgpu-pre-reboot.service >/dev/null
if ! systemctl is-active --quiet amdgpu-pre-reboot.service; then
    systemctl start amdgpu-pre-reboot.service
fi

echo
echo "Installed and enabled: amdgpu-pre-reboot.service"
systemctl --no-pager --full status amdgpu-pre-reboot.service || true

echo
cat <<'EOF'
What this fix does:
  * Normal uptime: leaves AMDGPU dynamic power management alone.
  * Reboot/shutdown: requests performance_level=high immediately before the
    shutdown transaction advances, then waits one second for the state to settle.
  * Next boot: does not force high; amdgpu is free to return to its normal
    automatic power-management policy.

Useful commands:
  sudo /usr/local/bin/amdgpu-pre-reboot.sh --check
  sudo journalctl -u amdgpu-pre-reboot.service -b -1

Important limitation:
  This is a preventive pre-reboot hook.  It cannot repair a GPU that is already
  wedged before amdgpu/sysfs becomes usable on the next boot.  A true cold power
  cycle may still be required for that state.
EOF
