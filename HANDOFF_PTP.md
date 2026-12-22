# HANDOFF: ZCU102 + AD9083 EVB, 10G SFP0 + IEEE 1588 PTP (Kuiper line)

The PetaLinux start, with the 2026-12-22 lock result and the file map, is
`HANDOFF_PETALINUX.md`. This file remains the Kuiper snapshot.

Workspace: `C:\fpga_work\ADI_HDL` (ADI HDL branch `hdl_2022_r2`, Vivado/Vitis 2022.2,
project `projects/ad9083_evb/zcu102`). Git branch `ptp-10g-work`, remote `ubuntu` =
`cduey@CD-HP-FLEX-UBUNTU:git/adi_hdl_ptp.git` (see `GIT_SERVER_SETUP.md`).
Full procedure + results: `REBUILD_GUIDE_PTP.md` (Parts A-J). Status snapshot, optical vs copper results and the
improvement/brainstorm list (external reference clock etc.): `PTP_STATUS_20261217.md`. Transcripts of earlier chats are in
`C:\Users\charduey\.cursor\projects\c-fpga-work-ADI-HDL\agent-transcripts\` (search, do not read linearly).

## STATE (2026-12-18): WORKING, one kernel patch not yet built
* 10G link up (10 Gb/s full), ping/TCP/SSH work. PHC `/dev/ptp0` = PL timer (`ethtool -T eth0`).
* TX and RX hardware timestamps correct; port timers follow the system timer (CORE_CONFIGURATION 1).
* `ptp4l -s -m -i eth0 --domainNumber=19` locks to a MasterClock GMR1000. Old switch: offset robust
  sigma about 46 ns, path delay 7.89 us. New SFP switch (GM on its 1G copper port, board still on 10G):
  robust sigma about 18 ns, path delay 7.28 us, frequency spread still ~52 ppb. Details in
  `PTP_STATUS_20261217.md` section 1.3.
  `ZCU102-PTP/ptp_gpio_sync_tool.py` works (GPIO edge error 0.6 us = software latency).
* Uptime test: 42.8 h without a crash (the original "crash after about 12 h" is not explained, not reproduced).

## Root causes found and fixed (details: guide section 0)
1. Port timers ran x0.625 (driver 4 ns vs MAC clock 6.4 ns) -> kernel patch 0001 + `xlnx,port-period-ps = <6400>`.
2. Port timers drifted vs the system timer -> timer syncer `CORE_CONFIGURATION 1`, `RESYNC_CLK_PERIOD 6400` (bitstream).
3. RX timestamp glue in the wrong clock domain -> moved to `sfp_core_clk` (= `rx_core_clk`) (bitstream); patch 0002
   hardens the driver (100 us bounded polls instead of 1 s, record validation, resync).
4. Stale RX timestamp records (leak of about 1 record per 40-100 s) made timestamps lag by seconds over hours
   -> kernel patch 0003 (reset the FIFO after 5 ms RX idle if words remain; dmesg
   `RX timestamp FIFO resync: dropped 3 stale word(s)`). 0003 does not run while traffic keeps RX busy:
   the next frame inherits the stale record. Measured 2026-12-18, 8 times in 8.5 h, PHC slewed by up to
   4.5 ms for ~10 s. Kernel patch 0004 drops older records when a frame completes with 2+ records queued.
   Written and `git apply --check` passed on top of 0003. NOT in the running kernel yet (rebuild Part D,
   now 0001-0004; no FPGA or DTB change).
5. ptp4l could not steer the clock (offset +470 ns/s): DT compatible must be `xlnx,timer-syncer-1588-3.0` so the
   driver writes the system period to 0x034/0x038 (the 0x130/0x134 of `-2.0` do not exist in this IP). Proven with
   `ptp_regs.py --sys-ppm 100` (x1.000097 on sys/tx/rx).
Also: `xlnx,include-dre` must NOT be in the DMA node (TCP data fails). Always `rm -f` old `.dtbo`/`.dtb` before rebuilding
(a stale `sfp10g.dtbo` once hid a dtc error).

## Open items
* Source of the leaked RX records (suspect: line-coding errors `rx_bad_code` 20-98/min on the 10G link: SFP module/cable/
  partner port; resyncs often come in pairs exactly 1.000 s apart -> a 1 Hz frame?). Tools: `ZCU102-PTP/mac_stats.py`.
  Not harmless under load (see patch 0004 above). Rebuild the kernel before the next long PTP run.
* Optical vs copper DONE (guide Part J3): `eth1` = PS GEM3 RJ45 (`/dev/ptp1`). Offset robust sigma 44.5 ns (copper) vs 46.0 ns
  (optical) on the old switch. The new switch then took the 10G port to ~18 ns, so the old floor was the switch. Next: direct GM link,
  quiet network, hardware 1PPS out/in, external 10/100 MHz reference (see `PTP_STATUS_20261217.md`).
* The 12 h crash cause is unknown; `ZCU102-PTP/soak_logger.py` + guide Part G keep logging.
* Kernel oops in `axienet_pcs_get_state` (XXV 0x40C) when SFP has no signal; keep eth0 down without a cable.
* AD9528 SPI probe error -5 at boot (unrelated).
* `C:\fpga_work\tmp_k` (scratch copy of ADI Linux sources): delete only with the user's approval.
* `zcu102_10g_ptp_setup_guide.md` is outdated (superseded by `REBUILD_GUIDE_PTP.md`).
* Optional: port to hdl_2026_r1 / Vivado 2025.1.

## Key facts
* Registers (PTP timer @0x84B10000): config 0x000; snapshot 0x004 (write 1); system time 0x100/0x104/0x108;
  TX port 0x214/0x218/0x21C; RX port 0x234/0x238/0x23C; port periods 0x208/0x20C (TX), 0x228/0x22C (RX);
  system period (v3) 0x034/0x038. Periods are Q16.48 ns (4 ns = `0x0004000000000000`, 6.4 ns = `0x0006666666666666`).
* MAC (PG210) @0x84B00000, statistics latched by writing 1 to TICK_REG 0x0020. TX-ts FIFO 0x84B20000, RX-ts FIFO 0x84B30000
  (AXI FIFO: ISR 0x00, RDFR 0x18, RDFO 0x1C, RDFD 0x20, RLR 0x24, SRR 0x28; reset mask 0xA5). One 12-byte `{ns, sec, 0}` record
  per received frame; stale records persist, a deficit heals itself.
* aarch64 Python: never read device registers with a 4-byte mmap slice (two loads, pops two FIFO words); use
  `memoryview(mmap).cast("I")`.
* Kernel: ADI linux commit 4b2e305bc496 (6.12.77); patches in `DeviceTreeBoot/kernel_patches/0001..0003`, applied in `~/linux`
  on the Ubuntu 24.04 box; `uname -r` must read `6.12.77-g4b2e305bc496-dirty`.
* DT: overlays `sfp10g.dtso` + `sfp10g_ptp.dtso` onto the STOCK `stock_system.dtb` with `fdtoverlay`; guide Part C has
  five mandatory `fdtdump` checks.
* Clocks: `sys_cpu_clk` 100 MHz; `sfp_core_clk` = `tx_clk_out` 156.25 MHz; `sfp_ptp_ts_clk` 250 MHz.

## Machines
* Windows PC (PowerShell) `C:\fpga_work\ADI_HDL`: editing, git. Passwordless SSH to the two machines below works.
* Ubuntu 24.04 `cduey@192.168.10.208` (`CD-HP-FLEX-UBUNTU`): Vivado, kernel tree `~/linux`, repo `~/ADI_HDL`, bare repo
  `~/git/adi_hdl_ptp.git`. Ubuntu 18.04 box with Vitis builds BOOT.BIN.
* ZCU102 `analog@192.168.10.195` (hostname `d34afbb4f3f3`): repo `~/adi_hdl_ptp`, scripts in `~/adi_hdl_ptp/ZCU102-PTP`.
  sudo needs a password until the user enables passwordless sudo.
* Vivado/Vitis 2022.2 (no `hsi`; use xsct). Build with `make`, `ADI_MAX_OOC_JOBS=1`.
