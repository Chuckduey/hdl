# ZCU102 + AD9083 EVB + SFP0 10GbE / IEEE 1588 PTP: rebuild guide

Written 2026-12-10 for someone who has not built a Vivado release or a Linux kernel before.
Follow the parts in order. Every command can be copied as-is; text in `<angle brackets>` is
something you replace with your own value.

> **Status of this guide.** The root causes below are backed by measurements you took on the
> board and by AMD's product guides (PG210). The *fixes* are written but **not yet built or
> tested** (this PC has no Vivado, no Linux toolchain and no board). Part F tells you exactly how
> to prove each fix worked, and Part I tells you how to go back.

---------------------------------------------------------------------------------------------

## 0. The short version

### What was wrong (3 separate problems, all found from your data)

| # | Problem | Evidence | Fix | Needs |
|---|---------|----------|-----|-------|
| 1 | **Port timers ran at x0.625** (the driver told them their clock was 4 ns, but the MAC clock is 6.4 ns) | `ptp_regs.py`: TX/RX ran x0.6250; after writing 6.4 ns they ran x1.0000 | Kernel patch 0001 + `xlnx,port-period-ps = <6400>` in the device tree | kernel + DTB |
| 2 | **Port timers drift against the system timer** (4.6 ppm TX, 8.5 ppm RX, never re-synchronised) | `ptp_regs.py` after the period fix: offset kept growing, e.g. -23 us, -47 us, -70 us every 5 s | The timer-syncer IP was built with `CORE_CONFIGURATION 0` (port timers free-run). AMD's reference uses `1` + `RESYNC_CLK_PERIOD 6400` | **new bitstream** |
| 3 | **RX timestamp records were corrupted / out of step** (FIFO slowly filled up with stale records, words shifted) | RX-ts FIFO grew ~0.5 % of frames and ended up full (2048 words = 13 s of lag) | My RX glue ran on `rx_clk_out`, but PG210 says `rx_ptp_tstamp_*` belong to the `rx_core_clk` domain (= `tx_clk_out` in this design). Sampling a strobe in the wrong, asynchronous clock domain loses/duplicates it | **new bitstream** (+ kernel patch 0002 as a safety net) |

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
| `DeviceTreeBoot/sfp10g.dtso` | Adds `xlnx,port-period-ps = <6400>;` to the PTP timer node |
| `DeviceTreeBoot/kernel_patches/0001-...patch` | `ptp_xilinx.c`: port timers get their own period (from the new DT property) instead of the 4 ns of the 250 MHz timer clock |
| `DeviceTreeBoot/kernel_patches/0003-...patch` | `xilinx_axienet_main.c/.h`: self-healing RX timestamp FIFO. A frame the MAC timestamps but never delivers leaves one stale record behind, and every later frame then gets an older frame's timestamp (measured: 170 stale records = 3-5 s error, growing for hours). After 5 ms of RX idle the FIFO is reset, so any stale record is dropped |
| `DeviceTreeBoot/kernel_patches/0002-...patch` | `xilinx_axienet_main.c`: bounded (100 us) polling instead of up to 1 s; exactly one 12-byte record per frame; a record is validated (pad word 0, ns < 1e9) and the FIFO is re-synchronised instead of delivering a wrong timestamp; rate-limited error messages |
| `ZCU102-PTP/ptp_regs.py`, `fifo_dump.py` | Register reads now use real 32-bit accesses (the old 4-byte slice read twice on aarch64 and *popped two FIFO words per read*) |
| `ZCU102-PTP/soak_logger.py` | New. One-line-per-30-s health log that survives a crash |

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

# --- mandatory checks: do not copy system_B.dtb to the SD card unless all four pass ---
# (2>/dev/null only hides fdtdump's own "not meant for general use" banner)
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

### D3. Apply the two patches

```bash
P=~/ADI_HDL/DeviceTreeBoot/kernel_patches
git apply --check $P/0001-*.patch  &&  git apply $P/0001-*.patch
git apply --check $P/0002-*.patch  &&  git apply $P/0002-*.patch
git apply --check $P/0003-*.patch  &&  git apply $P/0003-*.patch      # RX timestamp FIFO self-healing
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

Run `ptp4l` the way you normally do (for example `sudo ptp4l -i eth0 -m -2 -H`) against your master.
Pass: `master offset` values settle to a small number (hundreds of ns to a few us, depending on the
partner), the servo reaches `s2` (locked), and there are **no** `clockcheck` faults and no negative
`path delay`. Then run your `ptp_gpio_sync_tool.py`.

If F2-F4 pass but F5 does not, the cause is in the PTP configuration/peer, not the FPGA; send me the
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
| `kernelrelease` does not match `uname -r` | `.scmversion` wrong | D4 |
| 10G link down, `ethtool eth0` says no link | SFP/cable/partner; note the old no-signal oops | Check module in SFP**0**, cable, partner port; keep `eth0` down while unplugged |

---------------------------------------------------------------------------------------------

## Part I. Going back

* Copy the `.v1` files back over `BOOT.BIN`, `Image`, `system.dtb` on the card (both locations).
* Git: `git -C ~/ADI_HDL status` shows the changed files. Nothing here deletes your old work; the
  previous behaviour is also recoverable from the transcript referenced in `HANDOFF_PTP.md`.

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

**Educated inferences (to be proven by Part F)**
* That the clock-domain mistake in the RX glue explains the corrupted/surplus RX records. It fits
  the symptoms, but I could not simulate it. F3 is the test.
* That `CORE_CONFIGURATION 1` cures the port-timer drift. It is AMD's own recommended setting, but
  the Vivado 2022.2 property names of this hidden IP are unverified (that is why A1 exists).
* That the 12 h crash is related. It might be (long busy-waits, a full FIFO) or it might be the
  link-loss register abort; Part G tells us.

**Not done**
* Nothing was compiled or simulated in this session. The kernel patches apply cleanly to the files
  of the commit your card runs (checked with `git apply --check` on copies), but have not been built.
* TX timestamps were not separately measured yet (they use the same port timers, so they should be
  fixed together with the RX ones; ptp4l in F5 exercises both).
