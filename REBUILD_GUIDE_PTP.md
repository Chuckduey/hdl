# ZCU102 + AD9083 EVB + SFP0 10GbE / IEEE 1588 PTP: rebuild guide

Written 2026-12-10 for someone who has not built a Vivado release or a Linux kernel before.
Follow the parts in order. Every command can be copied as-is; text in `<angle brackets>` is
something you replace with your own value.

> **Status of this guide (updated 2026-12-17).** All fixes below have been built and tested on the
> board. Result: 10G link up, TX/RX hardware timestamps correct, `ptp4l` locks to a MasterClock
> GMR1000 with robust sigma of about 46 ns (see Part J), no crash in 42 h of uptime. Part F tells
> you how to prove each fix, and Part I tells you how to go back.

---------------------------------------------------------------------------------------------

## 0. The short version

### What was wrong (5 separate problems, all found from your data)

| # | Problem | Evidence | Fix | Needs |
|---|---------|----------|-----|-------|
| 1 | **Port timers ran at x0.625** (the driver told them their clock was 4 ns, but the MAC clock is 6.4 ns) | `ptp_regs.py`: TX/RX ran x0.6250; after writing 6.4 ns they ran x1.0000 | Kernel patch 0001 + `xlnx,port-period-ps = <6400>` in the device tree | kernel + DTB |
| 2 | **Port timers drift against the system timer** (4.6 ppm TX, 8.5 ppm RX, never re-synchronised) | `ptp_regs.py` after the period fix: offset kept growing, e.g. -23 us, -47 us, -70 us every 5 s | The timer-syncer IP was built with `CORE_CONFIGURATION 0` (port timers free-run). AMD's reference uses `1` + `RESYNC_CLK_PERIOD 6400` | **new bitstream** |
| 3 | **RX timestamp records were corrupted / out of step** (FIFO slowly filled up with stale records, words shifted) | RX-ts FIFO grew ~0.5 % of frames and ended up full (2048 words = 13 s of lag) | My RX glue ran on `rx_clk_out`, but PG210 says `rx_ptp_tstamp_*` belong to the `rx_core_clk` domain (= `tx_clk_out` in this design). Sampling a strobe in the wrong, asynchronous clock domain loses/duplicates it | **new bitstream** (+ kernel patch 0002 as a safety net) |
| 4 | **Stale RX timestamp records** (a frame the MAC timestamps but never delivers leaves one 12-byte record behind; every later frame then gets an older frame's timestamp) | `fifo_dump.py watch`: `RDFO` stuck at 510-1332 words; `hwts_check.py rx`: `sw-hw` 3-5 s. With traffic flowing, patch 0003 never sees an idle gap: 8 times in 8.5 h a Sync inherited a stale record and ptp4l slewed the clock by up to 4.5 ms (Part J2) | Kernel patch 0003 resets the FIFO after 5 ms of RX idle. Kernel patch 0004, while a frame is being completed, drops any older record still queued and keeps the newest (`dmesg`: `dropped N stale record(s) under load`). 0004 is written, not yet built | kernel |
| 5 | **ptp4l could not steer the clock** (offset grew about 470 ns every second, servo never locked). `ptp_xilinx.c` with `xlnx,timer-syncer-1588-2.0` writes the frequency adjustment to period registers 0x130/0x134, which do not exist in this IP; the live system-timer period is at 0x034/0x038 | `ptp_regs.py --sys-ppm 100`: writing 0x034/0x038 made sys, tx and rx all run x1.000097-x1.000099; 0x130/0x134 read 0 | DT compatible `xlnx,timer-syncer-1588-3.0` in `sfp10g.dtso` (the driver then uses 0x034/0x038) | **DTB only** |

Also found while reading the driver: it busy-waits **up to 1 second per frame** inside
interrupt/softirq context if the timestamp FIFO holds a partial record. That is a very plausible
contributor to hangs/crashes after many hours, so it is capped to 100 microseconds (patch 0002).
The "crash after about 12 hours" is **not proven** to be fixed by this rebuild; Part G sets up the
logging that will prove it either way.

### What you will do

```
 Part A  Vivado box (Ubuntu 24.04)  : build the new bitstream (system_top.bit + system_top.xsa)   ~1-3 h
 Part B  Vitis box  (Ubuntu 18.04)  : build FSBL/PMUFW + BOOT.BIN                                  ~15 min
 Part C  either box                 : build the device tree (system_B.dtb)                         ~2 min
 Part D  Ubuntu 24.04               : patch + build the kernel (Image)                             ~30-60 min
 Part E  PC with the SD card        : back up the card, copy 3 files
 Part F  the board                  : prove the fixes (checklist with pass/fail numbers)
 Part G  the board                  : crash capture + soak test (this is how you chase the 12 h crash)
```

---------------------------------------------------------------------------------------------

## 1. What changed in the repository

All paths are relative to the repo root (`C:\fpga_work\ADI_HDL`, on Linux wherever you copied it).

| File | Change |
|------|--------|
| `projects/ad9083_evb/zcu102/sfp_10g_ptp_bd.tcl` | RX timestamp glue and its clock-crossing FIFO moved to `sfp_core_clk` (= `rx_core_clk`); the now-unused RX reset generator was removed; timer syncer set to `CORE_CONFIGURATION 1` and `RESYNC_CLK_PERIOD 6400`; the resulting syncer settings are printed in the build log |
| `projects/ad9083_evb/zcu102/sfp10g_ptp_rx_glue.v` | Comments only (documents the clock domain). The logic is unchanged |
| `DeviceTreeBoot/sfp10g.dtso` | Adds `xlnx,port-period-ps = <6400>;` to the PTP timer node; PTP timer `compatible` is `xlnx,timer-syncer-1588-3.0` (**required**, see problem 5); DMA node has **no** `xlnx,include-dre` |
| `DeviceTreeBoot/kernel_patches/0001-...patch` | `ptp_xilinx.c`: port timers get their own period (from the new DT property) instead of the 4 ns of the 250 MHz timer clock |
| `DeviceTreeBoot/kernel_patches/0003-...patch` | `xilinx_axienet_main.c/.h`: self-healing RX timestamp FIFO. A frame the MAC timestamps but never delivers leaves one stale record behind, and every later frame then gets an older frame's timestamp (measured: 170 stale records = 3-5 s error, growing for hours). After 5 ms of RX idle the FIFO is reset, so any stale record is dropped |
| `DeviceTreeBoot/kernel_patches/0004-...patch` | `xilinx_axienet_main.c`: same leak, but while traffic is flowing (the idle reset never runs). If the FIFO already holds 2 or more records when a frame completes, the older ones are dropped and the frame keeps the newest. Stops one stale record from slewing ptp4l (measured: up to 4.5 ms, about 10 s to settle) |
| `DeviceTreeBoot/kernel_patches/0002-...patch` | `xilinx_axienet_main.c`: bounded (100 us) polling instead of up to 1 s; exactly one 12-byte record per frame; a record is validated (pad word 0, ns < 1e9) and the FIFO is re-synchronised instead of delivering a wrong timestamp; rate-limited error messages |
| `ZCU102-PTP/ptp_regs.py`, `fifo_dump.py` | Register reads now use real 32-bit accesses (the old 4-byte slice read twice on aarch64 and *popped two FIFO words per read*) |
| `ZCU102-PTP/soak_logger.py` | New. One-line-per-30-s health log that survives a crash |
| `ZCU102-PTP/ptp_regs.py` | `--sys-ppm N` writes the system-timer period (0x034/0x038) with an N ppm error; shows the "system period (v3)" line. Use it to prove the timer really can be steered; `--sys-ppm 0` restores 4.000000 ns |
| `ZCU102-PTP/mac_stats.py` | Reads the PG210 MAC statistics counters (base 0x84B00000) next to the driver's `rx_packets`, plus the number of resync messages per interval. Used to look for the source of leaked RX records (`rx_bad_code`, `rx_framing_err` = marginal link) |
| `ZCU102-PTP/hwts_check.py` | Also prints `sw-hw` (software RX timestamp minus hardware timestamp) |

The old SD-card guide `DeviceTreeBoot/SDCARD_STEPS.md` is superseded by this file. Its `hsi` commands do
not work on your tools (you correctly used `xsct`); the working version is in Part B.

---------------------------------------------------------------------------------------------

## 2. Words you will meet (read once)

| Term | Meaning |
|------|---------|
| **Block design (BD)** | The Vivado drawing of the FPGA design. Here it is *generated by a script* (`sfp_10g_ptp_bd.tcl`), so you never edit it by hand |
| **Bitstream (`system_top.bit`)** | The file that configures the FPGA fabric |
| **XSA (`system_top.xsa`)** | A package describing the hardware (clocks, PS settings). Vitis uses it to build the boot firmware |
| **FSBL / PMUFW** | First-stage boot loader and the PMU firmware. They initialise the Zynq chip from the XSA, so they must match the hardware |
| **`BOOT.BIN`** | One file that bundles FSBL + PMUFW + bitstream + ARM trusted firmware + U-Boot. The board boots from it |
| **Device tree (`system.dtb`)** | A description of the hardware for Linux ("there is an Ethernet MAC at 0x84B00000 ..."). An **overlay** adds nodes to an existing one |
| **Kernel `Image`** | The Linux kernel itself |
| **PS / PL** | Processing system (the ARM cores) / programmable logic (the FPGA fabric) |
| **PHC** | PTP hardware clock, `/dev/ptp0`; here it is the PL timer |

Your two Ubuntu machines have different roles (this is what worked before):

* **Ubuntu 24.04 + Vivado 2022.2** builds the hardware and the kernel.
* **Ubuntu 18.04 + Vitis 2022.2** builds `BOOT.BIN` (it has `xsct`, `bootgen`).

---------------------------------------------------------------------------------------------

## Part 0. Before you touch anything (15 minutes, do not skip)

1. **Keep what works.** The current SD card gives you a working 10G link (only the timestamps are
   wrong). On the card's boot partition make copies with a `.v1` suffix of:
   `BOOT.BIN`, `Image`, `system.dtb`. Do this **inside the card's boot partition and in the
   subfolder `zynqmp-zcu102-rev10-ad9083-fmc-ebz/`** (the files are duplicated there). To go back, copy the `.v1`
   files over the real names. Also keep a copy on your PC.
2. **Keep the original stock `system.dtb`** (the one that existed *before* the 10G overlay;
   your earlier `system.dtb.orig`). The overlay must always be applied to the **stock** file, never
   to a file that already contains the overlay (that creates duplicate nodes).
3. **Copy the repo to both Ubuntu machines** (zip/USB/`scp`). Make sure the three files from the
   table in section 1 are the new versions on the machine you use.
4. **Set up the serial console now** (see Part G, step G1). If the board crashes again you want the
   last messages on your PC, not just a frozen VNC window.
5. Disk space: ~60 GB free on the Vivado box, ~25 GB on the kernel box.

---------------------------------------------------------------------------------------------

## Part A. Build the hardware (Ubuntu 24.04 with Vivado)

```bash
cd ~/ADI_HDL/projects/ad9083_evb/zcu102          # adjust to where you copied the repo
source /tools/Xilinx/Vivado/2022.2/settings64.sh   # adjust to your Vivado install
export ADI_MAX_OOC_JOBS=1                          # as you did before (low memory use)

make clean                                         # throw away the old project
make 2>&1 | tee ~/hdl_build_$(date +%Y%m%d_%H%M).log
```

Expected: 1-3 hours. `make` prints only ONE line when it finishes, either
`Building ad9083_evb_zcu102 project [...] ... OK` or `... FAILED`. `OK` only means "Vivado exited
without an error code"; it is not proof that everything is right, so do A1-A3 below.
`make clean` deletes the old build of this project only (the IP libraries stay built).

**All the real output goes to a different file**, not to the `tee` file:
`~/ADI_HDL/projects/ad9083_evb/zcu102/ad9083_evb_zcu102_vivado.log`. (The `~/hdl_build_*.log` file made by
`tee` contains just that one summary line, so grepping it finds nothing.) Use that long log for all
checks and send *it* to me when something fails.

### A1. Did the new settings get applied? (30 seconds)

```bash
cd ~/ADI_HDL/projects/ad9083_evb/zcu102
grep -n "SFP-PTP" ad9083_evb_zcu102_vivado.log
grep -nE "^(ERROR|CRITICAL WARNING)" ad9083_evb_zcu102_vivado.log | head -40
```

You must see, among others:

```
SFP-PTP: ptp_1588_timer_syncer_0 CONFIG.CORE_CONFIGURATION = 1
SFP-PTP: ptp_1588_timer_syncer_0 CONFIG.RESYNC_CLK_PERIOD = 6400
```

If instead you see `WARNING: SFP-PTP: ... has no CONFIG.RESYNC_CLK_PERIOD` then Vivado 2022.2's
hidden IP uses a different name: stop and send me that log together with the list printed on the
`SFP-PTP:` lines. (I can then adapt the name; the rest of the build is still valid.)

### A2. Did it meet timing? (this matters for stability)

```bash
cd ~/ADI_HDL/projects/ad9083_evb/zcu102
find . -name "*timing_summary*.rpt" | head
# then, for the routed one:
grep -A12 "Design Timing Summary" $(find . -name "*timing_summary_routed.rpt" | head -1)
```

You want **WNS >= 0, TNS = 0, WHS >= 0, THS = 0**. Negative numbers mean the design may
misbehave randomly (a classic cause of "works for hours, then dies"). If any is negative, stop
and send me the report; do not use that bitstream.

### A3. Find your two output files

```bash
cd ~/ADI_HDL/projects/ad9083_evb/zcu102
ls -l ad9083_evb_zcu102.sdk/system_top.xsa ad9083_evb_zcu102.runs/impl_1/system_top.bit
# if either is missing, search for them:
find . -name system_top.bit -o -name system_top.xsa | xargs ls -l
```
(The Makefile's target is `ad9083_evb_zcu102.sdk/system_top.xsa`, so the `.xsa` is in the `.sdk` folder.)

Note both paths (they are used in Part B). They must be from this build (check the timestamps).

### A4. Optional but recommended: look at the result in Vivado

```bash
cd ~/ADI_HDL/projects/ad9083_evb/zcu102
vivado ad9083_evb_zcu102.xpr &
```
Open Block Design, click `sfp_ptp_rx_glue` and check that pin `rx_clk` is on the same net as
`xxv_ethernet_0/tx_clk_out_0` (not `rx_clk_out_0`). Close without saving.

### A5. If something goes wrong in Part A

| Symptom | What to do |
|---------|-----------|
| `ERROR ... sfp_rx_resetn` or `sfp_rx_rstgen` not found | The file `sfp_10g_ptp_bd.tcl` on that machine is not the new one. Re-copy it |
| Out-of-memory / killed | `export ADI_MAX_OOC_JOBS=1` (already set), close other programs, add swap |
| Build stops with a `[BD ...]` error | Send me the first ERROR block from the log (search `grep -n "ERROR" log`) |
| License error | Use the same license setup as your earlier successful build (the 10G/25G Ethernet subsystem needs its license); Vivado License Manager shows what is installed |

---------------------------------------------------------------------------------------------

## Part B. Build BOOT.BIN (Ubuntu 18.04 with Vitis)

Copy `system_top.bit` and `system_top.xsa` (from A3) to the Vitis box, then:

```bash
source /opt/Xilinx/Vitis/2022.2/settings64.sh      # adjust path
mkdir -p ~/bootgen_v2 && cd ~/bootgen_v2

cp <path>/system_top.bit  .
cp <path>/system_top.xsa  .
# stock files from last time (unchanged):
cp ~/bootgen_new/bl31.elf ~/bootgen_new/u-boot_xilinx_zynqmp_zcu102_revA.elf \
   ~/bootgen_new/regs.init ~/bootgen_new/zynqmp.bif .

cat > gen_boot_elfs.tcl <<'EOF'
setws ./ws
app create -name fsbl  -hw ./system_top.xsa -proc psu_cortexa53_0 -os standalone -template {Zynq MP FSBL}
app create -name pmufw -hw ./system_top.xsa -proc psu_pmu_0       -os standalone -template {ZynqMP PMU Firmware}
app build -name fsbl
app build -name pmufw
EOF

xsct gen_boot_elfs.tcl 2>&1 | tee xsct.log
find ws -name fsbl.elf -o -name pmufw.elf | xargs ls -l
```

The message `MCDMA ... not connected properly to the XXV Ethernet core` is harmless. Copy the two
`.elf` files to the current folder (use the paths `find` printed; normally `Debug`):

```bash
cp ws/fsbl/Debug/fsbl.elf   fsbl.elf
cp ws/pmufw/Debug/pmufw.elf pmufw.elf
cat zynqmp.bif                      # sanity check: names listed here must exist in this folder
bootgen -arch zynqmp -image zynqmp.bif -w on -o BOOT.BIN
ls -l BOOT.BIN                      # a few MB, timestamp = now
```

(The processing-system settings did not change in this rebuild, so your old `fsbl.elf`/`pmufw.elf` would
also work, but regenerating costs 15 minutes and removes any doubt.)

Copy `BOOT.BIN` back to your PC.

---------------------------------------------------------------------------------------------

## Part C. Build the device tree

On any Ubuntu box (needs `device-tree-compiler`: `sudo apt install device-tree-compiler`):

```bash
cd ~/ADI_HDL/DeviceTreeBoot
cp <your backup>/system.dtb.orig  stock_system.dtb      # the STOCK dtb, see Part 0 step 2

rm -f sfp10g.dtbo sfp10g_ptp.dtbo system_B.dtb          # NEVER reuse an old build product

dtc -@ -I dts -O dtb -o sfp10g.dtbo     sfp10g.dtso     || echo "!!! dtc FAILED for sfp10g.dtso"
dtc -@ -I dts -O dtb -o sfp10g_ptp.dtbo sfp10g_ptp.dtso || echo "!!! dtc FAILED for sfp10g_ptp.dtso"
ls -l --time-style=full-iso sfp10g.dtbo sfp10g_ptp.dtbo   # BOTH must exist and have a timestamp of "now"

fdtoverlay -i stock_system.dtb -o system_B.dtb sfp10g.dtbo sfp10g_ptp.dtbo

# --- mandatory checks: do not copy system_B.dtb to the SD card unless all five pass ---
# (2>/dev/null only hides fdtdump's own "not meant for general use" banner)
fdtdump system_B.dtb 2>/dev/null | grep    "timer-syncer-1588-3.0" # MUST print a line (NOT ...-2.0: ptp4l cannot steer the clock then)
fdtdump system_B.dtb 2>/dev/null | grep -c "xlnx,include-dre"    # MUST print 0
fdtdump system_B.dtb 2>/dev/null | grep    "port-period-ps"      # MUST print a line with 00 00 19 00 (= 6400)
fdtdump system_B.dtb 2>/dev/null | grep -c "xlnx,eth-hasptp"     # MUST print 1
ls -l --time-style=full-iso system_B.dtb             # timestamp = now
```

Warnings about `reg`/`address-cells` are normal. **Errors are not** — the old version of this guide hid
all `dtc` output with `2>/dev/null`; if the compile of `sfp10g.dtso` failed, the old `sfp10g.dtbo` was
silently reused (including the old `xlnx,include-dre`, which makes TCP data transfers fail). That is why
the `rm -f` and the checks above are there.

`system_B.dtb` is the file that replaces `system.dtb` on the card.

---------------------------------------------------------------------------------------------

## Part D. Patch and build the kernel (Ubuntu 24.04)

### D1. One-time tool install

```bash
sudo apt update
sudo apt install -y build-essential git bc bison flex libssl-dev libelf-dev \
                    gcc-aarch64-linux-gnu device-tree-compiler
```

### D2. Get the exact kernel source the card runs

If you still have the earlier tree, `cd ~/linux`, otherwise:

```bash
git clone https://github.com/analogdevicesinc/linux.git ~/linux
cd ~/linux
```

Then (in both cases):

```bash
git status --short            # only untracked files (like .config) are fine
# if it lists modified tracked files from an older attempt, discard them:  git checkout -- .
git fetch origin 4b2e305bc4964aedcb2fc9f4eadf2fe4046f3b82
git checkout 4b2e305bc4964aedcb2fc9f4eadf2fe4046f3b82
```

### D3. Apply the four patches (0001, 0002, 0003, 0004)

```bash
P=~/ADI_HDL/DeviceTreeBoot/kernel_patches
git apply --check $P/0001-*.patch  &&  git apply $P/0001-*.patch
git apply --check $P/0002-*.patch  &&  git apply $P/0002-*.patch
git apply --check $P/0003-*.patch  &&  git apply $P/0003-*.patch      # RX timestamp FIFO self-healing (idle)
git apply --check $P/0004-*.patch  &&  git apply $P/0004-*.patch      # drop stale RX timestamps under load
git status --short            # should show 3 modified files: ptp_xilinx.c, ptp_xilinx.h, xilinx_axienet_main.c
```

`--check` prints nothing when the patch fits. If it complains, you are not on commit `4b2e305bc496`: redo D2.

### D4. Keep the kernel version string identical to the card's

The card's modules live in `/lib/modules/<uname -r>/`. The new kernel must report the *same*
version string, otherwise those modules refuse to load. A patched tree normally shows `-dirty`, so
pin the string:

```bash
echo "-g4b2e305bc496" > .scmversion
```

### D5. Configure and build

```bash
export ARCH=arm64
export CROSS_COMPILE=aarch64-linux-gnu-

cp ~/linux_config.running .config        # the .config of your last good build
# If you no longer have that file: on the board run   zcat /proc/config.gz > config.running
# copy config.running to this machine (scp) and use it instead.

scripts/config --enable XILINX_DMA --enable XILINX_AXI_EMAC \
               --enable XILINX_AXI_EMAC_HWTSTAMP --enable PTP_1588_CLOCK_XILINX \
               --disable GCC_PLUGINS
make olddefconfig
grep -E "XILINX_DMA=|XILINX_AXI_EMAC=|XILINX_AXI_EMAC_HWTSTAMP=|PTP_1588_CLOCK_XILINX=" .config   # all =y

make kernelrelease            # MUST print exactly what `uname -r` prints on the board (6.12.77-g4b2e305bc496)
make -j$(nproc) Image 2>&1 | tee ~/kernel_build.log
```

* If `kernelrelease` has `-dirty` or a different hash, fix `.scmversion` until it matches the board.
* If the build stops with a C error in `ptp_xilinx.c` or `xilinx_axienet_main.c`, send me the ~20
  lines around the first `error:` (I could not compile the patches here).
* Check that the new code is really inside the image:

```bash
grep -c "port timer period" arch/arm64/boot/Image      # must be 1 or more
ls -l arch/arm64/boot/Image
```

Copy `arch/arm64/boot/Image` to your PC.

---------------------------------------------------------------------------------------------

## Part E. Put it on the SD card

On the PC, with the card in a reader (FAT boot partition):

1. Part 0 backups (`.v1`) must already exist.
2. Copy **three files** over the boot partition root:

   | From | To (name on the card) |
   |------|------------------------|
   | `BOOT.BIN` (Part B) | `BOOT.BIN` |
   | `Image` (Part D) | `Image` |
   | `system_B.dtb` (Part C) | `system.dtb` |

3. Put the same three files into the folder `zynqmp-zcu102-rev10-ad9083-fmc-ebz/` on the card too.
   Open `uEnv.txt` on the card: if it names a different `.dtb` file, use that name.
4. Eject the card properly (Windows: "Eject" / Linux: `sync` then unmount). A half-written card is a
   classic source of weird boot failures.
5. Put it in the ZCU102, boot, and log in.

---------------------------------------------------------------------------------------------

## Part F. Prove it works (on the board)

Copy the helper scripts first (from the PC): `scp -r ZCU102-PTP analog@<board-ip>:~/` and then
`cd ~/ZCU102-PTP`. Stop anything else touching the timers: `sudo pkill ptp4l; sudo pkill phc2sys`.

### F1. Right kernel, right messages

```bash
uname -r
dmesg | grep -iE "ptp|axienet|xilinx"
```
Expect `6.12.77-g4b2e305bc496` and a line like
`system timer period 0x4000000000000, port timer period 6400 ps (0x6666666666666)`
and `Xilinx PTP timer driver probed`. (The earlier "could not determine Timer IRQ" and
"Ethernet core IRQ not defined" lines are still harmless.) No `Oops`/`Call trace`.
If the "port timer period" line is missing, the old `Image` or the old DTB is still on the card.

### F2. Port timers: right speed AND no drift  (fixes problems 1 and 2)

Do **not** pass `--port-period-ns` or `--config` this time; test what the new design does by itself.

```bash
sudo python3 ptp_regs.py --n 8 --interval 10
```

| Pass | What to look at |
|------|------------------|
| Rate | `sys`, `tx`, `rx` each ran x1.0000 (+-0.00001) |
| Offset | the last line `port - system:  TX ... RX ...` is **below 1 microsecond** and, comparing samples, **does not keep growing** (earlier it grew by ~25-45 us every 5 s) |

If the rates are fine but the offset still drifts (> 1 us per minute): the syncer is not
re-synchronising. Try once: `sudo python3 ptp_regs.py --config 0x00010011 --n 1`, then
`sudo phc_ctl /dev/ptp0 set`, then repeat the 8-sample test. Report both results to me. (Reference
for me: the IP generates an example design - Vivado `Open IP Example Design` on `xxv_ethernet_0` -
that shows how AMD wires and configures this same syncer.)

### F3. RX timestamp FIFO stays empty  (fixes problem 3)

```bash
sudo python3 fifo_dump.py watch
```
Let it run **10 minutes with normal network traffic** (VNC, ping, whatever you have).
Pass: `RDFO` stays between 0 and about 9 words and **never climbs** (it used to creep up ~1 record
per 180 frames until full at 2048). Press Ctrl-C. In `dmesg`, there must be no
`bad RX timestamp record` / `incomplete RX timestamp record` lines (a few at boot is OK; a stream
of them means the PL side is still wrong - send me the first 20).

### F4. Hardware timestamps are right

```bash
sudo python3 hwts_check.py rx --port 9999
```
(and send UDP packets to port 9999 from the other machine as you did before). Pass: every line shows
a value of `hw=` that has a normal seconds.nanoseconds form and `phc-hw` is **small, positive and
steady**: a few hundred microseconds up to a few milliseconds (it includes the time the packet
waited in Linux), not 13 s and not 1.79e9. No more `hw=954361309.000000000` style values.

**Judge it after the board has been up for hours, with normal background traffic, not only right after
boot.** A freshly reset FIFO always looks perfect (`phc-hw` about 130 us); the bug that patch 0003 fixes
(stale records after lost frames) only shows up over time as `phc-hw` growing to seconds. Check the
`RDFO` value with `sudo python3 fifo_dump.py watch`: it must return to 0 when the link is quiet, and
`dmesg | grep "RX timestamp FIFO resync"` tells you how often a stale record had to be dropped (a few per
hour is fine; a steady stream means frames are being lost between the MAC and the DMA).

### F5. PTP itself

Run `ptp4l` against your master (domain 19 in this lab):

```bash
sudo pkill ptp4l; sudo pkill phc2sys
sudo ptp4l -s -m -i eth0 --domainNumber=19
```
Pass: after the first step (a large `rms` once, when the clock is stepped to the master) the `rms`
column falls to a few hundred ns within about 10 s and then stays at tens of ns; `freq` settles to a
steady value (here about -300 ppb); `delay` is steady; no `clockcheck` faults, no negative delay.
`offset` that **keeps growing about 470 ns every second** means the DT compatible is still
`...-2.0` (problem 5). Quick register check afterwards: `sudo python3 ptp_regs.py --n 1` must show
`system period (v3)` slightly different from 4.000000 ns (ptp4l moved it; e.g. 4.000002 ns for
-0.46 ppm) while the legacy `system period` (0x130) stays 0.

If you want to prove the steering on its own (no ptp4l running):
`sudo python3 ptp_regs.py --sys-ppm 100 --n 3 --interval 5` must show sys, tx and rx all running
x1.0001 (about x1.000097); then `--sys-ppm 0 --n 1` restores 4.000000 ns.

Then run `sudo python3 ptp_gpio_sync_tool.py` (default `--iface eth0 --domain 19`). Reference result
in Part J.

If F2-F4 pass but F5 does not, the cause is in the PTP configuration/peer, not the FPGA; send the
first 30 lines of the ptp4l output.

---------------------------------------------------------------------------------------------

## Part G. Crash capture and soak test (the 12-hour problem)

I cannot say what causes the crash from the data I have. This part makes the **next** crash explain
itself. Set it up **before** the long run.

### G1. Serial console log (the single most useful thing)

When Linux oopses or hangs, VNC/SSH die with it but the board's serial port keeps printing.

1. Connect the ZCU102 micro-USB port (J83, "USB UART") to a PC. It shows up as **four** serial ports;
   one of them is the PS UART (try each: you get the Linux login prompt on the right one).
2. Settings: **115200 baud, 8 data bits, no parity, 1 stop bit, no flow control**.
3. Turn on logging to a file: PuTTY -> *Session -> Logging -> "All session output"*, or on Linux
   `screen -L -Logfile ~/zcu102_serial.log /dev/ttyUSB0 115200`.
4. Leave it running during the soak test.

### G2. Make the board log to disk and reboot instead of hanging

On the board:

```bash
sudo mkdir -p /var/log/journal && sudo systemctl restart systemd-journald     # persistent kernel/system log
sudo tee /etc/sysctl.d/99-zcu102-crash.conf >/dev/null <<'EOF'
kernel.panic = 10          # reboot 10 s after a panic instead of freezing
kernel.panic_on_oops = 1   # an oops becomes a panic (trace is printed, then reboot)
kernel.softlockup_panic = 1
EOF
sudo sysctl --system
```
After a crash and automatic reboot: `journalctl -k -b -1 | tail -100` shows the previous boot's last
kernel messages (if the journal is persistent) - save that output.

### G3. Health logger that survives the crash

```bash
cd ~/ZCU102-PTP
sudo python3 soak_logger.py --log /var/log/soak.log --interval 30
```
Better, as a service that starts at every boot:

```bash
sudo tee /etc/systemd/system/zcu102-soak.service >/dev/null <<'EOF'
[Unit]
Description=ZCU102 soak logger
[Service]
ExecStart=/usr/bin/python3 /home/analog/ZCU102-PTP/soak_logger.py --log /var/log/soak.log --interval 30
Restart=always
[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload && sudo systemctl enable --now zcu102-soak
tail -3 /var/log/soak.log
```
Each line shows: link state and **carrier_changes** (cable/SFP glitches), RX/TX counters and
errors, both timestamp-FIFO levels, port-timer offsets against the system timer, free memory, load,
board temperature and a count of kernel problem messages (`Oops`, `soft lockup`, `external abort`,
`bad RX timestamp` ...). One line per 30 s is a small, harmless write load.

### G4. The long run and how to read the result

1. Start G1 + G3, run `ptp4l` and some traffic normally, and leave it for 24 h.
2. If it does **not** crash: compare the first and last lines of `/var/log/soak.log`.
   Healthy = `carrier_changes` flat, FIFO levels near 0, offsets small and flat, `mem=` not
   steadily falling, `dmesg_bad=0`.
3. If it **crashes**, collect: the serial log (G1), `journalctl -k -b -1`, and the last 30 lines of
   `/var/log/soak.log`, and send them to me. How to read them yourself:

| Last lines show | Most likely cause |
|-----------------|-------------------|
| `carrier_changes` just rose, then `external abort` / `axienet_pcs_get_state` | **Link lost** (cable, SFP, partner rebooted). The old oops at XXV register 0x40C is the same path. Fix is in the driver/hardware around link-down handling; send me the trace |
| `soft lockup` / `rcu stall` with `axienet_rx_hwtstamp` or `axienet_tx_hwtstamp` | The timestamp FIFO handling (should now be bounded; tell me if it still shows up) |
| `mem=` shrinking steadily for hours | A memory leak (driver, `ptp4l` tools, VNC); look at `ps aux --sort=-rss` |
| temperature climbing to > 90 C | Cooling: SFP or board fan, enclosure |
| log just stops with nothing above | Power glitch / hang with no message. Make sure the serial log was running; check PSU and the SD card (`dmesg` I/O errors) |

Until you know the cause, **do not leave the cable unplugged with `eth0` up** (your earlier
oops happened with the SFP having no signal): `sudo ip link set eth0 down` when there is no cable.

---------------------------------------------------------------------------------------------

## Part H. Troubleshooting quick table

| Symptom | Probable cause | Action |
|---------|----------------|--------|
| Board does not boot at all after Part E | Bad `BOOT.BIN` or card write | Put back the `.v1` files, re-copy, eject cleanly |
| Boots, but no `eth0` for the 10G port | DTB not applied or built from the wrong base | Check `fdtdump` (Part C); verify you used the **stock** `system.dtb.orig` as the base |
| "port timer period" line missing | Old kernel or DTB on the card (or `uEnv.txt` points at another file) | Part E steps 3-4 |
| `ptp_regs.py` still shows x0.625 | Kernel patch 0001 not in the running kernel, or DTB without `xlnx,port-period-ps` | F1 |
| Port-timer drift remains | Syncer property not applied (A1) or needs the config experiment (F2) | Send A1 log lines + F2 output |
| FIFO `RDFO` still creeps up | RX glue still wrong or frames lost between MAC and DMA | Send 5 min of `fifo_dump.py watch` |
| `bad RX timestamp record` in dmesg | PL glue still emits odd words | Send first 20 lines + `fifo_dump.py dump` (with `eth0` down) |
| `ptp4l` offset grows ~470 ns/s, never locks | PTP timer compatible is `...-2.0`, adjfine writes to dead registers 0x130/0x134 | Rebuild DTB with `-3.0` (Part C), check with `ptp_regs.py --n 1` that `system period (v3)` moves |
| `phc-hw`/`sw-hw` grows to seconds, `RDFO` stays above 0 | Patch 0003 not in the running kernel (stale RX records) | Part D3 (all four patches), `dmesg` must show "RX timestamp FIFO resync" lines from time to time |
| Few `RX timestamp FIFO resync: dropped 3 stale word(s)` per minute | One lost frame between MAC and DMA per event (`mac_stats.py`: `rx_bad_code`/`rx_framing_err` tell if the link is marginal). Harmless only while the link goes idle between frames; under steady traffic the next frame inherits the stale timestamp (Part J2) | Reseat/swap SFP module and cable; test another switch port. Patch 0004 drops the extra record at pop time |
| ptp4l offset spikes by milliseconds for one sample, then the clock takes ~10 s to settle | A Sync popped a stale RX timestamp while traffic was flowing (patch 0003's idle reset never ran) | Rebuild the kernel with patch 0004. After it is in, `dmesg` shows "dropped N stale record(s) under load" instead of the spike |
| `kernelrelease` does not match `uname -r` | `.scmversion` wrong | D4 |
| 10G link down, `ethtool eth0` says no link | SFP/cable/partner; note the old no-signal oops | Check module in SFP**0**, cable, partner port; keep `eth0` down while unplugged |

---------------------------------------------------------------------------------------------

## Part I. Going back

* Copy the `.v1` files back over `BOOT.BIN`, `Image`, `system.dtb` on the card (both locations).
* Git: `git -C ~/ADI_HDL status` shows the changed files. Nothing here deletes your old work; the
  previous behaviour is also recoverable from the transcript referenced in `HANDOFF_PTP.md`.

---------------------------------------------------------------------------------------------

## Part J. Results (2026-12-17) and the optical vs copper comparison

### J1. Reference result: 10G optical SFP0 (`eth0`, PHC `/dev/ptp0`)

Setup: MasterClock GMR1000 grandmaster (domain 19, clockIdentity `002132.fffe.021eb7`) on the same
switch as the SFP cable; board runs `ptp_gpio_sync_tool.py`, about 18 minutes of ptp4l after lock.

| Quantity | Result |
|----------|--------|
| ptp4l offset (PHC vs GM) | mean -0.04 ns, robust sigma 45.96 ns, 3-sigma 142.7 ns, P1-P99 = -122 ... +103 ns |
| Frequency adjustment | mean -346.7 ppb, robust sigma 54.9 ppb |
| Path delay | 7891 ns, robust sigma 8.9 ns (a store-and-forward switch is in the path) |
| phc2sys offset (system clock vs PHC) | robust sigma 26.7 ns |
| GPIO edge error (scheduled -> write done) | 0.62 us (software latency of `ptp_pulse`, **not** PTP accuracy) |
| Worst `rms` in 18 min (after lock) | 106 ns, worst single `max` 192 ns |

Real alignment to the grandmaster needs a scope: `emio0` pulse versus the GMR1000 1PPS output.

### J1b. Same port on the new SFP switch (2026-12-18)

The GMR1000 moved to the 1G copper port of a new SFP switch; the board stayed on 10G SFP (`eth0`).
Short run: offset robust sigma 17.8 ns (3-sigma 53, P1-P99 -40 ... +39), path delay 7281 ns
(was 7891), frequency -572 ppb with the same ~52 ppb spread. An 8.5 h run, ignoring the 8 stale-timestamp
hits in J2, sits on the same floor (median 0, robust sigma 19.3 ns, P1-P99 -42 ... +39). The switch
was the jitter limit. The frequency spread did not change.

### J2. About the "RX timestamp FIFO resync" messages

* About one every 40-100 s (19 between uptime 1595 s and 3088 s). Each drops exactly 3 words = one
  stale record = one frame the MAC timestamped but did not deliver.
* On a quiet link they are mostly harmless: none of the 9 resyncs inside the 18 minute ptp4l run on
  the old switch produced an offset above 140 ns. The idle timer only helps when RX actually goes
  idle. With steady traffic the stale record is popped by the next frame instead, and if that frame
  is a Sync, ptp4l slews the clock.
* **Long run, new switch, 2026-12-18 (8.5 h, Sync every 0.25 s):** 8 such hits. Each was a single
  negative sample (0.6 to 14.8 ms early), the path delay did not move, and the servo then pulled the
  real clock off by 0.2 to 4.5 ms for 7-12 s. Patch 0004 drops the older record before it is used.
  It is written and applies on top of 0003; it is not in the running kernel yet.
* Several come in pairs exactly 1.000 s apart (410.77/411.77, 1903.01/1904.01, 2528.63/2529.63).
  Worth checking which 1 Hz frame this is (`tcpdump -i eth0 -e -n` around such a time).
* To look for the cause: `sudo python3 mac_stats.py --interval 60 --n 30` and compare the sum of
  `mac-drv` with the resync count; then reseat/swap the SFP module and cable, or use another switch port.

### J3. Comparing optical with copper on this board

The board has a second port: `eth1` = PS gigabit Ethernet (GEM3, `ff0e0000.ethernet`, RJ45,
RGMII + DP83867 PHY, 10/100/1000). It has its **own** hardware clock (`/dev/ptp1`, "gem-ptp-timer"),
hardware TX/RX timestamping, and no changes to the FPGA, kernel or DTB are needed. The tool finds
the PHC from the interface name via `ethtool -T`, so:

```bash
sudo pkill ptp4l; sudo pkill phc2sys
# keep eth0 up and untouched for ssh/VNC; give eth1 an address (NetworkManager does DHCP)
ip -br addr show eth1                       # must be UP with an address, "ethtool eth1 | grep Speed" = 1000Mb/s
ethtool -T eth1 | grep "PTP Hardware Clock"   # -> 1
sudo python3 ptp_gpio_sync_tool.py --iface eth1 --domain 19 --prefix ptp_gpio_sync_copper
```

Plug the RJ45 into the **same switch** as the GMR1000. Compare with J1: offset robust sigma,
frequency spread, path delay.

What the comparison does and does not tell you: eth1 differs from eth0 in more than the medium. It
is a different MAC and timestamp unit (GEM TSU versus the XXV core + timer syncer in the PL), a
different PHC, and 1 Gb/s versus 10 Gb/s (switch store-and-forward delay and PHY latency change).
It compares "this port versus that port", not copper versus fibre. For a pure media comparison with
the **same** MAC/timestamp path you would need a copper SFP+ module in SFP0 that runs at 10 Gb/s
(10GBASE-T SFP+; many hosts and cages do not support these reliably, and the XXV core here is a
fixed 10G core so a 1000BASE-T SFP will not link).

**Result (2026-12-17, GMR1000 on the same switch):** offset robust sigma 44.48 ns (3-sigma 137.1,
P1-P99 -121 ... +94), frequency -409 ppb (sigma 52), path delay 8799 ns (sigma 10), phc2sys sigma 28 ns.
Optical gave 45.96 ns, so the two ports are the same within the noise; path delay is 0.9 us longer
on copper (1 Gb/s serialisation). Both hit the same ~45 ns floor, which points upstream of the
board (switch, GM, servo). See `PTP_STATUS_20261217.md`.

If ptp4l on `eth1` shows large offsets or `clockcheck` errors, the cause is the GEM driver/clock
(not the FPGA); send the first 30 lines of the output and `dmesg | grep -iE "macb|gem|ptp"`.

---------------------------------------------------------------------------------------------

## Appendix. What I am sure of and what I am not

**Measured / documented (high confidence)**
* The port timers ran x0.625 = 4 ns / 6.4 ns, and x1.0 with 6.4 ns (your two `ptp_regs.py` runs).
* With a correct period the port timers still drift against the system timer (your runs).
* PG210 (AMD 10G/25G Ethernet Subsystem): RX timestamp valid on the SOP cycle, in the `rx_core_clk`
  domain; with the user FIFO, `rx_core_clk` may be driven by `tx_clk_out` (that is what the BD does).
  The port-timer chapter says the Timer Syncer can keep port timers *continuously* in sync, and
  its software-driver chapter configures the soft XXV core with `CORE_CONFIGURATION 1` and
  `RESYNC_CLK_PERIOD 6400` for a 10G 64-bit core.
* The driver really does busy-wait up to 1 s in a softirq if a partial record sits in the FIFO.

* (Added 2026-12-17, measured on the board) `CORE_CONFIGURATION 1` fixed the port-timer drift
  (TX/RX follow the system timer within a few ns). The RX glue clock-domain fix removed the corrupt
  records. Writing 0x034/0x038 steers the whole timer chain (x1.000097 for +100 ppm). TX timestamps
  are correct. 42.8 h of uptime without a crash.

**Still open / not proven**
* **Source of the leaked RX records** (about 1 per 70-100 s; patch 0003 cleans them up only when RX
  goes idle, patch 0004 when a frame completes with extra records queued). Suspected:
  line-coding errors on the 10G link (`rx_bad_code` 20-98/min, sporadic `rx_framing_err`), i.e. SFP
  module, cable or partner port. Not yet isolated; resyncs often come in pairs exactly 1.000 s apart
  (see Part J), which hints at a 1 Hz periodic frame.
* **The original "crash after about 12 h"**: never reproduced since the fixes; the cause is not
  identified. Part G stays in place.
* Link-loss oops in `axienet_pcs_get_state` (XXV 0x40C) with no SFP signal; AD9528 SPI probe error -5.
