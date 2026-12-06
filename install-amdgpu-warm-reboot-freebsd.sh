#!/bin/sh
set -eu

# Install the AMDGPU warm-reboot workaround for FreeBSD.

# Print the optional PCI override and boot-time mode.
usage()
{
	printf 'Usage: %s [--pci pciD:B:S:F] [--at-boot]\n' "$0"
}

# Report an installer error and return a failure status to the caller.
fail()
{
	printf '%s\n' "$*" >&2
	exit 1
}

# Read options, then confirm the installer is running as root on FreeBSD.
requested_pci=
at_boot=no
while [ "$#" -gt 0 ]; do
	case "$1" in
		--pci)
			[ "$#" -ge 2 ] && [ -n "$2" ] || fail "--pci requires an address."
			requested_pci=$2
			shift
			;;
		--at-boot) at_boot=yes ;;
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
trap '/bin/rm -f "$staged/amdgpu_high_power"; /bin/rmdir "$staged"' EXIT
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
desc="Request high AMDGPU performance before shutdown"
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

# Request high, read it back, and log the driver response.
amdgpu_high_power_prepare()
{
	local oid level message

	oid=$(amdgpu_high_power_find_oid) || return 1
	if ! /sbin/sysctl "$oid=high" >/dev/null; then
		warn "Failed to request high for $amdgpu_high_power_pci ($oid)."
		return 1
	fi
	level=$(/sbin/sysctl -n "$oid") || return 1
	if [ "$level" != high ]; then
		warn "$oid reported '$level' after requesting high."
		return 1
	fi
	message="$amdgpu_high_power_pci ($oid) reports high"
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

# Run the shutdown action and give the GPU a moment to settle.
amdgpu_high_power_stop()
{
	# rc.shutdown uses faststop. Ordinary service stop and restart skip this.
	[ "$amdgpu_high_power_invocation" = faststop ] || return 0
	amdgpu_high_power_prepare || return 1
	/bin/sleep 1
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
: "${amdgpu_high_power_pci:=}"
amdgpu_high_power_invocation=${1-}
run_rc_command "$1"
RC_SERVICE
/bin/sh -n "$hook"

tab=$(printf '\t')
# Show all detected AMD GPUs and number those with a usable power control.
detected=0
set --
while IFS="$tab" read -r pci model; do
	detected=$((detected + 1))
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
elif [ "$detected" -eq 1 ]; then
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

# Verify the chosen card once more, then install and enable the rc.d hook.
/bin/sh "$hook" --probe "$selected"
rc_dir=/usr/local/etc/rc.d
/usr/bin/install -d -m 0755 "$rc_dir"
/usr/bin/install -m 0555 "$hook" "$rc_dir/amdgpu_high_power"

set -- "amdgpu_high_power_pci=$selected"
if [ "$at_boot" = yes ]; then
	set -- "$@" amdgpu_high_power_at_boot=YES
fi
/usr/sbin/sysrc -s amdgpu_high_power "$@" amdgpu_high_power_enable=YES
printf '\nInstalled and enabled amdgpu_high_power for %s.\n' "$selected"
printf 'Use shutdown -r now to reboot or shutdown -p now to power off.\n'
