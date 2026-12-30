# AMDGPU Warm Reboot

A shutdown workaround for AMD Radeon cards that fail to initialize after a warm reboot. Developed for an unstable RX 7900 XTX. The default installation requests `high` before an orderly reboot or poweroff.

## Rebooting into a different OS

Install **on the system you reboot from**. For example, to switch from Arch through rEFInd, run this in a terminal from the checkout.

```sh
sudo ./install-amdgpu-warm-reboot-systemd.sh
```

On FreeBSD, run the following as root from the checkout.

```sh
./install-amdgpu-warm-reboot-freebsd.sh
```

The installer scans for GPUs with AMDGPU power controls. If it finds several, enter the number next to the affected card. With a single eligible GPU, selection is automatic.

After GPU selection, all three installers ask **Enable cross-OS mode?** Enter `y` to enable it. Press Enter or type `n` for standard mode. Enter `q` to cancel before any persistent changes. The installer saves both choices and leaves the machine running.

Reboot normally on Linux or use `shutdown -r now` on FreeBSD. Choose the destination in your existing boot menu. No installation is needed on the destination.

Cross-OS mode requests [`profile_peak`](https://docs.kernel.org/gpu/amdgpu/thermal.html#power-dpm-force-performance-level) on the selected GPU during shutdown. This profiling mode restricts low-power transitions while the driver still controls the card. The hook checks the policy again after one second and falls back to `high` if the request fails or the policy changes.

### Cold reset support

The reset request applies to **all normal reboots from that installation**, including back into itself. Firmware determines the actual reset. A cold reset request cannot guarantee time without power. If the reset mechanism is unavailable, the GPU hook still runs.

- **Linux on x86 UEFI** selects `cold` and `efi` in the kernel's runtime reboot controls at installation and each service start. After driver shutdown, [Linux requests a cold platform reset](https://codebrowser.dev/linux/linux/arch/x86/kernel/reboot.c.html#679). Boot entries, kernel arguments and initramfs images stay untouched.
- **FreeBSD on amd64 UEFI** builds the [EFI reset module](freebsd/amdgpu_efi_reset.c) in a temporary directory using the FreeBSD build tools and matching kernel sources in `/usr/src/sys`. The installer saves the module under `/usr/local/libexec/amdgpu-warm-reboot/`. The rc.d hook loads it only during orderly shutdown. The module requests [`EFI_RESET_COLD`](https://man.freebsd.org/cgi/man.cgi?query=efirt&sektion=9) at the kernel's final shutdown stage for a normal reboot. It skips power-off, halt, power cycle, crash dumps and panic recovery. No `loader.conf` changes are needed.

On FreeBSD, reinstall after a kernel upgrade to rebuild the module. If the build fails, the kernel release has changed, or module loading is blocked, the hook warns and leaves the normal reset path in place. The optional `--at-boot` setting and manual `prepare` command still request only `high`.

To restore standard mode, rerun the installer and choose `n`. FreeBSD stops loading the module. On Linux the current kernel keeps its selected reset method until the next boot.

### One-time reboot and timed power-off on Linux

With the Linux shutdown service active, the following commands also work directly from the checkout with an existing installation. They use that installation's configured GPU policy. **Save your work first.** Each command requests an immediate, orderly reboot or power-off.

| Command | Behavior |
| --- | --- |
| `sudo ./amdgpu-cross-reboot --reboot efi` | Select a UEFI cold reset and reboot. |
| `sudo ./amdgpu-cross-reboot --reboot pci` | Request the [x86 chipset reset via port CF9](https://codebrowser.dev/linux/linux/arch/x86/kernel/reboot.c.html#695) and reboot. This explicitly selects a board-dependent alternative to EFI. |
| `sudo ./amdgpu-cross-reboot --wake-after 65` | Set a wake alarm for 65 minutes from now and power off, allowing roughly an hour off before the next boot. |

Use `--arm efi` or `--arm pci` in place of `--reboot …` to select the method for this session without restarting. The reboot command skips systemd's automatic kexec and soft reboot paths. If the shutdown request is rejected, the helper attempts to restore its changes.

Timed power-off accepts 2–1440 minutes and requires `rtc0` with a writable wake alarm. The helper leaves existing alarms alone. Automatic power-on depends on the motherboard supporting and enabling RTC wake from S5. If it stays off, use the power button. The normal boot menu timeout still applies.

## Installation

Boot with a working AMDGPU driver. Run the installer for your system as root from this directory.

| System | Command |
| --- | --- |
| Linux with systemd | `./install-amdgpu-warm-reboot-systemd.sh` |
| Linux with OpenRC (for example, Gentoo) | `./install-amdgpu-warm-reboot-openrc.sh` |
| FreeBSD with `drm-kmod` and AMDGPU | `./install-amdgpu-warm-reboot-freebsd.sh` |

The installer selects a single detected AMD GPU automatically if its performance control is available. If it detects multiple candidates, choose the intended card from the numbered list. It saves the PCI address and enables the shutdown hook.

For unattended installs, supply the PCI address explicitly. All installers accept `--cross-os` and `--no-cross-os` to skip the mode prompt. Without a terminal or a mode flag, they use standard mode.

```sh
# Both Linux installers accept AMDGPU_PCI_BDF.
AMDGPU_PCI_BDF=0000:03:00.0 ./install-amdgpu-warm-reboot-systemd.sh --cross-os

# FreeBSD uses the PCI selector shown by pciconf -lv.
./install-amdgpu-warm-reboot-freebsd.sh --pci pci0:3:0:0 --cross-os
```

## Operation

- **Linux** uses `amdgpu-pre-reboot`. Its stop hook also runs on a manual service stop or restart, which can leave the GPU at `high` or `profile_peak` for the rest of the session and increase power consumption. Check the current policy with `/usr/local/bin/amdgpu-pre-reboot.sh --check`.
- **FreeBSD** uses `amdgpu_high_power`. Check the policy with `service amdgpu_high_power check` and use `shutdown -r now` or `shutdown -p now` to run the hook. Pass `--at-boot` during installation to also request `high` after AMDGPU attaches. This can increase idle power use.

The hook needs a working driver and an orderly shutdown. It cannot recover a GPU that hangs before the driver exposes its power controls. Reading back a policy confirms that the outgoing driver accepted it. Whether it helps the next boot depends on the card and firmware.

## Credits

GPT-6.2 Sol assisted with development and documentation.
