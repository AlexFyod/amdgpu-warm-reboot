#!/usr/bin/env bash
# Run only a redirected copy of the FreeBSD installer in a disposable tree.
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
tmp=$(mktemp -d "$PWD/tests/.freebsd.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/tools" "$tmp/src/headers"
cp -R freebsd "$tmp/freebsd"
printf '#undef __FreeBSD_version\n#define __FreeBSD_version 1403000\n' > "$tmp/src/headers/param.h"
sed -E 's#/(usr/)?s?bin/#$BOX/tools/#g; s#/etc/rc.subr#$BOX/rc.subr#g;
        s#/usr/local/etc/rc.d#$BOX/rc#g; s#/usr/local/libexec#$BOX/libexec#g;
        s#/usr/src/sys/sys#$BOX/src/headers#g; s#/usr/src/sys#$BOX/src#g; s#/usr/src#$BOX/src#g' \
    install-amdgpu-warm-reboot-freebsd.sh > "$tmp/installer"
sed -E 's#/(usr/)?s?bin/#$BOX/tools/#g;
        s#/usr/local/etc/rc.d#$BOX/rc#g; s#/usr/local/libexec#$BOX/libexec#g' \
    uninstall-amdgpu-warm-reboot-freebsd.sh > "$tmp/uninstaller"
if grep -En '/(usr|s?bin|etc|boot|var|tmp|sys|run)/' "$tmp/installer" "$tmp/uninstaller"; then
    echo "Unredirected host path" >&2
    exit 1
fi

cat > "$tmp/rc.subr" <<'RC'
warn() { echo "$*" >&2; }
load_rc_config() { . "$BOX/config"; }
checkyesno() { eval "test \"\${$1:-NO}\" = YES"; }
run_rc_command() { case "$1" in
    start) "$start_cmd" ;;
    stop|faststop) "$stop_cmd" ;;
    prepare) "$prepare_cmd" ;;
    check) checkyesno "$rcvar" || return 0; "$check_cmd" ;;
    onecheck) "$check_cmd" ;;
    *) exit 2 ;;
esac; }
RC
cat > "$tmp/tools/mock" <<'STUB'
#!/bin/sh
set -eu
oid=power_dpm_force_performance_level
case "${0##*/}" in
    uname)
        case "$1" in
            -s) echo FreeBSD ;;
            -m) echo amd64 ;;
            -r) cat "$BOX/release" ;;
            -K) echo 1403000 ;;
            *) exit 2 ;;
        esac ;;
    id) echo 0 ;;
    ps)
        [ "$1 $2" = '-ww -p' ] || exit 1
        if [ "$3" = 987654 ]; then
            echo "    1 /bin/sh /etc/rc.shutdown $(cat "$BOX/reason")"
        else
            echo '987654 /usr/sbin/boottrace amdgpu_high_power faststop'
        fi ;;
    pciconf)
        echo 'drmn0@pci0:12:0:0: class=0x030000 vendor=0x1002'
        echo '    device = Raphael'
        echo 'drmn1@pci0:3:0:0: class=0x030000 vendor=0x1002'
        echo '    device = Radeon RX 7900 XTX'
        ;;
    sysctl)
        case "$*" in
            '-n machdep.bootmethod') cat "$BOX/bootmethod" ;;
            '-NW sys.device') printf 'sys.device.drmn%s.%s\n' 0 "$oid" 1 "$oid" ;;
            "-n sys.device.drmn0.$oid") echo auto ;;
            "-n sys.device.drmn1.$oid") cat "$BOX/level" ;;
            "sys.device.drmn1.$oid="*)
                level=${1#*=}
                echo "$level" >> "$BOX/writes"
                if [ "$level" = profile_peak ] && [ -f "$BOX/refuse" ]; then exit 1; fi
                echo "$level" > "$BOX/level"
                ;;
            *) exit 1 ;;
        esac ;;
    sleep)
        if [ "$1" = 1 ] && [ -f "$BOX/revert" ] && [ "$(cat "$BOX/level")" = profile_peak ]; then
            echo auto > "$BOX/level"
        fi ;;
    make)
        [ "$1" = -C ] && [ -f "$2/Makefile" ] && [ -f "$2/amdgpu_efi_reset.c" ] || exit 1
        [ ! -f "$BOX/build-failure" ] || exit 1
        echo simulated > "$2/amdgpu_efi_reset.ko" ;;
    kldload)
        [ "$1" = -n ] && [ "$2" = "$BOX/libexec/amdgpu-warm-reboot/amdgpu_efi_reset.ko" ] || exit 2
        cat "$2" >> "$BOX/loads"
        [ ! -f "$BOX/load-failure" ] ;;
    kldstat)
        [ "$*" = '-q -n amdgpu_efi_reset.ko' ] && [ -f "$BOX/loaded" ] ;;
    kldunload)
        [ "$*" = 'amdgpu_efi_reset.ko' ] && [ ! -f "$BOX/unload-failure" ] || exit 1
        rm "$BOX/loaded" ;;
    install)
        case "$*" in
            "-d -m 0755 $BOX/"*) mkdir -p "$4" ;;
            "-m 0555 $BOX/"*" $BOX/"*) cp "$3" "$4" ;;
            *) exit 2 ;;
        esac ;;
    sysrc)
        if [ "$1" = -s ]; then
            [ "$2" = amdgpu_high_power ] && [ -f "$BOX/rc/amdgpu_high_power" ] || exit 1
            shift 2
        fi
        if [ "$1 $2" = '-i -x' ]; then
            shift 2
            for key do
                sed -i "/^$key=/d" "$BOX/config"
            done
            exit 0
        fi
        printf '%s\n' "$@" >> "$BOX/config" ;;
    logger) : ;;
    *) exit 2 ;;
esac
STUB
chmod +x "$tmp/tools/mock"
for tool in uname id ps pciconf sysctl sleep install sysrc logger make kldload kldstat kldunload; do
    ln -s mock "$tmp/tools/$tool"
done
for tool in sh awk cat mktemp rm rmdir mkdir cp dirname grep sed; do
    ln -s "$(command -v "$tool")" "$tmp/tools/$tool"
done
mock() { env -i BOX="$tmp" PATH="$tmp/tools" TMPDIR="$tmp" SHELL="$BASH" rc_shutdown="${shutdown_type:-reboot}" "$@"; }
configure() { mock sh "$tmp/installer" --pci pci0:3:0:0 "$@" < /dev/null > "$tmp/menu"; }
interactive() {
    mock "$(command -v script)" -qec 'exec sh "$BOX/installer"' /dev/null <<< "$1" > "$tmp/menu"
}
check_writes() {
    : > "$tmp/writes"
    mock sh "$tmp/rc/amdgpu_high_power" "$1"
    [[ $(<"$tmp/writes") == "$2" ]] || { echo "Unexpected writes for $1: $(<"$tmp/writes")" >&2; exit 1; }
}

echo auto > "$tmp/level"
echo BIOS > "$tmp/bootmethod"
echo 14.3-RELEASE > "$tmp/release"
if interactive $'2\nq'; then
    echo "Expected mode selection cancellation" >&2
    exit 1
fi
[[ ! -e $tmp/config && ! -e $tmp/rc ]]
interactive $'2\ninvalid\ny'
[[ $(grep -Fc 'Enable cross-OS mode?' "$tmp/menu") == 2 ]]
grep -Fxq 'amdgpu_high_power_pci=pci0:3:0:0' "$tmp/config"
grep -Fxq 'amdgpu_high_power_cross_os=YES' "$tmp/config"
[[ ! -e $tmp/writes ]]
check_writes stop ''
check_writes faststop profile_peak
[[ ! -e $tmp/loads ]]
touch "$tmp/refuse"
check_writes faststop $'profile_peak\nhigh'
rm "$tmp/refuse"
touch "$tmp/revert"
check_writes faststop $'profile_peak\nhigh'
rm "$tmp/revert"

interactive $'2\n'
grep -Fxq 'amdgpu_high_power_cross_os=NO' "$tmp/config"
check_writes faststop high
echo UEFI > "$tmp/bootmethod"
configure --cross-os --at-boot
check_writes start high
check_writes prepare high
check_writes stop ''
echo auto > "$tmp/level"
shutdown_type=single mock sh "$tmp/rc/amdgpu_high_power" faststop
[[ $(<"$tmp/level") == auto && ! -s $tmp/writes ]]
[[ ! -e $tmp/loads ]]
traced_stop() {
    echo "$1" > "$tmp/reason"
    env -i BOX="$tmp" PATH="$tmp/tools" rc_boottrace=YES sh "$tmp/rc/amdgpu_high_power" faststop
}
traced_stop single
traced_stop unknown 2>"$tmp/trace-warning"
grep -q 'Cannot determine' "$tmp/trace-warning"
[[ $(<"$tmp/level") == auto && ! -s $tmp/writes && ! -e $tmp/loads ]]
traced_stop reboot
[[ $(<"$tmp/writes") == profile_peak && $(<"$tmp/loads") == simulated ]]
rm "$tmp/loads"
check_writes faststop profile_peak
[[ $(<"$tmp/loads") == simulated ]]
rm "$tmp/loads"
touch "$tmp/load-failure"
check_writes faststop profile_peak
[[ $(<"$tmp/loads") == simulated ]]
rm "$tmp/load-failure" "$tmp/loads"
configure --no-cross-os
check_writes start ''
check_writes faststop high
[[ ! -e $tmp/loads ]]
configure --cross-os
echo 14.4-RELEASE > "$tmp/release"
check_writes faststop profile_peak
[[ ! -e $tmp/loads ]]
touch "$tmp/build-failure"
configure --cross-os
check_writes faststop profile_peak
[[ ! -e $tmp/loads ]]
configure
check_writes faststop high
[[ ! -e $tmp/loads ]]
if configure --cross-os --no-cross-os 2>/dev/null; then
    echo "Expected conflicting flags to be rejected" >&2
    exit 1
fi
echo unrelated_enable=YES >> "$tmp/config"
# rc.subr skips ordinary check after the admin disables a running installation.
echo amdgpu_high_power_enable=NO >> "$tmp/config"
[[ $(<"$tmp/level") == high ]]
[[ -z $(mock sh "$tmp/rc/amdgpu_high_power" check) ]]
module=$tmp/libexec/amdgpu-warm-reboot/amdgpu_efi_reset.ko
touch "$tmp/loaded" "$tmp/unload-failure" "${module%/*}/unrelated"
if mock sh "$tmp/uninstaller" 2>/dev/null; then
    echo "Expected module unload failure" >&2
    exit 1
fi
[[ -f $module && -f $tmp/rc/amdgpu_high_power && $(<"$tmp/level") == auto ]]
rm "$tmp/unload-failure"
echo manual > "$tmp/level"
mock sh "$tmp/uninstaller"
mock sh "$tmp/uninstaller"
[[ ! -e $module && ! -e $tmp/loaded && ! -e $tmp/rc/amdgpu_high_power ]]
[[ -f ${module%/*}/unrelated && $(<"$tmp/config") == unrelated_enable=YES && $(<"$tmp/level") == manual ]]
echo "FreeBSD installer tests passed"
