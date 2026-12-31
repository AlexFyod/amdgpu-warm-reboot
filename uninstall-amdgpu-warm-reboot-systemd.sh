#!/usr/bin/env bash
set -euo pipefail

[[ $# == 0 ]] || { echo "Usage: $0" >&2; exit 2; }
repo=$(dirname -- "${BASH_SOURCE[0]}")
source "$repo/linux/uninstall-common.sh"
check_installation systemd /etc/init.d/amdgpu-pre-reboot
command -v systemctl >/dev/null || fail "This uninstaller requires systemd."

units=/etc/systemd/system
service=amdgpu-pre-reboot.service
legacy=/usr/local/bin/force-amdgpu-high.sh
check_file "$units/$service" 'amdgpu-pre-reboot.sh --prepare'
# A standalone GPU tuning script can have this name. Require a legacy unit
# that actually runs this path before treating the helper as ours.
remove_legacy=false
for unit in amdgpu-force-high-{boot,shutdown}.service; do
    path=$units/$unit
    [[ -e $path || -L $path ]] || continue
    [[ -f $path && ! -L $path ]] &&
        grep -Fxq -e "ExecStart=$legacy" -e "ExecStop=$legacy" "$path" ||
        fail "Unrecognized unit at $path. Check it before retrying."
    check_file "$legacy" 'power_dpm_force_performance_level'
    remove_legacy=true
done
restore_reboot_settings

# Clearing ExecStop before stopping prevents a final request for peak clocks.
dropin=
cleanup() {
    if [[ -n $dropin ]]; then
        rm -f -- "$dropin"
        rmdir -- "${dropin%/*}" 2>/dev/null || true
        systemctl daemon-reload
    fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

for unit in "$service" amdgpu-force-high-{boot,shutdown}.service; do
    if [[ ! -f $units/$unit ]]; then
        link=$units/multi-user.target.wants/$unit
        if [[ -L $link && $(readlink -m "$link") == "$units/$unit" ]]; then
            rm -f -- "$link"
        fi
        continue
    fi
    if systemctl is-active --quiet "$unit"; then
        dir=/run/systemd/system/$unit.d
        mkdir -p -- "$dir"
        dropin=$(mktemp "$dir/zz-amdgpu-uninstall-XXXXXXXX.conf")
        printf '[Service]\nExecStop=\n' > "$dropin"
        systemctl daemon-reload
        stop=$(systemctl show --property=ExecStop --value "$unit")
        [[ -z $stop ]] || fail "Could not disarm $unit."
        systemctl stop "$unit"
    fi
    systemctl disable "$unit"
    rm -f -- "$units/$unit"
    cleanup
    dropin=
done
systemctl daemon-reload
if [[ $remove_legacy == true ]]; then
    rm -f -- "$legacy"
fi
remove_installation
echo "Removed the systemd AMDGPU warm-reboot workaround."
