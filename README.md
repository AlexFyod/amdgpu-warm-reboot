# AMDGPU Warm Reboot

A shutdown workaround for AMD Radeon cards that fail to initialize after a warm reboot. Developed for an unstable RX 7900 XTX. Linux and FreeBSD request `high` by default. The [Windows utility](#windows) uses AMD GPUPerfAPI to request peak clocks briefly.

## Uninstall

Run the matching command on each system where you installed the workaround. Use the full checkout on Linux and FreeBSD, or the extracted release folder on Windows.

| System | Command |
| --- | --- |
| Linux with systemd | `sudo ./uninstall-amdgpu-warm-reboot-systemd.sh` |
| Linux with OpenRC | `sudo ./uninstall-amdgpu-warm-reboot-openrc.sh` |
| FreeBSD, as root | `./uninstall-amdgpu-warm-reboot-freebsd.sh` |
| Windows, in administrator PowerShell | `.\uninstall-amdgpu-warm-reboot-windows.ps1` |

The scripts remove the installed hooks and configuration without restarting the computer. Linux and FreeBSD try to return the configured card to `auto` if it currently reports `high` or `profile_peak`. This also resets those two modes if you chose them manually. If the driver is unavailable, the next boot reloads its defaults.

Both Linux scripts bypass the GPU stop hook. The cross-OS helper records the original reboot type and mode in `/run/amdgpu-warm-reboot.state` for the current boot. Removal restores each setting if it still matches the helper's request. On older installations without this record, an active reset override lasts until the next boot.

FreeBSD also unloads the EFI reset module if active and removes its file. Windows removes the service, its Event Log source, and the installed binaries. Older Windows packages support `.\install-amdgpu-warm-reboot-windows.ps1 -Uninstall`.

## Rebooting into a different OS

Install **on the system you reboot from**. To leave Windows, see [Windows](#windows). To switch from Arch through rEFInd, run this in a terminal from the checkout.

```sh
sudo ./install-amdgpu-warm-reboot-systemd.sh
```

On FreeBSD, run the following as root from the checkout.

```sh
./install-amdgpu-warm-reboot-freebsd.sh
```

The Linux and FreeBSD installers scan for GPUs with AMDGPU power controls. If an installer finds several, enter the number next to the affected card. With a single eligible GPU, selection is automatic.

After GPU selection, the installers ask **Enable cross-OS mode?** Enter `y` to enable it. Press Enter or type `n` for standard mode. Enter `q` to cancel before any persistent changes. The installer saves both choices and leaves the machine running.

Reboot normally on Linux or use `shutdown -r now` on FreeBSD. Choose the destination in your existing boot menu. No installation is needed on the destination.

On Linux and FreeBSD, cross-OS mode requests [`profile_peak`](https://docs.kernel.org/gpu/amdgpu/thermal.html#power-dpm-force-performance-level) on the selected GPU during shutdown. This profiling mode restricts low-power transitions while the driver still controls the card. The hook checks the policy again after one second and falls back to `high` if the request fails or the policy changes.

### Cold reset support on Linux and FreeBSD

On Linux, the helper uses `flock` from util-linux to serialize changes to the reset settings. It saves the settings before requesting a reboot and restores them if the request fails.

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

Timed power-off accepts 2–1440 minutes and requires `rtc0` with a writable wake alarm. The helper leaves existing alarms alone. A clock with one-minute resolution can wake up to 59 seconds early. Automatic power-on depends on the motherboard supporting and enabling RTC wake from S5. If it stays off, use the power button. The normal boot menu timeout still applies.

## Windows

The experimental Windows service prepares the selected GPU when **leaving Windows**. For a freeze while booting Windows from Arch, install the Linux hook on Arch. A Windows utility needs a working display driver before it can request clocks.

### Install the prebuilt Windows package

Use x64 Windows 11 with the AMD graphics driver and 64-bit PowerShell 5.1 or later. The release includes the compiled utility and [GPUPerfAPI](https://gpuopen.com/gpuperfapi/) runtime. No Visual Studio installation or Adrenalin tuning profile is required.

1. Download **`amdgpu-warm-reboot-windows-x64.zip`** from [GitHub Releases](https://github.com/AlexFyod/amdgpu-warm-reboot/releases). GitHub's automatic source archives are for local builds.
2. Extract the entire ZIP into a new folder. Keep the `bin` folder next to the installer.
3. Open **PowerShell as administrator** in the extracted folder and run

```powershell
.\install-amdgpu-warm-reboot-windows.ps1
```

Select the discrete Radeon if both it and an integrated GPU appear. Before installing the service, the installer checks that GPUPerfAPI can open the selected adapter without changing clock policy. Identical DXGI hardware IDs are rejected to prevent a switch to the wrong GPU after a reboot.

Both modes request [peak clocks](https://gpuopen.com/manuals/gpu_performance_api_manual/api_functions/gpa_opencontext/) for one second on an orderly shutdown or restart. The automatic `AmdGpuWarmReboot` service runs as LocalService and waits for a [Windows service notification](https://learn.microsoft.com/en-us/windows/win32/services/service-control-handler-function). Manually stopping it skips GPU preparation.

| Installer choice | When the service opens the GPUPerfAPI context |
| --- | --- |
| Standard (default) | At preshutdown, while more driver services are available. |
| Cross-OS | At the later shutdown notification, closer to the reset. The driver or Event Log may already be unavailable. |

Windows controls the reset method in both modes. The utility cannot select a UEFI cold reset or guarantee how long the GPU stays powered off. GPUPerfAPI can restore the prior clocks as soon as the context closes. A successful request confirms neither the physical clocks nor their persistence through driver shutdown. The installer checks the interactive session. Driver support in the service session may differ.

To update, extract the new release and run its installer. Rerun the current installer to change modes. For unattended setup, pass `-AdapterId` with the ID from `--list` and either `-CrossOS` or `-CrossOS:$false`. Look under **Event Viewer → Windows Logs → Application** for source `AmdGpuWarmReboot`.

If an update or removal fails, the installer tries to restore the previous files and settings and restart a previously running service. If recovery is incomplete, it reports the location of the retained backup in Program Files.

```powershell
$tool = "$env:ProgramFiles\AmdGpuWarmReboot\amdgpu-warm-reboot.exe"
& $tool --list
& $tool --check
```

`--prepare` briefly requests peak clocks and returns without restarting. **Save your work before using `--reboot`.** It requests an immediate, orderly Windows restart while the context is open. If preparation fails, it skips the restart. After Windows accepts the request, the command returns success even if GPUPerfAPI cleanup produces a warning. Applications can still cancel a restart. The service makes another request during shutdown.

For removal, see [Uninstall](#uninstall).

### Build Windows from source

Running the installer from a checkout builds locally with Visual Studio 2022 or newer Build Tools, **Desktop development with C++**, and a Windows SDK. Each online build, including GitHub Actions, downloads the Windows ZIP from AMD's [latest stable GPUPerfAPI release](https://github.com/GPUOpen-Tools/gpu_performance_api/releases/latest). The build logs the tag and checks the ZIP against GitHub's SHA-256 digest before extraction. Prebuilt packages use the runtime selected when they were built.

For an offline source build, pass `-SdkArchive .\GPUPerfAPI.zip` with a trusted local Windows SDK archive. To verify it, save the published SHA-256 digest in `GPUPerfAPI.zip.sha256` alongside the ZIP. The build warns if the checksum file is absent and stops if verification fails.

Run `.\windows\build.ps1 -OutputDirectory .\out` for a standalone build, or add `-Package` to create the release ZIP. Use a new or empty output directory.

The [Windows build workflow](https://github.com/AlexFyod/amdgpu-warm-reboot/actions/workflows/windows.yml) extracts the ZIP, tests installer staging and GPU selection, and runs `--help` and `--list`. The offline test `tests/windows.sh` exercises the CLI and service against simulated Windows and GPUPerfAPI calls.

Successful runs provide the ZIP and a separate `.sha256` checksum in Actions. Publishing a GitHub release or prerelease attaches missing files without overwriting existing downloads. For immutable releases, attach **both artifacts from the same run** for the release commit to the draft before publishing.

On retry, the workflow checks existing uploads and verifies the checksum against the published ZIP. It stops if an upload is incomplete or the files disagree. Run `python3 tests/windows-release.py` with PyYAML, Bash and `jq` to test release handling offline.

## Linux and FreeBSD installation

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

## Linux and FreeBSD operation

- **Linux** uses `amdgpu-pre-reboot`. Its stop hook also runs on a manual service stop or restart, which can leave the GPU at `high` or `profile_peak` for the rest of the session and increase power consumption. Check the current policy with `/usr/local/bin/amdgpu-pre-reboot.sh --check`.
- **FreeBSD** uses `amdgpu_high_power`. Check the policy with `service amdgpu_high_power check` and use `shutdown -r now` or `shutdown -p now` to run the hook. Pass `--at-boot` during installation to also request `high` after AMDGPU attaches. This can increase idle power use. Reinstall without `--at-boot` to disable that request on future boots.

FreeBSD skips preparation when entering single-user mode. With boot tracing enabled, the hook checks the shutdown reason in the parent process arguments. If it cannot determine the reason, it warns and skips preparation.

The hook needs a working driver and an orderly shutdown. It cannot recover a GPU that hangs before the driver exposes its power controls. Reading back a policy confirms that the outgoing driver accepted it. Whether it helps the next boot depends on the card and firmware.

## Credits

GPT-6.2 Sol assisted with development and documentation.
