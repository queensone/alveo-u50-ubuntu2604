# Alveo U50 on Ubuntu 26.04 / kernel 7.0

Getting a factory-fresh **Alveo U50** working on **Ubuntu 26.04 LTS with kernel
7.0**, using Ubuntu's own XRT package instead of AMD's.

Verified 2026-08-02: card went from `xilinx_u50_GOLDEN_9` to
`xrt-smi validate --run verify` → **PASSED**.

```
c2:00.0  Alveo U50 XMDA Platform   (mgmt)
c2:00.1  Device 5021               (user)

Shell        : xilinx_u50_gen3x16_xdma_base_5
Logic UUID   : 44654095-25B4-C06A-EC6D-0B479D3FEBE8
SC Version   : 5.2.18
Device Ready : Yes
```

## Why this exists

AMD's supported matrix for XRT stops at **Ubuntu 24.04 / kernel 6.8**. On
26.04 the documented path fails immediately and then keeps failing in ways
whose error messages do not name the real cause.

The core problem: **AMD's Alveo platform packages assume AMD's monolithic
`/opt/xilinx/xrt` install, and Ubuntu ships XRT the Debian way** — split
packages, FHS paths, no `setup.sh`. Seven separate breakages follow from that.

Installing AMD's own XRT is not the answer: `xocl`/`xclmgmt` are DKMS modules
targeting kernel 5.x–6.8 and will not compile against 7.0. Ubuntu's XRT
2.21.75 *does* build against it, cleanly.

**Runtime and toolchain are decoupled.** XRT 2.21.75 drives the card; Vivado
2022.2 builds for it, pinned by the platform version. The tools are userspace
and do not care about the kernel.

## What you need

| | |
|---|---|
| Ubuntu 26.04, kernel 7.0 | `xrt-xocl-dkms 2.21.75` from the archive |
| From the [AMD U50 page](https://www.amd.com/en/support/downloads/alveo-downloads.html/accelerators/alveo/u50.html) | Deployment Target Platform (`.tar.gz`) |
| | Development Target Platform (`-dev_*.deb`) |
| | **Xilinx Runtime** (`xrt_*-xrt.deb`) — only one file is taken from it |

The XRT .deb is **not installed**. Exactly one directory is extracted from it:
`/opt/xilinx/xrt/share/fw/`, which holds the ERT firmware blob Ubuntu doesn't
ship. See obstacle 3.

## Usage

```bash
# put all the .debs (and the extracted deployment tarball) in this directory
tar xzf xilinx-u50-gen3x16-xdma_*-all.deb.tar.gz
./build-shim.sh
sudo ./01-install-xrt.sh
sudo ./02-flash-card.sh
sudo shutdown -h now          # COLD power cycle, ~10s at the wall
sudo ./02-flash-card.sh       # second pass updates the SC firmware
sudo shutdown -h now          # cold cycle again
xrt-smi validate --device <BDF> --run verify
```

Two flashes are required, and both cold cycles are mandatory. See below.

## The seven obstacles

### 1. Nothing provides the package name `xrt`

AMD's platform `.debs` declare `Depends: xrt (>= 2.13.0), xrt (<< 3)`. Ubuntu
splits that runtime across `libxrt2`, `libxrt-alveo2`, `libxrt-utils-alveo`
and `xrt-xocl-dkms`. No package is called `xrt`, so every platform package is
unsatisfiable even though the runtime is present and far newer than required.

`xrt-compat-shim` ships **no files** and declares the truth: it depends on the
split packages that together *are* XRT 2.21.75.

**Its version must be un-epoched.** Ubuntu's packages carry epoch 1, and under
Debian ordering an epoch dominates the comparison:

```
dpkg --compare-versions 1:2.21.75+dfsg-4 lt 3   ->  false    # fails << 3
dpkg --compare-versions 2.21.75-1        lt 3   ->  true
```

A shim built with Ubuntu's own version string satisfies `>= 2.13.0` and then
fails `<< 3`, with an error that does not mention epochs.

### 2. Install order

`-base` depends on `-validate`, `-cmc` and `-sc-fw`. The order a person would
describe ("the shell, then its test vectors") is backwards.

```
shim -> cmc -> sc-fw -> validate -> base -> dev
```

### 3. The ERT firmware isn't in Ubuntu's XRT

`-base`'s postinst builds `partition.xsabin` by wrapping the 88 MB
`partition.mcs` together with three firmware blobs named in
`partition_metadata.json`: `cmc`, `sc-fw`, and **`ert` v30 major 3**. The first
two arrive in their own `.debs`. The third ships only in AMD's XRT, at
`/opt/xilinx/xrt/share/fw/sched_v30.bin`.

Without it:

```
Required ert firmware install directory not found at /opt/xilinx/xrt/share/fw.
Unable to build xsabin files
```

…and a **zero-byte `partition.xsabin`** is left behind.

**This is not a DFSG strip.** `Files-Excluded` in the Debian copyright covers
only AIE test ELFs, and the "download missing archive" message in `xrt-smi`
points at `github.com/Xilinx/VTD` — validation *test data*, not firmware.
Ubuntu's XRT build is NPU-oriented: Alveo libraries, no Alveo card firmware.

It is also **not in XRT's source tarball** — AMD compiles ERT with the
MicroBlaze toolchain at packaging time, so only their binary package has it.

### 4. The postinst is not idempotent

```bash
set -e
ln -s ...   # x6
set +e
create_xsabin.sh ...
```

The six links are created on the first attempt, which then dies at
`create_xsabin.sh`. On any re-run the first `ln -s` fails with `Already
exists` and `set -e` aborts **before reaching the xsabin build** — so the
package can never recover from its own partial install, no matter what you fix.

Patch to `ln -sfn`. Plain `-f` is wrong: three of the six targets are
directories, and `ln -sf target existing-symlink-to-dir` creates the link
*inside* the directory rather than replacing it. `-n` (`--no-dereference`) is
what makes replacement replace.

### 5. Hardcoded AMD tool paths

`create_xsabin.sh` reaches for exactly two things under AMD's prefix:

| expects | Ubuntu has |
|---|---|
| `/opt/xilinx/xrt/bin/xclbinutil` | `/usr/bin/xclbinutil` |
| `/opt/xilinx/xrt/setup.sh` | nothing — FHS needs no env shim |

Symlink the first, stub the second.

### 6. Verifying the xsabin by size (a trap)

The postinst links `base/partition.xsabin` → `/lib/firmware/xilinx/<uuid>/…`.
`stat -c%s` on that reports **70** — the byte length of the target *path
string*, not the file. Since the build genuinely does leave a zero-byte file
when it fails, a size check is the right idea; it just has to dereference.
Use `stat -Lc%s`.

### 7. `dpkg --configure` on an already-configured package

Exits non-zero. If your script treats every non-zero as fatal, a *completed*
install becomes a hard stop. Guard on `^ii`.

## Two flashes, two cold cycles

The first flash reports:

> `Factory or Recovery image detected. Reflash the device after the reboot to
> update the SC firmware.`

The satellite controller cannot be updated while the card runs from the golden
image — note `SC Version: INACTIVE` in the "Current Configuration" block. Flash
→ cold cycle → flash again → cold cycle. The second run adds *"Successfully
flashed the Satellite Controller (SC) image"*.

**Cold power cycle, not `reboot`.** The card holds standby power across a warm
reboot and comes back running the old image while the driver believes
otherwise — a confusing half-state that looks like a failed flash.

## Verifying, honestly

A DKMS package **installs successfully even when the module fails to compile.**
The only proof is the module existing for the running kernel:

```bash
modinfo xocl && lsmod | grep -E 'xocl|xclmgmt'
```

`01-install-xrt.sh` checks this explicitly and stops with the path to
`/var/lib/dkms/xrt/*/build/make.log` rather than continuing on a false
success.

## Licence

Apache-2.0. The scripts and the shim are ours; the firmware and platform
packages are AMD's and are neither redistributed nor modified here — the
scripts only rearrange what you download yourself.
