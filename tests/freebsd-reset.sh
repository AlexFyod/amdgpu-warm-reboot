#!/usr/bin/env bash
# Exercise the module's control flow as a user-space program with a fake EFI API.
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
tmp=$(mktemp -d "$PWD/tests/.reset.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT

cat > "$tmp/test.c" <<'STUB'
#include <assert.h>
#include <errno.h>
#include <stddef.h>
#include <stdio.h>
#define __unused __attribute__((unused))
typedef void *module_t;
typedef void (*eventhandler_tag)(void *, int);
typedef struct { const char *name; int (*evhand)(module_t, int, void *); } moduledata_t;
enum { MOD_LOAD, MOD_UNLOAD, EFI_RESET_COLD, RB_AUTOBOOT = 0 };
static int panic_active, unavailable, resets;
static eventhandler_tag callback;
#define KERNEL_PANICKED() panic_active
#define EVENTHANDLER_REGISTER(event, fn, arg, pri) (callback = (fn))
#define EVENTHANDLER_DEREGISTER(event, tag) (callback = NULL)
#define DECLARE_MODULE(name, data, sub, order) static moduledata_t *module = &(data)
#define MODULE_DEPEND(...)
#define MODULE_VERSION(...)
static int efi_rt_ok(void) { return unavailable; }
static int efi_reset_system(int mode) { assert(mode == EFI_RESET_COLD); resets++; return EIO; }
STUB
sed '/^#include/d' freebsd/amdgpu_efi_reset.c >> "$tmp/test.c"
cat >> "$tmp/test.c" <<'TEST'
int main(void)
{
    unavailable = ENXIO;
    assert(module->evhand(NULL, MOD_LOAD, NULL) == ENXIO && !callback);
    unavailable = 0;
    assert(module->evhand(NULL, MOD_LOAD, NULL) == 0 && callback);
    for (unsigned bit = 0; bit < 31; bit++)
        callback(NULL, 1 << bit);
    panic_active = 1;
    callback(NULL, RB_AUTOBOOT);
    assert(resets == 0);
    panic_active = 0;
    callback(NULL, RB_AUTOBOOT);
    assert(resets == 1);
    assert(module->evhand(NULL, MOD_UNLOAD, NULL) == 0 && !callback);
    puts("FreeBSD reset callback tests passed");
    return 0;
}
TEST
TMPDIR="$tmp" "${CC:-cc}" -std=c11 -Wall -Wextra -Werror "$tmp/test.c" -o "$tmp/test"
"$tmp/test"
