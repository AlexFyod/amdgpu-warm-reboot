#!/usr/bin/env bash
set -euo pipefail

[[ $# == 0 ]] || { echo "Usage: $0" >&2; exit 2; }
repo=$(dirname -- "${BASH_SOURCE[0]}")
source "$repo/linux/uninstall-common.sh"
check_installation openrc /etc/systemd/system/amdgpu-pre-reboot.service
command -v rc-service >/dev/null && command -v rc-update >/dev/null ||
    fail "This uninstaller requires OpenRC."

service=amdgpu-pre-reboot
init=/etc/init.d/$service
link=/etc/runlevels/default/$service
check_file "$init" 'amdgpu-pre-reboot.sh --prepare'
restore_reboot_settings
if [[ -f $init ]]; then
    # This hook has no daemon. Forget its started state without calling stop().
    rc-service "$service" zap
    if [[ -L $link ]]; then
        rc-update del "$service" default
    fi
    rm -f -- "$init"
elif [[ -L $link && $(readlink -m "$link") == "$init" ]]; then
    rm -f -- "$link"
fi
remove_installation
echo "Removed the OpenRC AMDGPU warm-reboot workaround."
