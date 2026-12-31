#!/bin/sh
set -eu

# Install the AMDGPU warm-reboot workaround for FreeBSD.

# Print the optional PCI override and startup and shutdown modes.
usage()
{
	printf 'Usage: %s [--pci pciD:B:S:F] [--at-boot] [--cross-os | --no-cross-os]\n' "$0"
}

# Report an installer error and return a failure status to the caller.
fail()
{
	printf '%s\n' "$*" >&2
	exit 1
}

# Read options, then confirm the installer is running as root on FreeBSD.
requested_pci=
at_boot=NO
cross_os=
while [ "$#" -gt 0 ]; do
	case "$1" in
		--pci)
			[ "$#" -ge 2 ] && [ -n "$2" ] || fail "--pci requires an address."
			requested_pci=$2
			shift
			;;
		--at-boot) at_boot=YES ;;
		--cross-os|--no-cross-os)
			[ -z "$cross_os" ] || fail "Specify only one cross-OS option."
			if [ "$1" = --cross-os ]; then cross_os=YES; else cross_os=NO; fi
			;;
		-h|--help) usage; exit 0 ;;
		*) usage >&2; exit 2 ;;
	esac
	shift
done

[ "$(/usr/bin/uname -s)" = FreeBSD ] || fail "Run this installer on FreeBSD."
[ "$(/usr/bin/id -u)" -eq 0 ] || fail "Run this installer as root."

# Extract AMD display functions and model names from the PCI inventory.
inventory=$(/usr/sbin/pciconf -lv)
gpus=$(printf '%s\n' "$inventory" | /usr/bin/awk '
	function emit() {
		if (pci != "")
			printf "%s\t%s\n", pci, (model == "" ? "AMD display device" : model)
	}
	$1 ~ /^[^@]+@pci[0-9]+:[0-9]+:[0-9]+:[0-7]:$/ && $2 ~ /^class=/ {
		emit()
		pci = model = ""
		if ($2 ~ /^class=0x03/ && $0 ~ /[[:space:]]vendor=0x1002([[:space:]]|$)/) {
			pci = $1
			sub(/^[^@]+@/, "", pci)
			sub(/:$/, "", pci)
		}
		next
	}
	pci != "" && /^[[:space:]]+device[[:space:]]*=/ {
		model = $0
		sub(/^[^=]+=[[:space:]]*/, "", model)
	}
	END { emit() }
')
[ -n "$gpus" ] || fail "pciconf found no AMD display devices."

# Stage and verify the rc.d hook before installing it or changing rc.conf.
staged=$(/usr/bin/mktemp -d)
trap '/bin/rm -rf "$staged"' EXIT
trap 'exit 1' HUP INT TERM
hook=$staged/amdgpu_high_power
/bin/cat > "$hook" <<'RC_SERVICE'
#!/bin/sh

# PROVIDE: amdgpu_high_power
# REQUIRE: FILESYSTEMS kld
# BEFORE: LOGIN
# KEYWORD: shutdown nojail

# Register start, stop, and maintenance commands with the FreeBSD rc framework.
. /etc/rc.subr

name=amdgpu_high_power
desc="Prepare the selected AMDGPU before shutdown"
rcvar=amdgpu_high_power_enable
start_cmd=amdgpu_high_power_start
stop_cmd=amdgpu_high_power_stop
extra_commands="check prepare"
check_cmd=amdgpu_high_power_check
prepare_cmd=amdgpu_high_power_prepare

# Map the configured PCI selector to one writable LinuxKPI power control.
amdgpu_high_power_find_oid()
{
	local devices pci_device names oids oid unit device_parent match

	if [ -z "$amdgpu_high_power_pci" ]; then
		warn "Set amdgpu_high_power_pci to the GPU's PCI selector from pciconf -lv."
		return 1
	fi

	devices=$(/usr/sbin/pciconf -l) || return 1
	pci_device=$(printf '%s\n' "$devices" | /usr/bin/awk -v selector="$amdgpu_high_power_pci:" '
		$2 ~ /^class=0x03/ {
			split($1, device, "@")
			if (device[2] == selector)
				print device[1]
		}
	')
	if [ -z "$pci_device" ]; then
		warn "No PCI display device matches $amdgpu_high_power_pci."
		return 1
	fi

	# Match the DRM child to the PCI device each time since drmn units can change.
	names=$(/sbin/sysctl -NW sys.device) || return 1
	oids=$(printf '%s\n' "$names" | /usr/bin/awk '
		/^sys\.device\.drmn[0-9]+\.power_dpm_force_performance_level$/ { print }
	')
	match=
	for oid in $oids; do
		unit=${oid#sys.device.drmn}
		unit=${unit%%.*}
		if [ "drmn$unit" != "$pci_device" ]; then
			device_parent=$(/sbin/sysctl -n "dev.drmn.$unit.%parent" 2>/dev/null) || continue
			[ "$device_parent" = "$pci_device" ] || continue
		fi
		if [ -n "$match" ]; then
			warn "Multiple AMDGPU performance controls match $amdgpu_high_power_pci."
			return 1
		fi
		match=$oid
	done

	if [ -z "$match" ]; then
		warn "No AMDGPU performance control found for $amdgpu_high_power_pci ($pci_device)."
		return 1
	fi
	printf '%s\n' "$match"
}

# Read the configured card and report its current policy.
amdgpu_high_power_check()
{
	local oid level

	oid=$(amdgpu_high_power_find_oid) || return 1
	level=$(/sbin/sysctl -n "$oid") || return 1
	printf '%s (%s) reports %s\n' "$amdgpu_high_power_pci" "$oid" "$level"
}

# Verify the driver response again after the shutdown settling delay.
amdgpu_high_power_request()
{
	local level

	/sbin/sysctl "$1=$2" >/dev/null || return 1
	level=$(/sbin/sysctl -n "$1") || return 1
	[ "$level" = "$2" ] || return 1
	if [ "$amdgpu_high_power_invocation" = faststop ]; then
		/bin/sleep 1 || return 1
		level=$(/sbin/sysctl -n "$1") || return 1
		[ "$level" = "$2" ] || return 1
	fi
}

# Keep boot and manual preparation at high even in cross-OS mode.
amdgpu_high_power_prepare()
{
	local oid level message

	oid=$(amdgpu_high_power_find_oid) || return 1
	level=high
	if [ "$amdgpu_high_power_invocation" = faststop ] && checkyesno amdgpu_high_power_cross_os; then
		if amdgpu_high_power_request "$oid" profile_peak; then
			level=profile_peak
		else
			warn "Could not hold profile_peak on $oid, falling back to high."
		fi
	fi
	if [ "$level" = high ] && ! amdgpu_high_power_request "$oid" high; then
		warn "Failed to set and verify high on $oid."
		return 1
	fi
	message="$amdgpu_high_power_pci ($oid) reports $level"
	printf '%s\n' "$message"
	/usr/bin/logger -p daemon.notice -t "$name" "$message" || :
}

# The boot action runs only when enabled in rc.conf.
amdgpu_high_power_start()
{
	if checkyesno amdgpu_high_power_at_boot; then
		amdgpu_high_power_prepare
	fi
}

# The module registers a final reboot callback. Loading it never resets the PC.
amdgpu_high_power_arm_reset()
{
	[ "$amdgpu_high_power_efi_release" != none ] || return 0
	if [ "$(/usr/bin/uname -r)" != "$amdgpu_high_power_efi_release" ]; then
		warn "Kernel release changed. Reinstall to rebuild the EFI reset module."
		return 0
	fi
	/sbin/kldload -n /usr/local/libexec/amdgpu-warm-reboot/amdgpu_efi_reset.ko ||
	    warn "EFI cold reset unavailable. Continuing with the default reset method."
}

# With boot tracing, rc.subr runs this hook in a separate process without
# exporting rc_shutdown. Look for init's rc.shutdown invocation above boottrace.
amdgpu_high_power_traced_reboot()
{
	local args depth pid

	pid=$PPID
	for depth in 1 2 3 4; do
		case "$pid" in
			''|0|1|*[!0-9]*) break ;;
		esac
		read -r pid args <<EOF
$(/bin/ps -ww -p "$pid" -o ppid= -o args=)
EOF
		case "$args " in
			*"/rc.shutdown reboot "*) return 0 ;;
			*"/rc.shutdown single "*) return 1 ;;
		esac
	done
	warn "Cannot determine traced shutdown reason. Skipping GPU preparation."
	return 1
}

amdgpu_high_power_stop()
{
	# rc.shutdown uses faststop. Ordinary service stop and restart skip this.
	[ "$amdgpu_high_power_invocation" = faststop ] || return 0
	# A transition to single-user mode also calls faststop without a reset.
	[ "${rc_shutdown-}" != single ] || return 0
	if [ -z "${rc_shutdown-}" ] && [ -n "${rc_boottrace-}" ]; then
		amdgpu_high_power_traced_reboot || return 0
	fi
	if checkyesno amdgpu_high_power_cross_os; then
		amdgpu_high_power_arm_reset
	fi
	amdgpu_high_power_prepare
}

# The installer uses this read-only check before changing rc.conf.
if [ "${1-}" = --probe ]; then
	amdgpu_high_power_pci=$2
	amdgpu_high_power_check
	exit $?
fi

# Load the saved PCI selector and default to shutdown-only operation.
load_rc_config "$name"
: "${amdgpu_high_power_enable:=NO}"
: "${amdgpu_high_power_at_boot:=NO}"
: "${amdgpu_high_power_cross_os:=NO}"
: "${amdgpu_high_power_efi_release:=none}"
: "${amdgpu_high_power_pci:=}"
amdgpu_high_power_invocation=${1-}
run_rc_command "$1"
RC_SERVICE
/bin/sh -n "$hook"

tab=$(printf '\t')
# Show all detected AMD GPUs and number those with a usable power control.
set --
while IFS="$tab" read -r pci model; do
	if /bin/sh "$hook" --probe "$pci" >/dev/null 2>&1; then
		set -- "$@" "$pci"
		printf '  %s) %s  %s\n' "$#" "$pci" "$model"
	else
		printf '     %s  %s (AMD GPU power control unavailable)\n' "$pci" "$model"
	fi
done <<EOF
$gpus
EOF

[ "$#" -gt 0 ] || fail "No AMD GPU has a usable performance control. Verify that amdgpu is loaded and the card has attached."

# Use an override or an unambiguous single GPU, otherwise ask the user.
if [ -n "$requested_pci" ]; then
	selected=
	for pci do
		if [ "$pci" = "$requested_pci" ]; then
			selected=$pci
			break
		fi
	done
	[ -n "$selected" ] || fail "Requested AMDGPU address $requested_pci is unavailable."
elif [ "$#" -eq 1 ]; then
	selected=$1
else
	[ -t 0 ] || fail "Multiple AMD GPUs were detected. Run interactively or pass --pci ADDRESS."
	selected=
	while [ -z "$selected" ]; do
		printf 'Select an AMD GPU by number, or q to cancel: '
		IFS= read -r choice || fail "Installation cancelled."
		[ "$choice" != q ] || fail "Installation cancelled."
		number=0
		for pci do
			number=$((number + 1))
			if [ "$choice" = "$number" ]; then
				selected=$pci
				break
			fi
		done
		[ -n "$selected" ] || printf 'Enter a listed number.\n' >&2
	done
fi

# Ask before making persistent changes, including when a single GPU was found.
/bin/sh "$hook" --probe "$selected"
if [ -z "$cross_os" ] && [ -t 0 ]; then
	printf '\nStandard mode requests high GPU performance at shutdown.\n'
	printf 'Cross-OS mode requests profile_peak and tries a UEFI cold reset on every normal reboot.\n'
	printf 'On supported amd64 systems this builds a kernel module and loads it at shutdown.\n'
	while :; do
		printf 'Enable cross-OS mode? [y/N, q to cancel] ' >&2
		read -r answer || fail "Installation cancelled."
		case "$answer" in
			[yY]|[yY][eE][sS]) cross_os=YES; break ;;
			[nN]|[nN][oO]|"") cross_os=NO; break ;;
			[qQ]|[qQ][uU][iI][tT]) fail "Installation cancelled." ;;
			*) printf 'Enter y, n or q.\n' >&2 ;;
		esac
	done
fi
: "${cross_os:=NO}"

# FreeBSD exposes cold EFI reset to the kernel, with no userland reset selector.
# Build in the private staging directory. Never install a module from an earlier build.
build_efi_reset()
{
	local source_dir osreldate

	[ "$(/usr/bin/uname -m)" = amd64 ] || return 1
	[ "$(/sbin/sysctl -n machdep.bootmethod 2>/dev/null)" = UEFI ] || return 1
	source_dir=$(/usr/bin/dirname "$0")/freebsd
	[ -f "$source_dir/amdgpu_efi_reset.c" ] && [ -f "$source_dir/Makefile" ] || return 1
	[ -r /usr/src/sys/sys/param.h ] || return 1
	osreldate=$(/usr/bin/awk '/^#define[[:space:]]+__FreeBSD_version[[:space:]]/ {print $3; exit}' /usr/src/sys/sys/param.h)
	[ -n "$osreldate" ] && [ "$osreldate" = "$(/usr/bin/uname -K)" ] || return 1
	/bin/cp "$source_dir/Makefile" "$source_dir/amdgpu_efi_reset.c" "$staged/" || return 1
	/usr/bin/make -C "$staged" SYSDIR=/usr/src/sys all || return 1
	[ -f "$staged/amdgpu_efi_reset.ko" ]
}

efi_release=none
if [ "$cross_os" = YES ]; then
	if build_efi_reset; then
		module_dir=/usr/local/libexec/amdgpu-warm-reboot
		/usr/bin/install -d -m 0755 "$module_dir"
		/usr/bin/install -m 0555 "$staged/amdgpu_efi_reset.ko" "$module_dir/amdgpu_efi_reset.ko"
		efi_release=$(/usr/bin/uname -r)
		printf 'Installed EFI cold reset module for FreeBSD %s.\n' "$efi_release"
	else
		printf 'WARNING: GPU preparation only. EFI reset needs amd64 UEFI, the bundled module source and matching kernel sources in /usr/src.\n' >&2
	fi
fi

rc_dir=/usr/local/etc/rc.d
/usr/bin/install -d -m 0755 "$rc_dir"
/usr/bin/install -m 0555 "$hook" "$rc_dir/amdgpu_high_power"

# Write both modes explicitly so reinstalling without --at-boot clears it.
/usr/sbin/sysrc -s amdgpu_high_power "amdgpu_high_power_pci=$selected" \
    "amdgpu_high_power_cross_os=$cross_os" "amdgpu_high_power_efi_release=$efi_release" \
    "amdgpu_high_power_at_boot=$at_boot" amdgpu_high_power_enable=YES
printf '\nInstalled and enabled amdgpu_high_power for %s.\n' "$selected"
printf 'Cross-OS mode: %s\n' "$cross_os"
printf 'Use shutdown -r now to reboot or shutdown -p now to power off.\n'
