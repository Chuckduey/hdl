# Handoff: ZCU102 10G SFP + PTP, for a clean PetaLinux build

Open this file in a new chat that starts PetaLinux. Leave the Kuiper Linux
chat on branch `10g_hw_sch`. That line already boots and locks. This line
starts from clean ADI HDL for the ZCU102 and a new PetaLinux project. Do not
copy the Kuiper `Image`, rootfs, or `BOOT.BIN` in as the baseline.

Proven on the Kuiper boards, direct SFP cable, no switch (2026-12-21/22):

* Scope, hardware pulse on J55 pin 1: jitter 4.1 ns, max +18 ns, min -10 ns,
  average 5.3 ns.
* `ptp4l` capture `ptp_direct_ptp_20261221_221046.csv`: 102,936 samples,
  28.6 hours, every sample in servo state s3. Offset -16 to +16 ns, mean 0,
  standard deviation 3.4 ns. Path delay 136 to 142 ns, median 139 ns.
  No sample outside ±100 ns.
* The software GPIO log in the same folder (`ptp_direct_gpio_*.csv`) is a
  different measurement. Its edge error is about 0.6 µs because userspace
  toggles the pin. The scope number is the FPGA scheduler.

Copies of those CSVs are in `C:\Users\charduey\Downloads\2-System-PTP\`.

---------------------------------------------------------------------------------------------

## Where things are

| What | Where |
|------|--------|
| HDL editing | Windows `C:\fpga_work\ADI_HDL`, branch `10g_hw_sch`, tip `5d9554719` |
| GitHub remote `origin` | `https://github.com/Chuckduey/hdl.git` |
| Ubuntu bare remote `ubuntu` | `cduey@CD-HP-FLEX-UBUNTU:git/adi_hdl_ptp.git` |
| Vivado 2022.2 build machine | Ubuntu 24.04 `cduey@192.168.10.208` (`CD-HP-FLEX-UBUNTU`), repo `~/ADI_HDL`, Vivado `/tools/Xilinx/Vivado/2022.2` |
| BOOT.BIN pack | On that same machine, `~/bootgen_new/` (`zynqmp.bif`, `fsbl.elf`, `pmufw.elf`, `bl31.elf`, `u-boot_xilinx_zynqmp_zcu102_revA.elf`, `regs.init`) |
| Kernel patches | `DeviceTreeBoot/kernel_patches/0001` through `0004` |
| Device tree overlay | `DeviceTreeBoot/sfp10g.dtso` (PTP properties are in this overlay) |
| Board programs | `ZCU102-PTP/` |
| Procedures already written | `PTP_HW_PULSE.md`, `PTP_DIRECT_TWO_BOARDS.md`, `REBUILD_GUIDE_PTP.md` |
| Older Kuiper snapshot | `HANDOFF_PTP.md` (2026-12-18). This file supersedes it for the PetaLinux start |

The Vivado project file is not in git. An `.xpr` from Windows stores
`C:/fpga_work/...` and will not open on Linux. Create it on the build
machine with `projects/ad9083_evb/zcu102/create_vivado_project.sh`.

### Boards

Both run the same Kuiper image and the same `BOOT.BIN`. The only persistent
difference is NetworkManager on System 2.

| | System 1, client | System 2, server |
|--|------------------|------------------|
| Hostname | `d34afbb4f3f3` | `ADILinux2` |
| Lab SSH (`eth1`) | `analog@192.168.10.197` | jump through System 1 to `analog@10.0.0.2` |
| SFP `eth0` | `10.0.0.1/24` | `10.0.0.2/24` |
| `eth0` MAC | `02:0a:35:10:90:83` (device tree) | `02:0a:35:10:90:84` (NetworkManager clone) |
| sudo | passwordless | asks for a password |
| ptp4l config | `/etc/ptp4l-client.conf` | `/etc/ptp4l-server.conf` |
| Program | `sudo python3 ptp_hw_pulse.py --role client` | `sudo python3 ptp_hw_pulse.py --role server` |

Domain 19, hardware timestamps, UDPv4, end-to-end delay. SFP0 cages cabled
to each other. Manage the boards on `eth1` or serial while `eth0` is the
10G link. `ipv4.never-default yes` on `eth0` so the lab route stays on `eth1`.

System 2's clone lives in the NetworkManager profile named `eth0`
(autoconnect on, static `10.0.0.2/24`, cloned MAC `02:0a:35:10:90:84`).
`Wired connection 1` and `eth0-linklocal` also bind to `eth0`; those two
have autoconnect off. If either is turned back on, System 2 boots with the
device-tree MAC, both clock identities become `020a35.fffe.109083`, and the
client elects itself. Ping still works. Re-apply with
`ZCU102-PTP/set_server_eth0_mac.sh`.

---------------------------------------------------------------------------------------------

## What a clean PetaLinux build has to recreate

Start from the ADI HDL ZCU102 AD9083 project for the chosen release, and
from a PetaLinux that matches that release's Vivado version. The Kuiper
line is Vivado/Vitis 2022.2, ADI Linux `4b2e305bc496` (6.12.77), HDL branch
`10g_hw_sch`. PetaLinux can move to a newer pair. Port the behavior below,
not the generated bitstream.

### 1. FPGA: 10G SFP0 and the PTP timer

`projects/ad9083_evb/zcu102/sfp_10g_ptp_bd.tcl`, sourced from `system_bd.tcl`.

* Xilinx 10G/25G Ethernet subsystem on SFP0 (`xxv_ethernet_0`), 10GBASE-R.
* `rx_core_clk` is `tx_clk_out` / `sfp_core_clk`, 156.25 MHz. The RX
  timestamp is valid on start-of-packet in that clock. A glue block that
  samples it on `rx_clk_out` produces wrong timestamps.
* Timer syncer `ptp_1588_timer_syncer`, `CORE_CONFIGURATION 1`,
  `RESYNC_CLK_PERIOD 6400`. Port timers track the system timer. One MAC
  clock is 6.4 ns (6400 ps). Leaving the port period at 4 ns makes the
  port timers run at 0.625 of real time.
* TX port time-of-day (`tx_tod_sec_0`, `tx_tod_ns_0`) is already in the
  fabric on `sfp_core_clk`.

CPU physical addresses (the block-design offset `0x44xxxxxx` becomes
`0x84xxxxxx` on ZynqMP, `0x7cxxxxxx` becomes `0x9cxxxxxx`):

| CPU address | Block |
|-------------|--------|
| `0x84B00000` | 10G MAC |
| `0x84B10000` | PTP timer syncer, the PHC |
| `0x84B20000` | TX timestamp FIFO |
| `0x84B30000` | RX timestamp FIFO |
| `0x9C420000` | AXI DMA for the MAC, interrupts 110 and 111 |
| `0x84B40000` | Hardware pulse scheduler. No driver. Userspace maps `/dev/mem` |

Pins, `projects/ad9083_evb/zcu102/system_constr.xdc` and
`projects/common/zcu102/zcu102_system_constr.xdc`:

* SFP0 GT quad 230, refclk pins C8/C7. The Ethernet IP creates the 6.4 ns
  clock. A second `create_clock` on that port is a critical warning.
* SFP TX disable is A12, LVCMOS33, driven high to enable the laser.
* DS38 is `gpio_bd_o[0]`, ball AG14. J55 pin 1 (`pmod0_pin1`) is ball A20,
  bank 47, LVCMOS33, drive 8 mA, fast slew. J55 pins 9 and 11 are ground.

`system_top.v` muxes the scheduler onto those pins. While pulse-enable is
low, DS38 stays the PS GPIO. Both pins carry the same pulse.

### 2. FPGA: pulse scheduler

`projects/ad9083_evb/zcu102/ptp_pulse_sched.v`. It compares TX time-of-day
and pulses. Period and width are added to absolute time, so a frequency
correction does not accumulate. A width shorter than one 6.4 ns tick is
still one tick. A start time already in the past is refused. A time jump
larger than 1 ms while armed drops the schedule.

Registers at `0x84B40000`:

| Offset | Name |
|--------|------|
| `0x00` | CTRL: bit0 ARM, bit1 ABORT, bit2 OUT_EN |
| `0x04` / `0x08` | start seconds, low then high |
| `0x0C` | start nanoseconds, must be under 1e9 |
| `0x10` | period nanoseconds, 1 Hz is 1000000000 |
| `0x14` | count, 0 means continuous, max 65535 |
| `0x18` | width nanoseconds, shorter than the period. 10000000 blinks DS38 |
| `0x1C` | status |
| `0x20` | ID `0x50545031` |

The 100 MHz AXI clock and the 156.25 MHz time-of-day clock cross in this
block. The exceptions are plain `set_false_path` lines in `system_constr.xdc`.
Vivado rejects `foreach` in an XDC file (`Designutils 20-1307`) and then
times the crossing as a 0.4 ns path (setup failed by 3.0 ns, 369 endpoints).
After the plain constraints, routed timing met with worst setup slack
+0.261 ns.

`ptp_pulse_sched_tb.v` is the unit test. Simulate that module by itself.
The full project sim top is `system_top`, and it will not compile until the
block design has been regenerated.

### 3. Linux driver and device tree

PetaLinux needs the same four behaviors as
`DeviceTreeBoot/kernel_patches/`:

1. `0001` programs the port-timer period from `xlnx,port-period-ps`.
2. `0002` bounds the timestamp-FIFO polls and checks the record.
3. `0003` drops a stale RX timestamp FIFO after RX has been idle.
4. `0004` drops older RX records when a frame completes with more than one
   record queued. This matters while traffic keeps RX busy.

Device tree, from `sfp10g.dtso`:

* Timer compatible `xlnx,timer-syncer-1588-3.0`, `reg = <0x84b10000 0x10000>`,
  `xlnx,port-period-ps = <6400>`. The `-2.0` string writes period registers
  at `0x130`/`0x134`, which this IP does not have, so `ptp4l` cannot steer
  the PHC.
* Ethernet compatible `xlnx,xxv-ethernet-1.0` at `0x84b00000`,
  `phy-mode = "10gbase-r"`, `managed = "in-band-status"`.
* `local-mac-address` in the shared tree stays `02:0a:35:10:90:83`.
  The second board's MAC is a board-level setting, not a second bitstream.
* DMA node compatible `xlnx,eth-dma` so a dmaengine driver does not bind it.
  Do not set `xlnx,include-dre`. With DRE the 10G MAC gets a partial TKEEP
  in the middle of the frame and TCP data fails.
* The scheduler has no node. `/dev/mem` at `0x84B40000` is the phase-1 path.
  A UIO or platform node can replace that later.

On aarch64, read the map with `memoryview(mmap).cast("I")`. A 4-byte slice
of the map splits into two loads.

### 4. Userspace that is already written

These can move to the PetaLinux rootfs as-is. They do not depend on Kuiper.

* `ZCU102-PTP/ptp_hw_pulse.py` with `--role server` or `--role client`
  (`--role gm` is the same as server).
* `ZCU102-PTP/ptp4l-server.conf` uses `serverOnly 1`.
* `ZCU102-PTP/ptp4l-client.conf` uses `clientOnly 1` and the popcorn spike
  filter (`gate 10`, `min jitter 20 ns`, `max consecutive rejects 3`).
* `ptp4l` 4.4 warns on `slaveOnly` and `masterOnly`. Its log text still says
  `to MASTER` and `master offset`. That is not a warning.
* Stop `chronyd` on the client. Do not run `phc2sys` on the server.

`ZCU102-PTP/ptp_gpio_sync_tool.py` is the older software pulser. The
hardware scheduler replaces it for the scope measurement.

---------------------------------------------------------------------------------------------

## Build order that worked

1. On the Vivado machine, `./create_vivado_project.sh` in
   `projects/ad9083_evb/zcu102`, then Generate Bitstream. Or `make` for the
   unattended build (`ADI_MAX_OOC_JOBS=1`). `make` deletes the project
   directory's generated files first.
2. Confirm routed timing: WNS and WHS at or above 0, TNS and THS at 0.
   The report is `ad9083_evb_zcu102.runs/impl_1/system_top_timing_summary_routed.rpt`.
3. `system_top.bit` appears only after write_bitstream. Routing alone does
   not write it. Copy that new file over `~/bootgen_new/system_top.bit`.
   The copy that used to sit there was the 2026-12-06 bitstream, and
   `bootgen` packed it into a `BOOT.BIN` identical to the December 8 image.
4. `bootgen -arch zynqmp -image zynqmp.bif -w on -o BOOT.BIN`. The PS
   settings did not change for the scheduler, so the existing FSBL and PMU
   firmware were reused.
5. The ROM loads `BOOT.BIN` from the root of the FAT boot partition. The
   copy under `zynqmp-zcu102-rev10-ad9083-fmc-ebz/` does not configure the
   FPGA. Leave `Image` and `system.dtb` in place on the Kuiper cards.
6. After boot, `sudo devmem 0x84B40020 32` must print `0x50545031`. Any
   other result, or a bus error, means the running FPGA is still the
   previous bitstream. `0x84B10000` (the timer) answers on both bitstreams.

---------------------------------------------------------------------------------------------

## First tests on the PetaLinux images

On both boards, `ethtool eth0` shows `10000Mb/s` and `Link detected: yes`.
From the client, `ping -c 3 10.0.0.2` works, and
`ip neigh show 10.0.0.2` shows `02:0a:35:10:90:84`.

Start the server, then the client. The client log leaves `LISTENING` and
prints `master offset` lines in state s2 or s3. Path delay on the direct
cable is about 140 ns. `sudo devmem 0x84B40020 32` is `0x50545031`, DS38
blinks once a second, and the two J55 pin-1 edges match on the scope.

---------------------------------------------------------------------------------------------

## Still open on the Kuiper line

* Rare RX timestamp faults under load. The popcorn filter is the userspace
  guard. One direct-link run before that filter had a single +71 µs sample
  in about 700. The 28.6 hour run above had none outside ±16 ns.
* Link-down oops in `axienet_pcs_get_state` if the SFP has no signal. Keep
  `eth0` down with no cable.
* AD9528 SPI error -5 at boot. Unrelated to PTP.
* A later schedule, not built: the server sends a burst over Ethernet, for
  example 201 pulses 100 µs apart starting at a given time. The scheduler
  registers already accept that. `ptp_hw_pulse.py` can pass `--count`,
  `--period-ns`, and `--width-ns`. There is no UDP sender yet.
* Throughput was left around 500 Mb/s and not chased.

---------------------------------------------------------------------------------------------

## Coming back to Kuiper

Stay on `10g_hw_sch`. The running cards already have this `BOOT.BIN` and
the 6.12.77 image. Read `PTP_HW_PULSE.md` for the pulse bring-up and
`PTP_DIRECT_TWO_BOARDS.md` for the link and the MAC. The PetaLinux chat
should treat this repository as the source of the HDL and device-tree
changes, and should start its own PetaLinux project rather than rebuilding
the Kuiper image.
