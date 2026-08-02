#!/usr/bin/env bash
# 02-flash-card.sh — supply the ERT firmware, finish the platform install, flash.
#
#   sudo bash 02-flash-card.sh
#
# THE PROBLEM
#   xilinx-u50-gen3x16-xdma-base's postinst builds partition.xsabin by wrapping
#   the 88 MB partition.mcs together with three firmware blobs named in
#   partition_metadata.json: cmc (u50 1.0), sc-fw (u50 5), and ert (v30, major
#   3). The first two arrived in their own .debs. The third ships only in AMD's
#   XRT package, at /opt/xilinx/xrt/share/fw/.
#
#   Ubuntu 26.04's XRT does not carry it. That is not a DFSG strip -- the
#   Files-Excluded list covers only AIE test ELFs -- Ubuntu's XRT build is
#   simply NPU-oriented and ships Alveo libraries without Alveo card firmware.
#   The postinst dies with "Required ert firmware install directory not found",
#   leaving a ZERO-BYTE partition.xsabin behind.
#
# WHAT THIS DOES
#   Extracts ONLY the firmware directory out of AMD's XRT .deb and installs
#   nothing from it. AMD's XRT cannot be installed here anyway: xocl/xclmgmt
#   are DKMS modules targeting kernel 5.x/6.8 and this box runs 7.0. Ubuntu's
#   XRT 2.21.75 keeps driving the card; we borrow one blob that the platform
#   was built against in the first place.

set -uo pipefail
[ "$(id -u)" -eq 0 ] || { echo "run as root: sudo bash $0"; exit 1; }
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
say() { printf '\n=== %s ===\n' "$1"; }

say "1/6  locating AMD's XRT package"
DEB=$(ls "$HERE"/xrt_*-xrt.deb 2>/dev/null | head -1)
if [ -z "$DEB" ]; then
    echo "  No xrt_*-xrt.deb in $HERE"
    echo "  Needed: the FULL runtime, e.g. xrt_202210.2.13.466_20.04-amd64-xrt.deb"
    echo "  NOT the xbflash2 package -- that is a utility and carries no firmware."
    exit 1
fi
echo "  $(basename "$DEB")"

say "2/6  extracting the firmware only"
TMP=$(mktemp -d)
dpkg-deb -x "$DEB" "$TMP" || { echo "  extract failed"; rm -rf "$TMP"; exit 1; }
if [ ! -d "$TMP/opt/xilinx/xrt/share/fw" ]; then
    echo "  no share/fw in this package. Contents under /opt/xilinx/xrt:"
    find "$TMP/opt/xilinx/xrt" -maxdepth 2 -type d 2>/dev/null | head
    rm -rf "$TMP"; exit 1
fi
mkdir -p /opt/xilinx/xrt/share/fw
cp -v "$TMP"/opt/xilinx/xrt/share/fw/* /opt/xilinx/xrt/share/fw/
rm -rf "$TMP"
echo; echo "  installed:"; ls -la /opt/xilinx/xrt/share/fw/ | tail -n +2

say "2b/6  shimming the two AMD paths create_xsabin.sh hardcodes"
# The script reaches for exactly two things under AMD's install prefix:
#     /opt/xilinx/xrt/bin/xclbinutil
#     /opt/xilinx/xrt/setup.sh
# Ubuntu ships xclbinutil at /usr/bin and has no setup.sh at all, because
# FHS layout needs no environment shim. Point the first at the real binary and
# provide a minimal second; nothing is copied, so XRT stays entirely Ubuntu's.
mkdir -p /opt/xilinx/xrt/bin
ln -sfn "$(command -v xclbinutil)" /opt/xilinx/xrt/bin/xclbinutil
echo "  xclbinutil -> $(readlink -f /opt/xilinx/xrt/bin/xclbinutil)"
"$(command -v xclbinutil)" --version 2>&1 | head -2 | sed 's/^/    /'

cat > /opt/xilinx/xrt/setup.sh <<'SETUP'
# Minimal stand-in for AMD's XRT setup.sh. Ubuntu installs XRT to FHS paths,
# so nothing needs prepending -- this exists only because AMD's platform
# scripts source it unconditionally.
export XILINX_XRT=/opt/xilinx/xrt
SETUP
chmod 644 /opt/xilinx/xrt/setup.sh
echo "  setup.sh stub written"

say "3/6  making the postinst idempotent, then configuring"
# The postinst is:
#     set -e
#     ln -s ...   x6
#     set +e
#     create_xsabin.sh ...
#
# All six links were created on the FIRST attempt, which then died at
# create_xsabin.sh for want of the ert firmware. On any re-run the first
# `ln -s` fails with "Already exists" and `set -e` aborts the script before it
# reaches the xsabin build -- so the package can never recover from its own
# partial install. Nothing we supply fixes that; the script has to be made
# re-runnable.
#
# `-f` alone is wrong here: three of the targets are DIRECTORIES, and
# `ln -sf target existing-symlink-to-dir` creates the link INSIDE the
# directory rather than replacing it. `-n` (--no-dereference) is what makes
# replacement correct.
POST=/var/lib/dpkg/info/xilinx-u50-gen3x16-xdma-base.postinst
cp -n "$POST" "$POST.orig" 2>/dev/null
sed -i 's|^ln -s |ln -sfn |' "$POST"
echo "  patched: $(grep -c '^ln -sfn ' "$POST") symlink commands now idempotent"

echo "  ert-v30 link resolves to:"
readlink -f /opt/xilinx/firmware/u50/gen3x16-xdma/base/firmware/ert-v30 || true
ls /opt/xilinx/firmware/u50/gen3x16-xdma/base/firmware/ert-v30/ 2>/dev/null | head -4

# `dpkg --configure` on an ALREADY-configured package exits non-zero. Treating
# every non-zero as failure turns a completed install into a hard stop, which
# is exactly what happened once here -- the xsabin had already been built
# successfully on the previous run.
if dpkg -l xilinx-u50-gen3x16-xdma-base 2>/dev/null | grep -q "^ii "; then
    echo "  already configured -- skipping"
elif ! dpkg --configure xilinx-u50-gen3x16-xdma-base; then
    echo "  configure failed -- the build log says:"
    tail -20 /opt/xilinx/firmware/u50/gen3x16-xdma/base/scripts/create_xsabin.log
    exit 1
fi

say "4/6  did the xsabin actually get built?"
# It failed once already leaving a zero-byte file, so existence proves nothing
# -- but SIZE proves nothing either unless symlinks are dereferenced. The
# postinst links base/partition.xsabin -> /lib/firmware/xilinx/<uuid>/..., and
# `stat -c%s` on that reports 70: the byte length of the target PATH STRING,
# not the file. Use -L.
ok=0
for f in /lib/firmware/xilinx/*/partition.xsabin \
         /opt/xilinx/firmware/u50/gen3x16-xdma/base/partition.xsabin; do
    [ -e "$f" ] || continue
    sz=$(stat -Lc%s "$f")
    tgt=$(readlink -f "$f")
    printf "  %-58s %10s bytes" "$f" "$sz"
    [ "$tgt" != "$f" ] && printf "  -> %s" "$(basename "$(dirname "$tgt")")"
    printf "\n"
    [ "$sz" -gt 1000000 ] && ok=1
done
[ "$ok" -eq 1 ] || { echo "  *** no xsabin over 1 MB anywhere -- build really did fail"; exit 1; }
echo "  xsabin OK"

say "5/6  installing the development platform"
D=$(ls "$HERE"/xilinx-u50-gen3x16-xdma-5-202210-1-dev_*.deb 2>/dev/null | head -1)
[ -n "$D" ] && { apt-get install -y "$D" || exit 1; }
xbmgmt examine --report platform 2>&1 | head -15

say "6/6  flashing"
BDF=$(lspci -d 10ee: | awk '{print $1}' | head -1)
echo "  xbmgmt program --base --device $BDF"
echo
if xbmgmt program --base --device "$BDF" --force; then
cat <<'EOF'

  FLASHED. Now power the machine FULLY OFF:

      sudo shutdown -h now

  then cut power at the PSU/wall for ~10 seconds. `reboot` will not do it --
  the card holds standby power and comes back on the old image.

  After the cold boot expect TWO PCIe functions and Device Ready = Yes.
EOF
else
    echo "  flash failed -- card is unharmed and still golden."
    exit 1
fi
