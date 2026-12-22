# Hardware PTP pulse: DS38 and J55 pin 1

Both boards use one bitstream and the kernel Image already on the SD cards.
Do not replace `Image` or `system.dtb`. The only boot file that changes is
`BOOT.BIN`.

The pulse is generated in the FPGA from the same time `ptp4l` steers. A
program writes the start time into the scheduler at `0x84B40000`. DS38 and
J55 pin 1 (scope) rise together. The first schedule is one edge per PTP
second, 10 ms wide, so the LED is visible. Ctrl-C gives the LED back to the
software GPIO.

| Board | Role | eth0 | Program |
|-------|------|------|---------|
| System 2 | server | 10.0.0.2/24, MAC `02:0a:35:10:90:84` | `ptp_hw_pulse.py --role server` |
| System 1 | client | 10.0.0.1/24, MAC `02:0a:35:10:90:83` | `ptp_hw_pulse.py --role client` |

Domain 19, hardware timestamps, two-step, end-to-end. Cable the SFP0 ports
to each other. Use `eth1` or the serial console while changing `eth0`.
Address and MAC setup is in `PTP_DIRECT_TWO_BOARDS.md` sections 1 and 2.
Leave those settings as they are if ping `10.0.0.2` from System 1 already works.

---------------------------------------------------------------------------------------------

## 1. Get the HDL onto the Vivado machine

The bitstream is built on the Ubuntu 24.04 machine (Vivado 2022.2), from
branch `10g_hw_sch`. That tree must contain `ptp_pulse_sched.v`.

On the PC, if the Ubuntu bare repo does not yet have the latest commits:

```powershell
cd C:\fpga_work\ADI_HDL
git push ubuntu 10g_hw_sch
```

On the Vivado machine:

```bash
cd ~/ADI_HDL
git fetch origin
git switch 10g_hw_sch
git pull --ff-only origin 10g_hw_sch
git log -1 --oneline
test -f projects/ad9083_evb/zcu102/ptp_pulse_sched.v && echo SCHEDULER_PRESENT
```

`SCHEDULER_PRESENT` must print. `origin` on that machine is
`~/git/adi_hdl_ptp.git`.

## 2. Create the Vivado project, then build

Close Vivado first if it is open on `ad9083_evb_zcu102.xpr`. Git does not
carry that project. The copy built on Windows stores `C:/fpga_work/...`,
which is the `Project 1-311` error (`system.bd`, `system_wrapper.v`,
`system_top.dcp`). Create the project on this machine, then open it:

```bash
cd ~/ADI_HDL/projects/ad9083_evb/zcu102
source /tools/Xilinx/Vivado/2022.2/settings64.sh
./create_vivado_project.sh
vivado ad9083_evb_zcu102.xpr &
```

`create_vivado_project.sh` builds the ADI IP, writes `system.bd` and
`system_wrapper.v`, and stops before synthesis. In the GUI use
**Generate Bitstream**. Expect 1–3 hours. The same unattended build is:

```bash
cd ~/ADI_HDL/projects/ad9083_evb/zcu102
source /tools/Xilinx/Vivado/2022.2/settings64.sh
export ADI_MAX_OOC_JOBS=1
make 2>&1 | tee ~/hdl_build_$(date +%Y%m%d_%H%M).log
```

`make` deletes any project already in this directory and creates a new one,
so run it on its own, or after you are finished with the GUI.

`make` prints one line, `... OK` or `... FAILED`. The real log is
`ad9083_evb_zcu102_vivado.log` in that directory.

```bash
grep -nE "^(ERROR|CRITICAL WARNING)" ad9083_evb_zcu102_vivado.log | head -40
grep -n "ptp_pulse_sched" ad9083_evb_zcu102_vivado.log | head
grep -A12 "Design Timing Summary" $(find . -name "*timing_summary_routed.rpt" | head -1)
ls -l ad9083_evb_zcu102.sdk/system_top.xsa ad9083_evb_zcu102.runs/impl_1/system_top.bit
```

Stop if the log contains `ptp_pulse_sched_0 has no s_axi` or `was not mapped`.
Timing must show WNS and WHS at or above 0, and TNS and THS at 0.
A line `WARNING: ptp_pulse_sched CDC false path matched no cells` is not a
reason to keep the bitstream; send that log. Copy `system_top.bit` and
`system_top.xsa` to the Vitis machine. Their timestamps must be from this build.

## 3. Build BOOT.BIN (Vitis)

On the Ubuntu 18.04 machine, same as `REBUILD_GUIDE_PTP.md` Part B. The
processing system did not change. Regenerating FSBL and PMU firmware still
matches this XSA.

```bash
source /opt/Xilinx/Vitis/2022.2/settings64.sh
mkdir -p ~/bootgen_hwpulse && cd ~/bootgen_hwpulse
cp <path>/system_top.bit <path>/system_top.xsa .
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
cp ws/fsbl/Debug/fsbl.elf fsbl.elf
cp ws/pmufw/Debug/pmufw.elf pmufw.elf
bootgen -arch zynqmp -image zynqmp.bif -w on -o BOOT.BIN
ls -l BOOT.BIN
```

`MCDMA ... not connected properly` from xsct is harmless. Copy this
`BOOT.BIN` to the PC. Do not build or copy a new `Image`.

## 4. Put BOOT.BIN on both SD cards

The kernel `Image` and `system.dtb` already on the cards stay. With one card
in the reader, on the FAT boot partition:

1. Copy the existing `BOOT.BIN` to `BOOT.BIN.pre_hwpulse`, in the partition
   root and in `zynqmp-zcu102-rev10-ad9083-fmc-ebz/`.
2. Copy the new `BOOT.BIN` over `BOOT.BIN` in both of those places.
3. Do not touch `Image` or `system.dtb`. If `uEnv.txt` names a different
   directory, update `BOOT.BIN` there too.
4. Eject the card. Repeat for the second board's card.

Both cards get the same `BOOT.BIN`. Boot each board and log in on `eth1` or
serial. `uname -r` should still be the Image you already run
(`6.12.77-g4b2e305bc496`).

## 5. Copy the program to both boards

From the PC, with each board's `eth1` address:

```powershell
scp C:\fpga_work\ADI_HDL\ZCU102-PTP\ptp_hw_pulse.py analog@<board>:/home/analog/adi_hdl_ptp/ZCU102-PTP/
```

## 6. System 2 MAC, every boot

The device tree MAC is the same on both boards. System 2 keeps
`02:0a:35:10:90:84` in the NetworkManager profile named `eth0`. That profile
was not set to autoconnect, and `eth0-linklocal` was, so a reboot brought
`eth0` up with the device-tree MAC. On System 2, once:

```bash
cd ~/adi_hdl_ptp/ZCU102-PTP
sudo ./set_server_eth0_mac.sh
```

`ip -br link show eth0` must show `02:0a:35:10:90:84` and `10.0.0.2/24`.
The setting is on the root filesystem, so a new `BOOT.BIN` does not clear it.

## 7. Config files

`ptp4l` 4.4 warns on `slaveOnly` and `masterOnly`. The files use `clientOnly`
and `serverOnly`. Copy them from this directory:

```bash
sudo cp ptp4l-server.conf /etc/ptp4l-server.conf
sudo cp ptp4l-client.conf /etc/ptp4l-client.conf
```

System 2 uses the server file. System 1 uses the client file. The client file
keeps the popcorn filter from the direct-link runs.

## 8. Run

SFP0 linked, `ethtool eth0` showing `10000Mb/s` and `Link detected: yes` on
both. Probe J55 pin 1 on each board and tie the grounds together. DS38 is
the same edge, 10 ms wide.

Stop anything already using the PTP port. On System 2:

```bash
sudo pkill ptp4l; sudo pkill phc2sys
cd ~/adi_hdl_ptp/ZCU102-PTP
sudo python3 ptp_hw_pulse.py --role server
```

Wait until it prints `armed at PTP second ...`. It also prints ptp4l's
`to MASTER` line. That word is ptp4l's port state, and this build still
prints it. Do not start phc2sys on the server.

On System 1:

```bash
sudo pkill ptp4l; sudo pkill phc2sys
sudo systemctl stop chronyd
cd ~/adi_hdl_ptp/ZCU102-PTP
sudo python3 ptp_hw_pulse.py --role client
```

The client waits until three locked ptp4l samples are inside ±5 µs, then
arms the next whole PTP second. Both edges then fall on the same second.

Pass: the program prints `armed at PTP second`, DS38 blinks once a second,
and the two J55 pin-1 edges line up on the scope. The first arm can be a
couple of seconds after the master. Ctrl-C on either board prints
`disarmed` and stops the ptp4l that program started.

If the program exits with `scheduler ID is 0x00000000` or any value other
than `0x50545031`, that card is still running the previous `BOOT.BIN`.

A 1 µs pulse, for a scope that should not show the 10 ms LED blink, is the
same command with `--width-ns 1000`.
