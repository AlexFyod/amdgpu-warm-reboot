#!/usr/bin/env bash
set -euo pipefail

# Install the AMDGPU warm-reboot workaround for systemd.
# The service arms at boot and requests a GPU policy when stopped.
# An orderly reboot or poweroff runs the same stop hook as a manual stop.

if (( $# > 1 )) || [[ $# == 1 && $1 != --cross-os && $1 != --no-cross-os ]]; then
    echo "Usage: $0 [--cross-os | --no-cross-os]" >&2
    exit 2
fi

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
#   sudo AMDGPU_PCI_BDF=0000:03:00.0 ./install-amdgpu-warm-reboot-systemd.sh --cross-os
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
    IFS=$'\t' read -r vram bdf _power_path <<< "${CANDIDATES[index]}"

    # The chip name can cover several models. Prefer a named board when known.
    model="AMD GPU"
    board=""
    if command -v lspci >/dev/null 2>&1; then
        while IFS=$'\t' read -r field value; do
            case "$field" in
                Device:) model="$value" ;;
                SDevice:) board="$value" ;;
            esac
        done < <(LC_ALL=C lspci -D -vmm -s "$bdf" 2>/dev/null)
        if [[ -n "$board" && "$board" != "Device "* ]]; then
            model="$board"
        fi
    fi

    vram_label=unknown
    if (( vram > 0 )); then
        vram_gib="$(LC_NUMERIC=C awk -v bytes="$vram" 'BEGIN { printf "%.1f", bytes / 1073741824 }')"
        vram_label="$vram_gib GiB"
    fi

    printf '  %s) %s  (VRAM: %s, PCI: %s)\n' \
        "$((index + 1))" "$model" "$vram_label" "$bdf"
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

# Decide before writing files. Noninteractive installs default to standard mode.
policy=high
if [[ ${1:-} == --cross-os ]]; then
    policy=profile_peak
elif [[ $# == 0 && -t 0 ]]; then
    echo
    echo "Standard mode requests high GPU performance at shutdown."
    echo "Cross-OS mode requests profile_peak and a UEFI cold reset on every reboot,"
    echo "including reboots back into this system."
    while true; do
        printf 'Enable cross-OS mode? [y/N, q to cancel] ' >&2
        read -r answer || answer=q
        case "${answer,,}" in
            y|yes) policy=profile_peak; break ;;
            n|no|"") break ;;
            q|quit) echo "Installation cancelled." >&2; exit 1 ;;
            *) echo "Enter y, n or q." >&2 ;;
        esac
    done
fi

if [[ $policy == profile_peak ]]; then
    cross_helper="$(dirname -- "${BASH_SOURCE[0]}")/amdgpu-cross-reboot"
    [[ -f "$cross_helper" ]] || { echo "Missing $cross_helper" >&2; exit 1; }
    bash -n "$cross_helper"
fi

# Exercise the helper on the installation filesystem before replacing files.
bin=${HELPER%/*}
for path in "$HELPER" "$CONFIG" "$UNIT" "$bin/amdgpu-cross-reboot"; do
    if [[ -d $path ]]; then
        echo "Expected a file at $path, found a directory. Installation unchanged." >&2
        exit 1
    fi
done
mkdir -p "$bin"
staged=$(mktemp -d "$bin/.amdgpu-warm-reboot.XXXXXXXX")
trap 'rm -rf -- "$staged"' EXIT
trap 'exit 1' HUP INT TERM

cat > "$staged/config" <<EOF
# Generated by install-amdgpu-warm-reboot-systemd.sh
# PCI BDF of the Radeon that should be prepared before a warm reboot.
AMDGPU_PCI_BDF='$TARGET_BDF'
AMDGPU_SHUTDOWN_POLICY='$policy'
EOF

# Use the same code for the staged check and the installed shutdown hook.
write_helper() {
    printf '#!/usr/bin/env bash\nset -u\n\nCONFIG=%q\n' "$1"
    cat <<'EOF'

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

# Entering a profiling mode also requests disabling GPU low-power features.
# Verify both the initial transition and the policy after the settling delay.
request_policy() {
    local requested=$1 current=""
    printf '%s\n' "$requested" > "$POWER_PATH" || return 1
    for _ in 1 2 3 4 5; do
        read -r current < "$POWER_PATH" || current=""
        if [[ $current == "$requested" ]]; then
            sleep 1
            read -r current < "$POWER_PATH" || return 1
            [[ $current == "$requested" ]] || return 1
            return 0
        fi
        sleep 0.1
    done
    return 1
}

# Keep installation checks read-only. The shutdown action writes the performance level.
case "${1:-}" in
    --check)
        if [[ ! -r "$POWER_PATH" ]]; then
            echo "Cannot read $POWER_PATH" >&2
            exit 1
        fi
        if ! read -r current < "$POWER_PATH" || [[ -z $current ]]; then
            echo "Cannot read the performance level on $AMDGPU_PCI_BDF." >&2
            exit 1
        fi
        echo "AMDGPU $AMDGPU_PCI_BDF is available; performance level: $current"
        ;;

    --prepare)
        if [[ ! -w "$POWER_PATH" ]]; then
            echo "Cannot write $POWER_PATH" >&2
            exit 1
        fi

        read -r before < "$POWER_PATH" || before="unknown"
        echo "Preparing AMDGPU $AMDGPU_PCI_BDF for shutdown/reboot (current: $before)"

        policy=${AMDGPU_SHUTDOWN_POLICY:-high}
        [[ $policy == high || $policy == profile_peak ]] || {
            echo "Invalid shutdown policy in $CONFIG." >&2
            exit 1
        }
        if [[ $policy == profile_peak ]] && ! request_policy profile_peak; then
            echo "Could not hold profile_peak on $AMDGPU_PCI_BDF, falling back to high." >&2
            policy=high
        fi
        if [[ $policy == high ]] && ! request_policy high; then
            echo "Failed to set and verify high on $AMDGPU_PCI_BDF." >&2
            exit 1
        fi
        echo "AMDGPU $AMDGPU_PCI_BDF prepared successfully (performance level: $policy)."
        ;;

    *)
        usage
        ;;
esac
EOF
}

echo "Checking selected GPU without modifying its DPM state..."
write_helper "$staged/config" > "$staged/amdgpu-pre-reboot.sh"
chmod 0755 "$staged/amdgpu-pre-reboot.sh"
"$staged/amdgpu-pre-reboot.sh" --check
write_helper "$CONFIG" > "$staged/amdgpu-pre-reboot.sh"
bash -n "$staged/amdgpu-pre-reboot.sh"
if [[ $policy == profile_peak ]]; then
    install -m0755 "$cross_helper" "$staged/amdgpu-cross-reboot"
fi

write_unit() {
    local directory=$1 arm=/usr/bin/true
    if [[ $policy == profile_peak ]]; then
        arm="-$directory/amdgpu-cross-reboot --arm efi"
    fi
    cat > "$staged/amdgpu-pre-reboot.service" <<EOF
[Unit]
Description=Prepare AMDGPU power state before shutdown or warm reboot
# Stop after the display manager so its teardown cannot undo the GPU policy.
Before=display-manager.service
Conflicts=shutdown.target
Before=shutdown.target

[Service]
Type=oneshot
# A firmware change must not prevent the GPU stop hook from arming.
ExecStart=$arm
ExecStop=$directory/amdgpu-pre-reboot.sh --prepare
RemainAfterExit=yes
TimeoutStopSec=5s

[Install]
WantedBy=multi-user.target
EOF
}

if command -v systemd-analyze >/dev/null 2>&1; then
    write_unit "$staged"
    systemd-analyze verify "$staged/amdgpu-pre-reboot.service"
fi
write_unit "$bin"

echo "Installing AMDGPU pre-reboot power-state hook..."
if [[ $policy == profile_peak ]]; then
    install -Tm0755 "$staged/amdgpu-cross-reboot" "$bin/amdgpu-cross-reboot"
fi
install -Tm0755 "$staged/amdgpu-pre-reboot.sh" "$HELPER"
install -DTm0644 "$staged/config" "$CONFIG"
install -DTm0644 "$staged/amdgpu-pre-reboot.service" "$UNIT"

# Remove the two units installed by older revisions of this script.  They are
# no longer wanted: the boot unit pinned the GPU high for the whole session,
# and the shutdown unit tried to start too late in the shutdown transaction.
legacy=/usr/local/bin/force-amdgpu-high.sh
remove_legacy=false
for unit in amdgpu-force-high-{boot,shutdown}.service; do
    path=/etc/systemd/system/$unit
    [[ -f $path && ! -L $path ]] || continue
    grep -Fxq -e "ExecStart=$legacy" -e "ExecStop=$legacy" "$path" || continue
    systemctl disable "$unit" >/dev/null 2>&1 || true
    rm -f -- "$path"
    remove_legacy=true
done
if [[ $remove_legacy == true && -f $legacy && ! -L $legacy ]] &&
    grep -Fq 'power_dpm_force_performance_level' "$legacy"; then
    rm -f -- "$legacy"
fi

systemctl daemon-reload

# Enable future boots and arm the hook for the current session.
systemctl enable amdgpu-pre-reboot.service >/dev/null
if ! systemctl is-active --quiet amdgpu-pre-reboot.service; then
    systemctl start amdgpu-pre-reboot.service
fi

echo
echo "Installed and enabled: amdgpu-pre-reboot.service"
echo "Shutdown policy: $policy"
# An upgrade leaves the active service running. Reapply the method directly
# instead of restarting the service, which would invoke the GPU stop hook.
if [[ $policy == profile_peak ]]; then
    /usr/local/bin/amdgpu-cross-reboot --arm efi ||
        echo "WARNING: EFI cold reset unavailable. GPU preparation remains enabled." >&2
fi
systemctl --no-pager --full status amdgpu-pre-reboot.service || true

echo
cat <<'EOF'
What this fix does:
  * Normal uptime: leaves AMDGPU dynamic power management alone.
  * Reboot/shutdown: requests the configured policy, waits one second and
    verifies it again. Unsupported profile_peak falls back to high.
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
