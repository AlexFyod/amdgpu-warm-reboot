#!/usr/bin/env bash
# Offline tests. Run only a rewritten copy with a private PATH and fake hardware.
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
tmp=$(mktemp -d "$PWD/tests/.cross-reboot.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT

die() { echo "FAIL: $*" >&2; exit 1; }
boot=$tmp/mock-sys/kernel/reboot
rtc=$tmp/mock-sys/class/rtc/rtc0
efi=$tmp/mock-sys/firmware/efi
run=$tmp/mock-run
mkdir -p "$boot" "$rtc/device/power" "$efi" "$run/systemd/system" "$tmp/mock-bin"
echo 0x1234 > "$efi/runtime"
echo 1700000000 > "$rtc/since_epoch"
: > "$rtc/wakealarm"
: > "$tmp/mock-proc-cmdline"

# Abort if the helper still names host devices or power commands directly.
sed -e '/^#!/d' -e 's|PATH=/usr/sbin:/usr/bin:/sbin:/bin|PATH=$MOCK_ROOT/mock-bin|' \
    -e 's|SYS=/sys|SYS=$MOCK_ROOT/mock-sys|' -e 's|RUN=/run|RUN=$MOCK_ROOT/mock-run|' \
    -e 's|/proc/cmdline|$MOCK_ROOT/mock-proc-cmdline|g' \
    -e 's/EUID/MOCK_UID/g' amdgpu-cross-reboot > "$tmp/helper"
if grep -En '/(sys|run|proc|usr|s?bin)(/|[^a-zA-Z0-9_-]|$)' "$tmp/helper"; then
    die "Unredirected host path in helper"
fi

cat > "$tmp/mock-bin/mock" <<'MOCK'
#!/bin/bash
case "${0##*/} $*" in
    'uname -m') echo x86_64; exit 0 ;;
    'uname -s') echo Linux; exit 0 ;;
    'systemctl is-active --quiet amdgpu-pre-reboot.service'|'rc-service amdgpu-pre-reboot status')
        [[ ! -e $MOCK_ROOT/inactive ]]; exit $? ;;
    'systemctl reboot')
        [[ ${SYSTEMCTL_SKIP_AUTO_KEXEC:-} == 1 && ${SYSTEMCTL_SKIP_AUTO_SOFT_REBOOT:-} == 1 ]] || exit 2 ;;
    'systemctl poweroff'|'reboot '|'poweroff ') ;;
    *) echo "Unexpected command: $0 $*" >&2; exit 2 ;;
esac
echo "${0##*/}${*:+ $*}" >> "$MOCK_ROOT/actions"
[[ ! -e $MOCK_ROOT/reject ]]
MOCK
chmod +x "$tmp/mock-bin/mock"
for name in uname systemctl rc-service reboot poweroff; do ln -s mock "$tmp/mock-bin/$name"; done
ln -s "$(command -v cat)" "$tmp/mock-bin/cat"

expect() {
    local outcome=$1 action=$2 actual=ok
    shift 2
    : > "$tmp/actions"
    env -i MOCK_ROOT="$tmp" MOCK_UID=0 PATH="$tmp/mock-bin" TMPDIR="$tmp" \
        "$BASH" "$tmp/helper" "$@" > "$tmp/log" 2>&1 || actual=fail
    if [[ $outcome != "$actual" || $action != "$(<"$tmp/actions")" ]]; then
        cat "$tmp/log" >&2
        die "$* returned $actual with actions '$(<"$tmp/actions")', expected $outcome '$action'"
    fi
}
reset_method() { echo warm > "$boot/mode"; echo acpi > "$boot/type"; }
method_is() { [[ $(<"$boot/mode") == "$1" && $(<"$boot/type") == "$2" ]] || die "Expected $1/$2"; }

reset_method
expect fail '' --arm
expect fail '' --reboot bad
expect fail '' --wake-after
method_is warm acpi
expect ok '' --arm efi
method_is cold efi
expect ok '' --arm pci
method_is cold pci
reset_method
rm "$efi/runtime"
expect fail '' --arm efi
method_is warm acpi
echo 0x1234 > "$efi/runtime"
echo 'quiet efi=debug,noruntime' > "$tmp/mock-proc-cmdline"
expect fail '' --arm efi
method_is warm acpi
: > "$tmp/mock-proc-cmdline"
touch "$tmp/inactive"
expect fail '' --reboot efi
method_is warm acpi
rm "$tmp/inactive"
touch "$tmp/reject"
expect fail 'systemctl reboot' --reboot pci
method_is warm acpi
rm "$tmp/reject"
expect ok 'systemctl reboot' --reboot efi
method_is cold efi

for value in 1 1441 abc; do expect fail '' --wake-after "$value"; done
echo disabled > "$rtc/device/power/wakeup"
expect fail '' --wake-after 2
echo enabled > "$rtc/device/power/wakeup"
[[ ! -s $rtc/wakealarm ]] || die "Invalid input armed the alarm"
expect ok 'systemctl poweroff' --wake-after 2
expect fail '' --wake-after 3
[[ $(<"$rtc/wakealarm") == 1700000120 ]] || die "Wrong or overwritten wake alarm"
: > "$rtc/wakealarm"
touch "$tmp/reject"
expect fail 'systemctl poweroff' --wake-after 1440
[[ $(<"$rtc/wakealarm") == 0 ]] || die "Failed poweroff left the alarm armed"
rm "$tmp/reject"

reset_method
rmdir "$run/systemd/system"
mkdir "$run/openrc"
touch "$tmp/inactive"
expect fail '' --reboot pci
method_is warm acpi
rm "$tmp/inactive"
expect ok reboot --reboot pci
method_is cold pci
: > "$rtc/wakealarm"
expect ok poweroff --wake-after 65
[[ $(<"$rtc/wakealarm") == 1700003900 ]] || die "Wrong RTC wake time"
echo "Cross-reboot tests passed"
