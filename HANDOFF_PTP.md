# HANDOFF: ZCU102 + AD9083 EVB, 10G SFP0 + IEEE 1588 PTP (paste/open this in the new chat)

Workspace: `C:\fpga_work\ADI_HDL` (ADI HDL, Vivado 2022.2, project `projects/ad9083_evb/zcu102`)
Prior full transcript (search, don't read linearly):
`C:\Users\charduey\.cursor\projects\c-fpga-work-ADI-HDL\agent-transcripts\13282a1c-3506-45f3-b6cf-ac6c906a5645\13282a1c-3506-45f3-b6cf-ac6c906a5645.jsonl`

## UPDATE 2026-12-10 (read this first; supersedes the "OPEN PROBLEM" analysis below)
Root causes found from board measurements + AMD PG210; fixes written, NOT yet built/tested.
Full step-by-step build/test procedure: `REBUILD_GUIDE_PTP.md` (repo root).
1. Port timers ran x0.625: driver programmed 4 ns, MAC clock is 6.4 ns -> kernel patch
   `DeviceTreeBoot/kernel_patches/0001-*` + `xlnx,port-period-ps = <6400>` in `sfp10g.dtso`.
2. Port timers drift vs system timer (4.6/8.5 ppm): syncer built with `CORE_CONFIGURATION 0`; AMD reference uses
   `1` + `RESYNC_CLK_PERIOD 6400` -> changed in `sfp_10g_ptp_bd.tcl` (needs new bitstream; verify with build log `SFP-PTP:` lines).
3. RX ts records corrupt/surplus: RX glue was clocked from `rx_clk_out`; PG210 puts `rx_ptp_tstamp_*` in the
   `rx_core_clk` (= `sfp_core_clk`) domain -> glue + CDC moved to `sfp_core_clk` in `sfp_10g_ptp_bd.tcl`.
4. Driver hardening `0002-*`: 1 s atomic busy-waits in RX/TX timestamp paths -> 100 us, record validation/resync.
   (Possible contributor to the ~12 h crash; unproven. `ZCU102-PTP/soak_logger.py` + guide Part G capture the next crash.)
5. `ZCU102-PTP/ptp_regs.py` / `fifo_dump.py`: never read FIFO registers via `mmap[o:o+4]` (aarch64 memcpy does 2 loads and
   pops 2 FIFO words); use `memoryview(...).cast("I")`. All earlier `fifo_dump.py dump` output was therefore bogus.
Still open: link-loss oops in `axienet_pcs_get_state` (XXV 0x40C), AD9528 SPI -5, delete `C:\fpga_work\tmp_k` (with approval).

## Goal
Working 10Gb SFP+ link (SFP0) with IEEE 1588 PTP hardware timestamping on ADI Kuiper Linux (ZCU102), so that
`ptp4l` locks and the PTP GPIO sync tool (`ZCU102-PTP\ptp_gpio_sync_tool.py`, ported from a Raspberry Pi version) works.
Builds happen on Ubuntu boxes (18.04 w/ Vitis, 24.04 w/ Vivado); the user moves the repo between them and brings back results.

## Status
DONE / WORKING:
- Scripted BD, glue RTL, XDC, system_top changes; clean build; BOOT.BIN, DT overlays, rebuilt kernel (6.12.77, ADI linux commit 4b2e305bc496).
- 10G link up (10Gbps/Full), ping/TCP/SSH work (needed `xlnx,include-dre` REMOVED from the DMA node).
- `/dev/ptp0` = PL timer (`ethtool -T eth0` -> PHC index 0). PHC verified good: correct rate, `phc_ctl set` works.
- PTP tool PHC lookup fixed (uses `ethtool -T`).
- Boot messages "could not determine Timer IRQ" and "Ethernet core IRQ not defined" are BENIGN (tod_intr / MAC IRQ intentionally not wired; driver polls).

OPEN PROBLEM: **hardware RX (and presumably TX) timestamps are wrong**, so ptp4l shows huge offsets, negative delay, clockcheck faults.
`ZCU102-PTP\hwts_check.py rx --port 9999` on the board gave e.g. `hw=1.796920119` s (= 1,796,920,119 ns, i.e. looks like Unix SECONDS in the ns word),
vs PHC `1796920247.0`; hw advances ~0.7x real time (8,4,3,2,2 counts for 10.96,4.17,5.35,3.12,2.79 s) and lags PHC by ~128 s.

Hypotheses:
 (a) MAC 80-bit timestamp/TOD field layout differs from what the BD concat + glue assume (I assumed `{sec[47:0], ns[31:0]}` going into `ctl_tx/rx_systemtimerin`, word0=ts[31:0]=ns, word1=ts[63:32]=sec).
 (b) The syncer PORT timers (TX/RX) run slow / are offset (e.g. driver `ptp_xilinx.c` writes `4<<48` into port period regs 0x208/0x20C and 0x228/0x22C at probe; syncer is configured TS_CLK_PERIOD 4.000 with a 250 MHz ts clock, and the `core_tx0/rx0_period` inputs come from xxv `tx/rx_period_ns_0`, 156.25 MHz core = 6.4 ns).
Neither is confirmed. Do NOT rebuild hardware until the register data below says which.

## IMMEDIATE NEXT STEP (user will paste results)
On the board (stop ptp4l/phc2sys first):
```
sudo pkill ptp4l; sudo pkill phc2sys
sudo python3 ptp_regs.py --n 3 --interval 5
```
Script: `C:\fpga_work\ADI_HDL\ZCU102-PTP\ptp_regs.py` (mmaps /dev/mem at 0x84B10000; writes 1 to snapshot reg 0x004; reads
SYS 0x100/0x104/0x108, TX port 0x214/0x218/0x21C, RX port 0x234/0x238/0x23C; periods 0x130/0x134, 0x208/0x20C, 0x228/0x22C; config 0x000;
prints each timer's rate vs CLOCK_MONOTONIC and port-minus-system offset). If `/dev/mem` is refused, use `devmem` equivalents.

Interpretation:
- Port timers slow (rate ~0.625/0.72) and/or offset ~128 s from SYS -> PL port timers wrong. Fix options: patch `ptp_xilinx.c` (don't write 4 ns to port period regs / write the correct period for the 156.25 MHz MAC clock, i.e. 6.4 ns Q16.48), or fix period pins / TS_CLK_PERIOD / RESYNC settings in BD. Rebuild kernel (24.04 box) and/or hardware.
- Port timers match SYS (rate 1.0, offset ~0) -> the MAC output format/glue word order is wrong. Swap TOD concat order in BD (`sfp_tx_tod_concat` / `sfp_rx_tod_concat`) and/or glue word packing (e.g. layout `{ns[79:48], sec[47:0]}`), rebuild hardware. Remember MAC port widths: `tx/rx_ptp_tstamp_out_0[79:0]`, `ctl_tx/rx_systemtimerin_0[79:0]`, syncer `tx/rx_tod_sec_0[47:0]`, `tx/rx_tod_ns_0[31:0]`, `core_tx0/rx0_period_0[63:0]` (all confirmed from generated stubs).

## Key files (all under `C:\fpga_work\ADI_HDL`)
Hardware (project `projects\ad9083_evb\zcu102\`):
- `sfp_10g_ptp_bd.tcl` - my BD script (xxv_ethernet_0, ptp_1588_timer_syncer_0, TOD concats, DMA, FIFOs, interrupts ps-14/ps-15 -> SPI 110/111)
- `sfp10g_ptp_rx_glue.v` - RX timestamp FIFO packing (word0=ptp_tsdat[31:0], word1=[63:32], word2=0)
- `sfp10g_ptp_tx_glue.v` - TX control-word pop at SOP, TX timestamp 3-beat packing (ts_w0=[31:0], ts_w1=[63:32], ts_w2={tag,16'h0})
- `system_bd.tcl`, `Makefile`, `system_top.v`, `system_constr.xdc`
- Generated stubs (port widths): `ad9083_evb_zcu102.gen\sources_1\bd\system\ip\...`
Boot / device tree (`DeviceTreeBoot\`):
- `sfp10g.dtso` (clock, DMA @9c420000 w/o include-dre, FIFOs @84b20000/@84b30000, ptp-timer @84b10000, ethernet @84b00000), `sfp10g_ptp.dtso` (adds hasptp/ptp-hardware-clock/fifo links)
- `SDCARD_STEPS.md` - full SD-card procedure (BOOT.BIN via xsct `app create` for FSBL/PMUFW + bootgen, `fdtoverlay` merge onto stock system.dtb, kernel config + build with GCC_PLUGINS off)
PTP tool (`ZCU102-PTP\`): `ptp_gpio_sync_tool.py`, `hwts_check.py` (hw timestamp vs PHC test), `ptp_regs.py` (NEW register dump), `ptp_pulse.c`, `README.md`
Test result files from user (in `C:\Users\charduey\Downloads\`): `PHC_Test.txt`, `boot_messages.txt`, `dmesg_dec10.txt`

## Driver / HW facts needed for the fix
- Driver: `xilinx_axienet` xxv path with internal SG-DMA (no `dmas`), uses `axistream-connected`, `axififo-connected` (TX ts FIFO), `xlnx,rxtsfifo`, `ptp-hardware-clock`, `xlnx,eth-hasptp`.
- RX: driver reads one 12-byte record per frame from RX-ts FIFO: `nsec=word0`, `sec=word1`, `time64 = sec*NS_PER_SEC + nsec`. TX record: word0=ns, word1=sec, word2 tag in bits 31:16. One control word per TX frame into the TX-ts FIFO (NOOP or two-step+tag).
- `ptp_xilinx.c`: compatible `xlnx,timer-syncer-1588-2.0` uses period regs 0x130/0x134; `xlnx,has-timer-syncer` -> `use_sys_timer_only` (reads SYS time 0x100/0x104/0x108 after writing 1 to 0x004); probe writes `incr = 4<<48` to sys and port period regs; `max_adj`=64000000. ADI source copy for reference: `C:\fpga_work\tmp_k` (scratch; delete only with user approval).
- Clocks: `sys_cpu_clk` 100 MHz (pl_clk0, zynqmp_clk 71); `sfp_core_clk`=tx_clk_out 156.25 MHz (MAC/DMA/HP0); `sfp_rx_clk`; `sfp_ptp_ts_clk`=pl_clk1 250 MHz. Address map: 0x84B00000 eth, 0x84B10000 ptp timer, 0x84B20000/0x84B30000 FIFOs, 0x9C420000 DMA.
- ptp4l `clockcheck` compares Sync RX hw timestamp against CLOCK_MONOTONIC, so wrong RX stamps -> faults.

## Other pending / lower priority
- Earlier kernel oops (sync external abort at XXV 0x40C in `axienet_pcs_get_state`) when SFP has no signal; workaround: keep eth0 down without a cable. Not root-caused.
- `zcu102_10g_ptp_setup_guide.md` (original AI-written guide) is outdated; update when done.
- Delete scratch `C:\fpga_work\tmp_k` with user approval.
- Unrelated: AD9528 SPI probe error -5 at boot.

## Environment notes
Windows host (PowerShell) for editing; builds/boards on Ubuntu/Linux. Vivado/Vitis 2022.2 (no `hsi`; use xsct). Build with `make`, `ADI_MAX_OOC_JOBS=1`. Prefer `python -B` / `ast.parse` for syntax checks (recursive `Remove-Item` calls were blocked by auto-review).
