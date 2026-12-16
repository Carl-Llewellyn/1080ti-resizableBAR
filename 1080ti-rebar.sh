#!/usr/bin/env bash
# 1080ti-rebar.sh: give a GTX 1080 Ti a large BAR1 on Linux, live, until the next reboot or GPU reset.
# See README.md. Run as root.
set -uo pipefail

SIZE=16G DEV="" FORCE=0 MODE=apply
SUPPORTED="0x1b06"   # GP102 GeForce GTX 1080 Ti (the only card this was tested on)

usage() {
  cat <<'EOF'
Usage: sudo ./1080ti-rebar.sh [options]

  --size SIZE     BAR1 size: 256M 512M 1G 2G 4G 8G 16G 32G (default 16G; 16G covers all 11 GB of VRAM)
  --restore       back to the stock 256M
  --status        show the current BAR1 size and exit
  --device BDF    the GPU's PCI address (e.g. 0000:01:00.0), if there is more than one 1080 Ti
  --force         allow a GPU other than the GTX 1080 Ti (untested)
  -h, --help      this help
EOF
}

die() { echo "error: $*" >&2; exit 1; }
say() { echo "==> $*"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --size) SIZE="${2:?--size needs a value}"; shift ;;
    --restore) SIZE=256M ;;
    --status) MODE=status ;;
    --device) DEV="${2:?--device needs a PCI address}"; shift ;;
    --force) FORCE=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage; exit 1 ;;
  esac
  shift
done

case "$SIZE" in
  256M) N=2 ;; 512M) N=3 ;; 1G) N=4 ;; 2G) N=5 ;; 4G) N=6 ;; 8G) N=7 ;; 16G) N=8 ;; 32G) N=9 ;;
  *) die "unknown size '$SIZE' (use 256M 512M 1G 2G 4G 8G 16G 32G)" ;;
esac
WANT=$(( (64 << N) << 20 ))   # BAR1 bytes = 64 MiB << N

[ "$(id -u)" = 0 ] || die "run as root (sudo)"
for c in python3 setpci lspci fuser; do command -v $c >/dev/null || die "needs '$c'"; done

S=/sys/bus/pci/devices

# One 32-bit MMIO read or write through a sysfs PCI resource file: mmio FILE OFFSET [VALUE]
mmio() {
  python3 -I -c '
import mmap, os, struct, sys
path, off = sys.argv[1], int(sys.argv[2], 0)
fd = os.open(path, os.O_RDWR | os.O_SYNC)
page = off & ~0xfff
m = mmap.mmap(fd, 0x1000, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE, offset=page)
o = off - page
if len(sys.argv) > 3:
    m[o:o + 4] = struct.pack("<I", int(sys.argv[3], 0) & 0xffffffff)
print("0x%08x" % struct.unpack("<I", m[o:o + 4])[0])' "$@"
}

# --- find the GPU, its audio function and the bridge above it -------------------------------------------------------
if [ -z "$DEV" ]; then
  found=()
  for d in $S/*; do
    [ "$(cat $d/vendor)" = 0x10de ] || continue
    [ "$(cat $d/class)" = 0x030000 ] || [ "$(cat $d/class)" = 0x030200 ] || continue
    if [ $FORCE = 1 ] || [ "$(cat $d/device)" = "$SUPPORTED" ]; then found+=("$(basename $d)"); fi
  done
  [ ${#found[@]} = 0 ] && die "no GTX 1080 Ti found (another NVIDIA GPU: --device BDF --force)"
  [ ${#found[@]} -gt 1 ] && die "more than one found (${found[*]}): pick one with --device"
  DEV=${found[0]}
fi
[ -e $S/$DEV ] || die "no PCI device $DEV"
[ "$(cat $S/$DEV/vendor)" = 0x10de ] || die "$DEV is not an NVIDIA device"
if [ $FORCE = 0 ] && [ "$(cat $S/$DEV/device)" != "$SUPPORTED" ]; then
  die "$DEV is not a GTX 1080 Ti (device $(cat $S/$DEV/device)); --force to try anyway"
fi
AUD=${DEV%.*}.1; [ -e $S/$AUD ] || AUD=""
BRIDGE=$(basename "$(readlink -f $S/$DEV/..)")
case "$(cat $S/$BRIDGE/class 2>/dev/null)" in 0x0604*) ;; *) die "$DEV has no PCI bridge above it ($BRIDGE)";; esac

drv() { [ -L $S/$1/driver ] && basename "$(readlink -f $S/$1/driver)" || true; }
bar1() { [ -e $S/$DEV/resource1 ] && stat -c %s $S/$DEV/resource1 || echo 0; }
human() { local b=$1; if [ $b -ge $((1 << 30)) ]; then echo "$((b >> 30)) GiB"; else echo "$((b >> 20)) MiB"; fi; }

status() {
  echo "GPU:     $DEV ($(lspci -s $DEV | cut -d' ' -f2-))"
  echo "bridge:  $BRIDGE"
  echo "driver:  $(drv $DEV || true)"
  echo "BAR1:    $(human "$(bar1)")"
  if [ "$(drv $DEV)" = nvidia ] && command -v nvidia-smi >/dev/null; then
    echo "nvidia:  BAR1 $(nvidia-smi -i "$DEV" -q -d MEMORY 2>/dev/null \
      | awk '/BAR1 Memory Usage/{f=1} f&&/Total/{print $3, $4; exit}')"
  fi
}
[ $MODE = status ] && { status; exit 0; }

# --- checks before touching anything --------------------------------------------------------------------------------
others=$(ls $S/$BRIDGE 2>/dev/null | grep -E '^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$' \
  | grep -v -e "^$DEV$" ${AUD:+-e "^$AUD$"} | tr '\n' ' ' || true)
[ -z "$others" ] || die "other devices share the bridge $BRIDGE ($others): not safe to re-enumerate it"
pref=$(setpci -s $BRIDGE PREF_MEMORY_BASE.w 2>/dev/null) || die "cannot read $BRIDGE's config space"
[ $(( 0x$pref & 0xf )) = 1 ] || die "bridge $BRIDGE has no 64-bit prefetchable window: a large BAR1 cannot be placed"

nodes=(/dev/nvidia[0-9]* /dev/nvidiactl /dev/nvidia-modeset)
for c in $S/$DEV/drm/card* $S/$DEV/drm/renderD*; do [ -e "$c" ] && nodes+=("/dev/dri/$(basename $c)"); done
users=$(for n in "${nodes[@]}"; do [ -e "$n" ] && fuser "$n" 2>/dev/null; done | tr -s ' ' '\n' | sort -u | grep . || true)
if [ -n "$users" ]; then
  echo "These processes have the GPU open; close them first (a desktop session drawing on this GPU cannot be moved):" >&2
  for p in $users; do echo "  $p $(tr '\0' ' ' < /proc/$p/cmdline 2>/dev/null | cut -c1-100)" >&2; done
  exit 1
fi

GPU_DRV=$(drv $DEV); AUD_DRV=${AUD:+$(drv $AUD)}
say "GPU $DEV (driver ${GPU_DRV:-none}), bridge $BRIDGE, BAR1 $(human "$(bar1)") -> $SIZE"

rebind() {
  [ -n "$GPU_DRV" ] && [ -e /sys/bus/pci/drivers/$GPU_DRV ] && echo $DEV > /sys/bus/pci/drivers/$GPU_DRV/bind 2>/dev/null
  [ -n "$AUD_DRV" ] && [ -e /sys/bus/pci/drivers/$AUD_DRV ] && echo $AUD > /sys/bus/pci/drivers/$AUD_DRV/bind 2>/dev/null
  return 0
}

# --- unbind, set the decode size --------------------------------------------------------------------------------------
for f in $AUD $DEV; do [ -L $S/$f/driver ] && echo $f > $S/$f/driver/unbind; done
echo on > $S/$DEV/power/control 2>/dev/null       # keep it in D0 (BAR0 reads 0xffffffff in D3hot)
setpci -s $DEV COMMAND=0002:0002                   # memory decode on
boot0=$(mmio $S/$DEV/resource0 0x0)
[ "$boot0" != 0xffffffff ] || { rebind; die "BAR0 does not respond (0xffffffff); nothing changed, driver rebound"; }

reg=$(mmio $S/$DEV/resource0 0x1708)
val=$(printf '0x%08x' $(( 0x80000000 | N )))      # bit 31 = take this size, bits 3:0 = N (64 MiB << N)
got=$(mmio $S/$DEV/resource0 0x1708 $val)
say "register 0x1708: $reg -> $got"
[ "$got" = "$val" ] || { rebind; die "the register did not take the value; nothing else changed, driver rebound"; }

# --- re-enumerate: the kernel sizes a fresh bridge window and places it (above 4 GiB for a large BAR) -----------------
reenumerate() {
  for f in $AUD $DEV; do [ -e $S/$f ] && echo 1 > $S/$f/remove; done
  setpci -s $BRIDGE PREF_MEMORY_BASE.w=fff0 PREF_MEMORY_LIMIT.w=0000 PREF_BASE_UPPER32.l=0 PREF_LIMIT_UPPER32.l=0
  echo 1 > $S/$BRIDGE/remove
  echo 0 > /sys/bus/pci/drivers_autoprobe          # no driver may grab the GPU before it is checked
  echo 1 > /sys/bus/pci/rescan
  udevadm settle -t 10 2>/dev/null || sleep 2
  echo 1 > /sys/bus/pci/drivers_autoprobe
  [ -L $S/$BRIDGE/driver ] || echo $BRIDGE > /sys/bus/pci/drivers/pcieport/bind 2>/dev/null
  [ -e $S/$DEV ] || die "the GPU did not come back after the rescan (a reboot restores it)"
}
say "re-enumerating behind $BRIDGE"
reenumerate

fallback() {   # something is wrong with the large BAR: go back to 256 MiB and give the card back
  echo "$1" >&2
  echo on > $S/$DEV/power/control 2>/dev/null; setpci -s $DEV COMMAND=0002:0002
  mmio $S/$DEV/resource0 0x1708 0x80000002 >/dev/null
  reenumerate; rebind
  die "restored the stock 256 MiB BAR1 ($(human "$(bar1)")); driver rebound"
}

have=$(bar1)
[ "$have" = "$WANT" ] || fallback "BAR1 is $(human "$have") after the rescan, not $SIZE (no room for the window? see dmesg)"

# --- check that the card really decodes the whole BAR before any driver uses it ----------------------------------------
setpci -s $DEV COMMAND=0002:0002
ur() { awk '/UnsupReq/{print $2}' $S/$DEV/aer_dev_nonfatal 2>/dev/null || echo 0; }
u0=$(ur); bad=0
for off in 0x0 0x0ffff000 0x10000000 0x40000000 0x100000000 0x200000000; do
  [ $(( off + 0x1000 )) -le $have ] || continue
  r=$(mmio $S/$DEV/resource1 $off 0x5a5a1234) || { bad=1; break; }
  [ "$r" = 0xffffffff ] && bad=1
done
[ "$(ur)" = "$u0" ] || bad=1
[ $bad = 0 ] || fallback "the card does not decode the whole BAR1 (Unsupported Request or no reply)"
say "BAR1 decode checked: no errors"

rebind
udevadm settle -t 10 2>/dev/null || sleep 2
say "done"; status
