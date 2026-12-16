# 1080ti-resizableBAR

Gives a GeForce GTX 1080 Ti a large BAR1 (up to 32 GiB, default 16 GiB) on Linux, with the stock NVIDIA driver,
without flashing the card and without a reboot. With 16 GiB the CPU can map all 11 GB of VRAM, the same effect as
Resizable BAR on newer cards: Vulkan exposes the whole VRAM heap as `DEVICE_LOCAL | HOST_VISIBLE`.

**Linux only. Not tested on Windows.** Tested on an EVGA GTX 1080 Ti, NVIDIA driver 580.196.07, Linux 7.3,
Intel X99. Use at your own risk.

## How it works

- The size of the BAR1 window the card decodes is set by GPU register `0x1708`:
  `64 MiB << (value & 0xf)`, applied only when bit 31 is set. The card's VBIOS writes `0x00000002` (256 MiB) at
  power-on; a Tesla P40 (the same GP102 chip) writes `0x80000009` (32 GiB). The register can be written from the host.
- The script unbinds the driver and writes `0x80000000 | n` to `0x1708` through BAR0. Then it re-enumerates the
  card's PCI bridge with its prefetchable window cleared. The kernel reads the new BAR1 size, sizes a fresh 64-bit
  window and places it above 4 GiB.
- Before any driver touches the card, the script writes and reads back across BAR1 and checks for PCIe Unsupported
  Requests. Then it binds the driver back. The NVIDIA driver reads `0x1708` itself, so it uses the new size with no
  patch.
- If any step fails (no room for the window, the decode check fails), the script goes back to 256 MiB and rebinds
  the driver.
- The change lasts until the next reboot or GPU reset, which re-runs the VBIOS init. Nothing is written to the card's
  flash.

Setting the BAR size through the PCI strap registers (as NvStrapsReBar does on Pascal) makes the card *advertise* a
large BAR, but it still decodes only 256 MiB, so the driver faults. `0x1708` is the register that sets the decode.

## Requirements

- **Above 4G Decoding** enabled in the firmware (UEFI) setup, so there is 64-bit address space for the window.
- The 1080 Ti must not be driving a display: nothing may have it open while the script runs. The script lists
  anything that does (`fuser` on `/dev/nvidia*` and the card's DRM nodes), and you close those first.
- The bridge above the card supports a 64-bit prefetchable window, and nothing else sits behind it. The script checks
  both.
- Root, `python3`, `pciutils` (`setpci`, `lspci`), `psmisc` (`fuser`).

## Usage

```sh
sudo ./1080ti-rebar.sh              # 16 GiB
sudo ./1080ti-rebar.sh --size 4G    # 256M 512M 1G 2G 4G 8G 16G 32G
sudo ./1080ti-rebar.sh --restore    # back to 256 MiB
sudo ./1080ti-rebar.sh --status
```

Check the result:

```sh
nvidia-smi -q -d MEMORY | grep -A1 BAR1            # Total : 16384 MiB
vulkaninfo | grep -B2 -A4 'propertyFlags = 0x0007' # DEVICE_LOCAL | HOST_VISIBLE in the large VRAM heap
```

### At boot

The setting is lost on reboot. To apply it at every boot, run the script once before anything opens the card, for
example with a oneshot systemd unit (adjust the path; this unit is an example and has not been tested):

```ini
# /etc/systemd/system/1080ti-rebar.service
[Unit]
Description=Large BAR1 for the GTX 1080 Ti
After=systemd-modules-load.service
Before=display-manager.service nvidia-persistenced.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/1080ti-rebar.sh --size 16G

[Install]
WantedBy=multi-user.target
```

`sudo systemctl enable 1080ti-rebar.service`

## Other cards

Only the GTX 1080 Ti (`10de:1b06`) is accepted. Other Pascal GPUs may use the same register, but this is untested:
`--force` lets the script try one, and the decode check falls back to 256 MiB if the card does not follow.
