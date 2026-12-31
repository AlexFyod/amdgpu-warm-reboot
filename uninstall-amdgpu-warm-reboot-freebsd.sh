#!/bin/sh
set -eu

fail()
{
	printf '%s\n' "$*" >&2
	exit 1
}

[ "$#" -eq 0 ] || fail "Usage: $0"
[ "$(/usr/bin/uname -s)" = FreeBSD ] || fail "Run this uninstaller on FreeBSD."
[ "$(/usr/bin/id -u)" -eq 0 ] || fail "Run this uninstaller as root."

hook=/usr/local/etc/rc.d/amdgpu_high_power
module_dir=/usr/local/libexec/amdgpu-warm-reboot
module=amdgpu_efi_reset.ko
[ ! -L "$hook" ] && [ ! -L "$module_dir" ] || fail "Unexpected link at the hook or module directory."

# Reuse the installed hook's PCI-to-DRM mapping before removing its configuration.
restore_gpu()
{
	local report oid level

	# The administrator may have disabled the service after it set high at boot.
	report=$(/bin/sh "$hook" onecheck) || return 1
	oid=$(printf '%s\n' "$report" | /usr/bin/awk '
		$2 ~ /^\(sys\.device\.drmn[0-9]+\.power_dpm_force_performance_level\)$/ && $3 == "reports" {
			print substr($2, 2, length($2) - 2)
		}
	')
	[ -n "$oid" ] || return 1
	level=$(/sbin/sysctl -n "$oid") || return 1
	case "$level" in
		high|profile_peak)
			/sbin/sysctl "$oid=auto" >/dev/null || return 1
			[ "$(/sbin/sysctl -n "$oid")" = auto ] || return 1
			printf 'Restored automatic power management on %s.\n' "$oid"
			;;
	esac
}

if [ -f "$hook" ]; then
	/usr/bin/grep -Fq '# PROVIDE: amdgpu_high_power' "$hook" || fail "Unrecognized hook at $hook."
	restore_gpu || printf 'Could not restore the live GPU policy. Reboot to reload driver defaults.\n' >&2
fi

# Unloading deregisters the shutdown_final callback, including after a cancelled shutdown.
if /sbin/kldstat -q -n "$module"; then
	/sbin/kldunload "$module" || fail "Cannot unload $module. Retry after rebooting."
fi

# Keep the hook available while sysrc looks up service-specific rc.conf files.
set -- amdgpu_high_power_enable amdgpu_high_power_pci amdgpu_high_power_at_boot \
    amdgpu_high_power_cross_os amdgpu_high_power_efi_release
if [ -f "$hook" ]; then
	set -- -s amdgpu_high_power -i -x "$@"
else
	set -- -i -x "$@"
fi
/usr/sbin/sysrc "$@"
/bin/rm -f "$hook" "$module_dir/$module"
/bin/rmdir "$module_dir" 2>/dev/null || :
printf 'Removed the FreeBSD AMDGPU warm-reboot workaround.\n'
