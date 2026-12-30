#!/usr/bin/env bash
# Install into a disposable tree with two simulated GPUs and no live init system.
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
tmp=$(mktemp -d "$PWD/tests/.install.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT

mkdir -p "$tmp"/{bin,sbin,etc,sys/drivers/amdgpu,sys/class/drm}
for tool in bash basename dirname readlink chmod install cat; do
    ln -s "$(command -v "$tool")" "$tmp/bin/$tool"
done
for tool in systemctl rc-service rc-update rm; do
    ln -s /usr/bin/true "$tmp/bin/$tool"
done
ln -s /usr/bin/true "$tmp/sbin/openrc-run"

create_gpu() {
    local device="$tmp/sys/$1" card="$tmp/sys/class/drm/card$2"
    mkdir -p "$device" "$card"
    ln -s "$tmp/sys/drivers/amdgpu" "$device/driver"
    ln -s "$device" "$card/device"
    echo 0x1002 > "$device/vendor"
    echo auto > "$device/power_dpm_force_performance_level"
}
create_gpu 0000:12:00.0 0
create_gpu 0000:03:00.0 1
gpu=$tmp/sys/0000:03:00.0/power_dpm_force_performance_level
other=$tmp/sys/0000:12:00.0/power_dpm_force_performance_level
helper=$tmp/usr/local/bin/amdgpu-pre-reboot.sh

cat > "$tmp/amdgpu-cross-reboot" <<'STUB'
#!/usr/bin/env bash
[[ $* == '--arm efi' ]] || exit 1
echo armed > "$MOCK_ROOT/armed"
STUB
cat > "$tmp/bin/sleep" <<'STUB'
#!/usr/bin/env bash
# Simulate another actor undoing the requested profile during the settle time.
if [[ $1 == 1 && -e $MOCK_ROOT/revert && $(<"$GPU") == profile_peak ]]; then
    echo auto > "$GPU"
fi
STUB
cat > "$tmp/bin/lspci" <<'STUB'
#!/usr/bin/env bash
case "$*" in
    '-D -vmm -s 0000:12:00.0') printf 'Device:\tRaphael [Radeon 610M]\nSDevice:\tDevice 8877\n' ;;
    '-D -vmm -s 0000:03:00.0') printf 'Device:\tNavi 31\nSDevice:\tTUF Gaming Radeon RX 7900 XTX OC\n' ;;
    *) exit 1 ;;
esac
STUB
chmod +x "$tmp/bin/sleep" "$tmp/bin/lspci"

mock() {
    env -i PATH="$tmp/bin" MOCK_ROOT="$tmp" GPU="$gpu" TMPDIR="$tmp" \
        AMDGPU_PCI_BDF=0000:03:00.0 "$BASH" "$@" < /dev/null
}

# Real terminal, no PCI override. The first answer chooses the GPU.
interactive() {
    env -i PATH="$tmp/bin" MOCK_ROOT="$tmp" GPU="$gpu" TMPDIR="$tmp" SHELL="$BASH" OPTION="${2:-}" \
        "$(command -v script)" -qec 'exec bash "$MOCK_ROOT/installer" ${OPTION:+"$OPTION"}' /dev/null \
        <<< "$1" > "$tmp/menu"
}

for init in systemd openrc; do
    sed -e 's/${EUID}/0/g' -e 's|/sys/class|$MOCK_ROOT/sys/class|g' \
        -e 's|/etc/|$MOCK_ROOT/etc/|g' -e 's|/usr/local/|$MOCK_ROOT/usr/local/|g' \
        -e 's|/sbin/openrc-run|$MOCK_ROOT/sbin/openrc-run|g' \
        "install-amdgpu-warm-reboot-$init.sh" > "$tmp/installer"
    if grep -En '(^|[^T])/(etc|usr/local|sys|sbin)/' "$tmp/installer"; then
        echo "Unredirected host path" >&2
        exit 1
    fi
    if [[ $init == systemd ]]; then
        unit=$tmp/etc/systemd/system/amdgpu-pre-reboot.service
    else
        unit=$tmp/etc/init.d/amdgpu-pre-reboot
    fi
    rm -f "$tmp/armed" "$tmp/revert"
    echo auto > "$gpu"
    mock "$tmp/installer" > /dev/null
    [[ ! -e $tmp/armed && $(<"$gpu") == auto ]]
    mock "$helper" --prepare
    [[ $(<"$gpu") == high ]]
    echo auto > "$gpu"
    rm "$tmp/etc/amdgpu-pre-reboot.conf"
    if interactive $'2\nq'; then echo "Installer ignored cancellation" >&2; exit 1; fi
    [[ ! -e $tmp/etc/amdgpu-pre-reboot.conf && ! -e $tmp/armed ]]
    interactive $'2\ninvalid\ny'
    [[ $(grep -Fc 'Enable cross-OS mode?' "$tmp/menu") == 2 ]]
    grep -Fq '1) Raphael [Radeon 610M]' "$tmp/menu"
    grep -Fq '2) TUF Gaming Radeon RX 7900 XTX OC' "$tmp/menu"
    grep -Fxq "AMDGPU_PCI_BDF='0000:03:00.0'" "$tmp/etc/amdgpu-pre-reboot.conf"
    [[ -e $tmp/armed && $(<"$gpu") == auto ]]
    grep -q 'amdgpu-cross-reboot --arm efi' "$unit"
    if [[ $init == systemd ]]; then
        grep -q '^ExecStart=-.*amdgpu-cross-reboot --arm efi$' "$unit"
        grep -q '^Before=display-manager.service$' "$unit"
    else
        sh -n "$unit"
        grep -Fq 'eend $?' "$unit"
    fi
    mock "$helper" --prepare
    [[ $(<"$gpu") == profile_peak ]]
    touch "$tmp/revert"
    mock "$helper" --prepare
    [[ $(<"$gpu") == high && $(<"$other") == auto ]]
    cp "$helper" "$tmp/helper-$init"
    rm "$tmp/armed"
    for answer in '' N; do
        interactive $'2\n'"$answer"
        grep -Fq 'Enable cross-OS mode?' "$tmp/menu"
        [[ ! -e $tmp/armed && $(<"$unit") != *--arm* ]]
        grep -q "^AMDGPU_SHUTDOWN_POLICY='high'$" "$tmp/etc/amdgpu-pre-reboot.conf"
    done
    interactive 2 --cross-os
    [[ -e $tmp/armed && $(<"$tmp/menu") != *'Enable cross-OS mode?'* ]]
    rm "$tmp/armed"
    interactive 2 --no-cross-os
    [[ ! -e $tmp/armed && $(<"$tmp/menu") != *'Enable cross-OS mode?'* && $(<"$unit") != *--arm* ]]
done
cmp "$tmp/helper-systemd" "$tmp/helper-openrc"
echo "Linux installer tests passed"
