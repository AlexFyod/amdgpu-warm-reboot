# AMDGPU Warm Reboot

A shutdown workaround for AMD Radeon cards that fail to initialize after a warm reboot. Developed for an unstable RX 7900 XTX, it requests the AMDGPU `high` performance level before an orderly reboot or poweroff.

## Installation

Boot with a working AMDGPU driver. Run the installer for your system as root from this directory.

| System | Command |
| --- | --- |
| Linux with systemd | `./install-amdgpu-warm-reboot-systemd.sh` |
| Linux with OpenRC (for example, Gentoo) | `./install-amdgpu-warm-reboot-openrc.sh` |
| FreeBSD with `drm-kmod` and AMDGPU | `./install-amdgpu-warm-reboot-freebsd.sh` |

The installer selects a single detected AMD GPU automatically if its performance control is available. If it detects multiple candidates, choose the intended card from the numbered list. It saves the PCI address and enables the shutdown hook.

For unattended installs, supply the PCI address explicitly.

```sh
# Both Linux installers accept AMDGPU_PCI_BDF.
AMDGPU_PCI_BDF=0000:03:00.0 ./install-amdgpu-warm-reboot-systemd.sh

# FreeBSD uses the PCI selector shown by pciconf -lv.
./install-amdgpu-warm-reboot-freebsd.sh --pci pci0:3:0:0
```

## Operation

- **Linux** uses `amdgpu-pre-reboot`. Its stop hook also runs on a manual service stop or restart, which can leave the GPU at `high` for the rest of the session. Check the current policy with `/usr/local/bin/amdgpu-pre-reboot.sh --check`.
- **FreeBSD** uses `amdgpu_high_power`. Check the policy with `service amdgpu_high_power check` and use `shutdown -r now` or `shutdown -p now` to run the hook. Pass `--at-boot` during installation to also request `high` after AMDGPU attaches. This can increase idle power use.

The hook needs a working driver and an orderly shutdown. It cannot recover a GPU that hangs before the driver exposes its power controls. Reading back `high` confirms the driver accepted the request. Whether it helps the next warm boot depends on the card and firmware.

## Credits

GPT-6.2 Sol assisted with development and documentation.
