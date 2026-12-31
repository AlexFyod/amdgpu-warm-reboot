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
    -e '/^set -euo pipefail/a export MOCK_HELPER_PID=$BASHPID' \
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
if [[ -f $MOCK_ROOT/terminate-on-accept ]]; then
    [[ $PPID == "$MOCK_HELPER_PID" ]] && kill -TERM "$MOCK_HELPER_PID" || exit 2
fi
[[ ! -e $MOCK_ROOT/reject ]]
MOCK
chmod +x "$tmp/mock-bin/mock"
for name in uname systemctl rc-service reboot poweroff; do ln -s mock "$tmp/mock-bin/$name"; done
for tool in ln mktemp rm sleep; do
    ln -s "$(command -v "$tool")" "$tmp/mock-bin/$tool"
done
ln -s "$(command -v cat)" "$tmp/mock-bin/real-cat"
cat > "$tmp/mock-bin/cat" <<'MOCK'
#!/bin/bash
if [[ $1 == "$MOCK_ROOT/mock-sys/class/rtc/rtc0/wakealarm" && -s $1 ]]; then
    if [[ -e $MOCK_ROOT/minute-rtc ]]; then
        value=$(<"$1")
        echo "$((value - value % 60))" > "$1"
    elif [[ -e $MOCK_ROOT/replacement-alarm ]]; then
        echo 1800000000 > "$1"
    fi
fi
exec real-cat "$@"
MOCK
chmod +x "$tmp/mock-bin/cat"
ln -s "$(command -v flock)" "$tmp/mock-bin/real-flock"
ln -s "$(command -v mv)" "$tmp/mock-bin/real-mv"

# Pause the first commit until another caller actually contends for its lock.
cat > "$tmp/mock-bin/flock" <<'MOCK'
#!/bin/bash
real-flock -n "$@" && exit 0
: > "$MOCK_ROOT/blocked"
exec real-flock "$@"
MOCK
cat > "$tmp/mock-bin/mv" <<'MOCK'
#!/bin/bash
[[ ! -e $MOCK_ROOT/fail-rename ]] || exit 1
if [[ -e $MOCK_ROOT/pause-rename && ! -e $MOCK_ROOT/paused ]]; then
    : > "$MOCK_ROOT/paused"
    for i in {1..500}; do
        [[ ! -e $MOCK_ROOT/blocked ]] || break
        sleep 0.01
    done
    [[ -e $MOCK_ROOT/blocked ]] || exit 2
fi
exec real-mv "$@"
MOCK
chmod +x "$tmp/mock-bin/"{flock,mv}

run_helper() {
    env -i MOCK_ROOT="$tmp" MOCK_UID=0 PATH="$tmp/mock-bin" TMPDIR="$tmp" \
        "$BASH" "$tmp/helper" "$@"
}

expect() {
    local outcome=$1 action=$2 actual=ok
    shift 2
    : > "$tmp/actions"
    run_helper "$@" > "$tmp/log" 2>&1 || actual=fail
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

# A waiting service start must not re-arm after its installed copy is removed.
exec 8>>"$run/amdgpu-warm-reboot.lock"
flock -x 8
cp "$tmp/helper" "$tmp/installed"
env -i MOCK_ROOT="$tmp" MOCK_UID=0 PATH="$tmp/mock-bin" TMPDIR="$tmp" \
    "$BASH" "$tmp/installed" --arm efi 8>&- > "$tmp/removed-log" 2>&1 &
waiting=$!
for i in {1..500}; do
    [[ ! -e $tmp/blocked ]] || break
    sleep 0.01
done
[[ -e $tmp/blocked ]] || die 'Installed helper did not wait for the lock'
rm "$tmp/installed" "$tmp/blocked"
exec 8>&-
if wait "$waiting"; then die 'Removed helper re-armed the reset'; fi
grep -q 'helper was removed' "$tmp/removed-log"
method_is warm acpi

# The second caller sees cold/efi in the kernel while the first snapshot is
# still unpublished. Both another arm and a restore must wait for that snapshot.
for second in arm restore; do
    touch "$tmp/pause-rename"
    run_helper --arm efi > "$tmp/first-log" &
    first=$!
    for i in {1..500}; do
        [[ ! -e $tmp/paused ]] || break
        sleep 0.01
    done
    [[ -e $tmp/paused && ! -e $run/amdgpu-warm-reboot.state ]] || die 'First arm did not pause'
    method_is cold efi
    if [[ $second == arm ]]; then
        expect ok '' --arm efi
    else
        expect ok '' --restore
    fi
    wait "$first" || die 'Concurrent caller bypassed the reset lock'
    rm "$tmp/pause-rename" "$tmp/paused" "$tmp/blocked"
    if [[ $second == arm ]]; then
        expect ok '' --restore
    fi
    method_is warm acpi
done

expect ok '' --arm efi
method_is cold efi
expect ok '' --arm efi
expect ok '' --arm pci
method_is cold pci
expect ok '' --restore
method_is warm acpi
expect ok '' --restore
method_is warm acpi
expect ok '' --arm efi
echo kbd > "$boot/type"
expect ok '' --restore
method_is warm kbd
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
touch "$tmp/fail-rename"
expect fail '' --reboot efi
method_is warm acpi
[[ ! -e $run/amdgpu-warm-reboot.state ]] || die 'Failed rename left a snapshot'
rm "$tmp/fail-rename"
touch "$tmp/reject"
expect fail 'systemctl reboot' --reboot pci
method_is warm acpi
[[ ! -e $run/amdgpu-warm-reboot.state ]] || die 'Rejected reboot left a snapshot'
expect ok '' --arm efi
expect fail 'systemctl reboot' --reboot pci
method_is cold efi
[[ $(<"$run/amdgpu-warm-reboot.state") == 'warm acpi efi' ]] || die 'Previous snapshot lost'
expect ok '' --restore
method_is warm acpi
rm "$tmp/reject"
touch "$tmp/terminate-on-accept"
expect ok 'systemctl reboot' --reboot efi
rm "$tmp/terminate-on-accept"
method_is cold efi
expect ok '' --restore
method_is warm acpi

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
: > "$rtc/wakealarm"
touch "$tmp/minute-rtc"
expect fail 'systemctl poweroff' --wake-after 65
[[ $(<"$rtc/wakealarm") == 0 ]] || die "Failed poweroff left a rounded alarm armed"
rm "$tmp/reject"
: > "$rtc/wakealarm"
expect ok 'systemctl poweroff' --wake-after 65
[[ $(<"$rtc/wakealarm") == 1700003880 ]] || die "Wrong rounded RTC deadline"
rm "$tmp/minute-rtc"
: > "$rtc/wakealarm"
touch "$tmp/replacement-alarm"
expect fail '' --wake-after 65
[[ $(<"$rtc/wakealarm") == 1800000000 ]] || die "Cleared another program's alarm"
rm "$tmp/replacement-alarm"

reset_method
rmdir "$run/systemd/system"
mkdir "$run/openrc"
touch "$tmp/inactive"
expect fail '' --reboot pci
method_is warm acpi
rm "$tmp/inactive"
expect ok '' --arm efi
touch "$tmp/fail-rename"
expect fail '' --reboot pci
method_is cold efi
[[ $(<"$run/amdgpu-warm-reboot.state") == 'warm acpi efi' ]] || die 'Failed commit replaced snapshot'
rm "$tmp/fail-rename"
expect ok reboot --reboot pci
method_is cold pci
expect ok '' --restore
method_is warm acpi
if compgen -G "$run/amdgpu-warm-reboot.state.*" >/dev/null; then die 'Leaked temporary state'; fi
: > "$rtc/wakealarm"
expect ok poweroff --wake-after 65
[[ $(<"$rtc/wakealarm") == 1700003900 ]] || die "Wrong RTC wake time"
echo "Cross-reboot tests passed"
