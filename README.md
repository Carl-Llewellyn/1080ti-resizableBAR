# 1080ti-resizableBAR

This enables a large BAR1 large BAR1 (up to 32 GiB, default 16 GiB) for a GeForce GTX 1080 Ti on Linux, with the **stock** NVIDIA driver,
**without** flashing the card and **without** a reboot. With 16 GiB the CPU can map all 11 GB of VRAM, the same effect as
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

- **Above 4G Decoding** (or whatever your BIOS calls reszable BAR/large BAR, etc.) enabled in BIOS/UEFI, so there is 64-bit address space for the window.
- The 1080 Ti must not be driving a display: nothing may have it open while the script runs. The script lists
  anything that does (`fuser` on `/dev/nvidia*` and the card's DRM nodes), and you close those first.
- The bridge above the card supports a 64-bit prefetchable window, and nothing else sits behind it. The script checks
  both.
- Root, `python3`, `pciutils` (`setpci`, `lspci`), `psmisc` (`fuser`).

## Usage

```sh
sudo ./1080ti-rebar.sh              # 16 GiB
sudo ./1080ti-rebar.sh --size 4G    # 256M 512M 1G 2G 4G 8G 16G 32G - use 16G for the full VRAM range on an 11GB card
sudo ./1080ti-rebar.sh --restore    # back to 256 MiB
sudo ./1080ti-rebar.sh --status
```

Check the result:

```sh
❯ nvidia-smi -q -d MEMORY

==============NVSMI LOG==============

Timestamp                                              : Thu Dec 17 09:57:29 2026
Driver Version                                         : 580.196.07
CUDA Version                                           : 13.0

Attached GPUs                                          : 1
GPU 00000000:01:00.0
    FB Memory Usage
        Total                                          : 11264 MiB
        Reserved                                       : 99 MiB
        Used                                           : 3 MiB
        Free                                           : 11164 MiB 
    BAR1 Memory Usage
        Total                                          : 16384 MiB #16G BAR (for 11gb cards) - this will say 256 when ReBAR isn't on
        Used                                           : 5 MiB
        Free                                           : 16379 MiB 
    Conf Compute Protected Memory Usage
        Total                                          : 0 MiB
        Used                                           : 0 MiB
        Free                                           : 0 MiB

vulkaninfo | grep -B2 -A4 'propertyFlags = 0x0007' # DEVICE_LOCAL | HOST_VISIBLE in the large VRAM heap
```

### At boot

The setting is lost on reboot. `1080ti-rebar.service` applies it at every boot, before the display manager and
`nvidia-persistenced` start:

```sh
sudo install -m 755 1080ti-rebar.sh /usr/local/bin/
sudo install -m 644 1080ti-rebar.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable 1080ti-rebar.service
```

If the nvidia driver is already bound at that point, the script unbinds it, applies the size and binds it again. If
your setup loads the nvidia driver later through a service of its own, order the unit before that service too, so it
runs while the card has no driver:

```ini
# /etc/systemd/system/1080ti-rebar.service.d/order.conf
[Unit]
Before=my-nvidia-load.service
```

Check it after a boot: `journalctl -u 1080ti-rebar.service -b` and `nvidia-smi -q -d MEMORY | grep -A1 BAR1`.

### Programs that hold the card

Currently the card can't be unbound while a program has it open, and the script refuses to run then. Desktop programs often
open an NVIDIA card they never draw on, because their EGL or Vulkan loader starts every driver it finds (seen here
with a Qt polkit agent and GNOME Calendar). `sudo fuser -v /dev/nvidia*` lists them. To keep one program off the
NVIDIA card, start it with only the other GPU's drivers visible, for example:

```sh
__EGL_VENDOR_LIBRARY_FILENAMES=/usr/share/glvnd/egl_vendor.d/50_mesa.json \
VK_DRIVER_FILES=/usr/share/vulkan/icd.d/radeon_icd.json  some-program
```

(in a systemd user service: `Environment=` lines in a drop-in; for a D-Bus activated program: a copy of its
`.service` file in `~/.local/share/dbus-1/services/` with the variables added to `Exec=`).

### Passing the card to a VM

Not tested. A VFIO passthrough resets the card, which sets `0x1708` back to 256 MiB while the host still has the
large window assigned. I assume you'd have to get the KVM itself to set the register.

## Other cards

Only the GTX 1080 Ti (`10de:1b06`) is accepted. **Other Pascal GPUs may use the same register**, but this is untested:
`--force` lets the script try one, and the decode check falls back to 256 MiB if the card does not follow.

## Windows

I haven't tested. However, if Windows display driver can handle a driver reset (I would guess it does when updating), then I see no reason why it wouldn't work. It would _very likely_ work if it wasn't running a display, like in my setup.

The Linux driver just accepts the new BAR size. I have no idea if the Windows driver would. It could result in a crash.

Just note this sh would need to be changed to work for Windows.
