#!/usr/bin/env bash
# 01-install-xrt.sh — install XRT and inspect the Alveo U50.
#
#   sudo bash 01-install-xrt.sh
#
# WHY THE UBUNTU PACKAGES AND NOT AMD'S .deb
#   On Ubuntu 26.04 with kernel 7.0: XRT's xocl/xclmgmt are DKMS
#   kernel modules, and AMD's 2022.2 XRT targets kernel 5.x -- it will not
#   compile. Even AMD's newest .deb targets 22.04/24.04 with kernel 6.8.
#   Ubuntu 26.04 carries XRT 2.21.75 in its own archive, built by the
#   distribution against this kernel. That is the only combination here with
#   any reason to work.
#
#   The Vivado TOOLS are a separate question and are version-pinned to 2022.2
#   for the U50 platform; that is userspace and does not care about the
#   kernel. Runtime and toolchain versions are decoupled on purpose.
#
# This script does NOT flash the card. Flashing needs AMD's deployment shell,
# which is behind a login, and a COLD power cycle afterwards.

set -uo pipefail
[ "$(id -u)" -eq 0 ] || { echo "run as root: sudo bash $0"; exit 1; }

say() { printf '\n=== %s ===\n' "$1"; }

say "1/5  the card, before anything"
lspci -d 10ee: || { echo "NO XILINX DEVICE ON THE PCIe BUS."; echo \
  "Check the card is seated and its PCIe AUX power cable is connected."; exit 1; }

golden=0
if lspci -d 10ee: | grep -qi "golden"; then
    golden=1
    echo
    echo "  Card reports GOLDEN IMAGE: factory state, no user shell."
    echo "  It will need flashing (step 5) before it can run anything."
fi

say "2/5  installing XRT from the Ubuntu archive"
apt-get update -qq || { echo "apt update failed"; exit 1; }
apt-get install -y \
    xrt-xocl-dkms libxrt-alveo2 libxrt-utils libxrt-utils-alveo \
    libxrt-dev libxrt2 python3-xrt \
    || { echo "XRT install FAILED"; exit 1; }

say "3/5  did the DKMS module actually build?"
# A DKMS package installs happily even when the module fails to compile. The
# only proof is the module being present for THIS kernel.
if dkms status 2>/dev/null | grep -i xrt; then :; else echo "  (dkms status lists no xrt)"; fi
if modinfo xocl >/dev/null 2>&1; then
    echo "  xocl module present for kernel $(uname -r)"
else
    echo "  *** xocl NOT built for kernel $(uname -r)"
    echo "  *** build log: /var/lib/dkms/xrt/*/build/make.log"
    echo "  *** this is the kernel-7.0 risk; stop here and report the log"
    exit 1
fi

modprobe xocl 2>/dev/null
modprobe xclmgmt 2>/dev/null
echo "  loaded modules:"; lsmod | grep -E "xocl|xclmgmt" || echo "    (none loaded yet -- expected while the card is golden)"

say "4/5  what XRT sees"
if [ -f /opt/xilinx/xrt/setup.sh ]; then . /opt/xilinx/xrt/setup.sh; fi
command -v xbutil  >/dev/null && xbutil  examine 2>&1 | head -25 || echo "  (xbutil not on PATH)"
echo
command -v xbmgmt >/dev/null && xbmgmt examine 2>&1 | head -25 || echo "  (xbmgmt not on PATH)"

say "5/5  next step"
if [ "$golden" -eq 1 ]; then
cat <<'EOF'
  The card is in golden/factory state. To make it usable:

  1. Download from the AMD Alveo U50 page (needs an AMD account):
       xilinx-u50-gen3x16-xdma-5-202210-1-*_all.deb        (deployment)
       xilinx-u50-gen3x16-xdma-5-202210-1-dev-*_all.deb    (development)

  2. sudo apt install ./xilinx-u50-gen3x16-xdma-*.deb

  3. sudo xbmgmt program --base --device <BDF>          # BDF from step 1

  4. FULL COLD POWER CYCLE. Not `reboot`. The card latches the new shell
     only when it loses standby power, and a warm reboot leaves it running
     the golden image with a confusing half-updated state.

  5. Re-run this script. A shelled U50 shows TWO PCIe functions instead of
     one, and `xbutil examine` names the platform.
EOF
else
  echo "  Card is not in golden state; check xbutil examine output above."
fi
echo
