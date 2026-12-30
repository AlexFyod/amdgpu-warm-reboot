/* SPDX-License-Identifier: MIT */
/*
 * Loaded by the FreeBSD shutdown hook only in cross-OS mode.
 * The callback runs after filesystem sync and device shutdown, before ACPI.
 */

#include <sys/param.h>
#include <sys/efi.h>
#include <sys/eventhandler.h>
#include <sys/kernel.h>
#include <sys/module.h>
#include <sys/reboot.h>
#include <sys/systm.h>

static eventhandler_tag reset_tag;

static void
amdgpu_efi_reset_final(void *arg __unused, int howto)
{
	/* Leave poweroff, halt, power cycle, dumps and panic recovery alone. */
	if (howto != RB_AUTOBOOT || KERNEL_PANICKED()) {
		return;
	}

	(void)efi_reset_system(EFI_RESET_COLD);
	/* Successful reset never returns. Let the usual handlers continue. */
	printf("amdgpu_efi_reset: firmware returned, "
	    "continuing normal reboot\n");
}

static int
amdgpu_efi_reset_event(module_t mod __unused, int event,
    void *arg __unused)
{
	switch (event) {
	case MOD_LOAD:
		if (efi_rt_ok() != 0) {
			return (ENXIO);
		}
		reset_tag = EVENTHANDLER_REGISTER(shutdown_final,
		    amdgpu_efi_reset_final, NULL, SHUTDOWN_PRI_LAST);
		return (reset_tag == NULL ? ENOMEM : 0);
	case MOD_UNLOAD:
		if (reset_tag != NULL) {
			EVENTHANDLER_DEREGISTER(shutdown_final, reset_tag);
			reset_tag = NULL;
		}
		return (0);
	default:
		return (EOPNOTSUPP);
	}
}

static moduledata_t amdgpu_efi_reset_mod = {
	.name = "amdgpu_efi_reset",
	.evhand = amdgpu_efi_reset_event,
};

DECLARE_MODULE(amdgpu_efi_reset, amdgpu_efi_reset_mod, SI_SUB_DRIVERS,
    SI_ORDER_ANY);
MODULE_DEPEND(amdgpu_efi_reset, efirt, 1, 1, 1);
MODULE_VERSION(amdgpu_efi_reset, 1);
