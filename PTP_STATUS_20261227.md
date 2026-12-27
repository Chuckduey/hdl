# ZCU102 10G PTP: Kuiper and PetaLinux, 2026-12-27

Companion documents: `PTP_STATUS_20261217.md` (the earlier switch-and-GPS
snapshot), `HANDOFF_PETALINUX.md` (how the PetaLinux line was started),
`PTP_HW_PULSE.md` (the Kuiper procedure for the hardware pulse). This file
is the closing snapshot for the IEEE 1588 work on these two boards. The next
session is White Rabbit Light, in the HDL repositories for that project.

---------------------------------------------------------------------------------------------

## 1. Where we are

**Both Linux builds lock two ZCU102 boards to each other over a direct SFP
cable, and the scope agrees.**

| Item | Kuiper | PetaLinux 2022.2 |
|------|--------|------------------|
| Kernel | 6.12.77 (`4b2e305bc496`) | 5.15.36. `uname -v` stays `Mon Oct 3 01:50:07 MDT 2022` because the build timestamp is fixed. Confirm a new `Image` with `md5sum` |
| `ptp4l` | 4.4. Config words are `serverOnly` / `clientOnly` | 3.1.1. Config words are `masterOnly` / `slaveOnly` |
| 10G port | `eth0` | `eth1`. `eth0` is the GEM management port |
| Link | Direct SFP cable, domain 19, hardware timestamps, two-step, E2E | Same |
| Servo record | 28.6 h, offset standard deviation 3.4 ns, every sample s3 | 14.5 h, offset robust sigma 2.97 ns, samples in s2 (locked on 3.1.1) |
| Scope, J55 pin 1 | 4.1 ns jitter, max +18 ns, min -10 ns, average 5.3 ns | 3391 triggers, 1-sigma 3.75 ns, max +19.2 ns, min -5.2 ns |
| Software GPIO edge | about 0.6 us | 0.61 us. This is the userspace write, not the sync error |

The two results are the same class of measurement. Path delay on the direct
cable is about 140 ns on both (Kuiper median 139 ns, PetaLinux 142 ns).
The PetaLinux frequency correction sat at +3647 ppb for the whole night
(robust sigma 19 ppb). That is the offset between the two boards'
oscillators, and it was stable.

The number to carry forward is the scope number, about 4 ns one-sigma
between the two boards' hardware pulses. `ptp4l`'s own offset is necessary
and it matched, but it is computed from the timestamps the servo is already
using.

---------------------------------------------------------------------------------------------

## 2. The two builds

Same FPGA behavior on both lines: Xilinx 10G/25G Ethernet on SFP0,
`ptp_1588_timer_syncer` with `CORE_CONFIGURATION 1` (port timers follow the
system timer), and `ptp_pulse_sched` at CPU address `0x84B40000`. The
scheduler drives DS38 and J55 pin 1 together. Register `0x20` reads
`0x50545031` when that bitstream is the one that booted. The MAC drives the
port period on its own pins, so the AXI port-period registers do not steer
the timestamp.

| | Kuiper | PetaLinux |
|--|--------|-----------|
| HDL | `C:\fpga_work\ADI_HDL`, branch `10g_hw_sch` | Same HDL. Slim project `projects/zcu102_sfp10g`, no AD9083 |
| Frozen tag | `good-config-10g-ptp` | `good-petalinux-ptp4l` |
| HDL commit | (the December baseline) | `a46dbd755` on `origin/10g_hw_sch`. The tag is local until it is pushed |
| Image project | Kuiper rootfs, analog user | `/data/projects/zcu102_desktop` on `cduey@192.168.10.208`, commit `c13da4b`, tag `good-petalinux-ptp4l` |
| SSH | `analog@192.168.10.197` was the Kuiper lab address | `cduey@192.168.10.120` and `cduey@192.168.10.119`. Dropbear is the SSH server |
| Desktop | Kuiper desktop | XFCE as user `cduey`, X server as root, armsoc. No `.Xauthority`. `DISPLAY=:0` |

Board identity on the PetaLinux cards, left as it ran for the lock:

| | System 1, client | System 2, grandmaster |
|--|------------------|------------------------|
| GEM SSH | `cduey@192.168.10.120` | `cduey@192.168.10.119` |
| GEM MAC | `00:0a:35:00:eb:3c` | `00:0a:35:00:eb:3b` |
| SFP | `eth1` `10.0.0.1/24`, MAC `02:0a:35:10:90:84` | `eth1` `10.0.0.2/24`, MAC `00:0a:35:00:00:01` |

The two SFP MAC addresses are different, so the PTP clock IDs stay apart.
They are not the pair written in the earlier Kuiper notes (`90:83` / `90:84`).
Copying one board's rootfs or its `.link` files onto the other would make
the clock IDs collide. `ZCU102-PTP/set_server_eth0_mac.sh` is a Kuiper
NetworkManager script and does not belong on this image.

---------------------------------------------------------------------------------------------

## 3. Measured sync quality

### 3.1 Kuiper, direct cable, 2026-12-21/22

`ptp_direct_ptp_20261221_221046.csv`: 102,936 samples, 28.6 hours, every
sample in s3. Offset -16 to +16 ns, mean 0, standard deviation 3.4 ns.
Path delay 136 to 142 ns, median 139 ns. No sample outside ±100 ns.
Copies are in `C:\Users\charduey\Downloads\2-System-PTP\`.

Scope on J55 pin 1: jitter 4.1 ns, max +18 ns, min -10 ns, average 5.3 ns.
The software GPIO log from the same run is a different measurement.

### 3.2 PetaLinux, direct cable, overnight 2026-12-26/27

`ptp_gpio_sync_ptp_20261227_085433.csv` on system 1: 52,055 samples, from
17.6 s to 52,157 s (14.5 h), state s2 from the first kept sample to the
last. Tool summary:

| Quantity | mean | 3-sigma | median | robust sigma | P1 .. P99 |
|----------|------|---------|--------|--------------|-----------|
| ptp4l offset | 0.00 ns | 9.41 ns | 0 ns | 2.97 ns | -7 .. +7 ns |
| Frequency adjustment | +3647 ppb | 83 ppb | +3649 ppb | 19 ppb | +3526 .. +3707 ppb |
| Path delay | 142.1 ns | 1.94 ns | 142 ns | 0 ns | 141 .. 143 ns |
| phc2sys (CLOCK_REALTIME vs PHC) | 0.00 ns | 18.67 ns | 0 ns | 4.45 ns | -14 .. +11 ns |
| GPIO edge, schedule to write done | 0.61 us | 0.20 us | 0.60 us | 0.03 us | 0.6 .. 1.0 us |

Scope the same day, hardware pulse, 3391 triggers: 1-sigma 3.75 ns, max
+19.2 ns, min -5.2 ns.

### 3.3 The PetaLinux driver fix that made the lock real

The 2022.2 `ptp_xilinx` driver writes the system-timer period at
`0x130`/`0x134`. On `ptp_1588_timer_syncer` v2.0.4 the live period is
`0x034`/`0x038`. Writes to `0x130` do not move the counter. With that
driver the servo pinned the frequency at +64,000,000 ppb (its 6.4% limit)
and the offset walked at the crystal rate, about 3.6 ppm. Pointing the
period and the time step at the system timer is the patch in the
PetaLinux tag. The 4 ns boot rate comes from the IP parameter
`SYS_CLK_PERIOD_SCALED_2_48` (`pl_clk1` is 250 MHz). The Kuiper port-period
patch (`xlnx,port-period-ps` = 6400) is a different kernel and does not
belong on this bitstream.

---------------------------------------------------------------------------------------------

## 4. What the PetaLinux image actually took

The FPGA work was shared with the Kuiper line. The extra time was the
rootfs and one register address.

The image has no package feed (`CONFIG_package-feed-uris` is empty). A
package that is "in the rootfs config" still has to be installed from the
RPM under `build/tmp/deploy/rpm/cortexa72_cortexa53/`, and shared-state
restores keep the October 2022 file dates. These are the pieces that were
missing after the first boot and that the plot tool needs:

| Need | What had to be added |
|------|----------------------|
| `import matplotlib` | `python3-matplotlib`, `python3-numpy`, and `python3-pillow` |
| Pillow's shared libraries | `lcms`, `libtiff5`, `openjpeg`, installed in the same `rpm -ivh` |
| A live window | `python3-tkinter` built with Tk for the target only. `PACKAGECONFIG` Tk on `python3-native` loops through tk, X, and meson |
| The Tk module itself | The rebuilt RPM (190009 bytes, 2026-12-26). An earlier RPM of the same name had the Python package and no `_tkinter.so`. Reinstall with `rpm -Uvh --replacepkgs` |
| `libtk8.6.so` | Inside `tk-lib`. There is no `libtk8` RPM. `tk` is the Tcl scripts |
| `Tk()` | `tcl`, which provides `/usr/lib/tcl8.6/init.tcl` |
| Building `ptp_pulse` on the board | `packagegroup-core-buildessential`. On 5.15 the extended PTP offset ioctl has no `clockid` field; that is the `ptp_pulse.c` change in `a46dbd755` |
| Everyday tools | `ethtool`, `git`, `openssh-keygen`, `linuxptp`, `x11vnc` |

`user-rootfsconfig` and `project-spec/configs/rootfs_config` both have to
list a package, then `petalinux-config -c rootfs --silentconfig`. A literal
backslash-n in those files fails the config step.

System 2 has this userspace stack as of 2026-12-27 (Pillow, Tcl, Tk,
`_tkinter.so`, and the `ptp_pulse` binary). The overnight lock and the
scope run used system 1 as the client, which is the board that has to steer.

---------------------------------------------------------------------------------------------

## 5. What moves forward: White Rabbit Light

White Rabbit Light replaces this PTP engine. The Xilinx timer-syncer
driver, the 10G timestamp-FIFO patches, `ptp_pulse_sched`, the
`eth0`/`eth1` assignment, and the linuxptp 3.1 versus 4.4 config files
stay with this project. The next session starts from the White Rabbit HDL
repositories and builds a Linux system around that design.

What is worth setting up again, because it is how these two builds were
judged:

1. **Two boards, two roles, a separate management port.** One grandmaster,
   one client, a direct timing link, and SSH on an interface that stays up
   when the timing port is restarted. Keep each board's MAC and address in
   board-local network files so a new rootfs does not give both boards the
   same clock identity.
2. **The same two measurements.** A long `ptp4l`-style log reduced to mean,
   3-sigma, median, robust sigma, and P1/P99 for offset, frequency, and
   path delay, plus the system-clock-to-NIC-clock offset. And a hardware
   pulse on a scope, grounds tied, reported as 1-sigma, max, and min over
   a few thousand triggers. The software GPIO edge (0.6 us here) is a
   scheduling measurement and is not the number to compare.
3. **The bar these boards reached.** About 4 ns one-sigma between the two
   hardware pulses, a servo offset of a few nanoseconds, and a stable path
   delay near 140 ns on a short direct 10G cable. A White Rabbit run should
   publish the same fields so it can sit next to section 3.
4. **A small Linux image that can run those tests.** Python 3, matplotlib
   with a real window (Pillow, Tk, and Tcl, not just the Python packages),
   a compiler, ssh, and a plot while the run is going. Section 4 is the
   list of packages that were actually required on PetaLinux 2022.2. Check
   that a new image can `import matplotlib` and open a window before the
   first overnight run.
5. **A hardware pulse the scope can see.** On this design that is
   `ptp_hw_pulse.py` arming `0x84B40000`, with J55 pin 1 and DS38. White
   Rabbit will have its own pulse or PPS output. The test program should
   arm that output from the same timebase the sync uses, and print the
   time it armed.

`ptp_gpio_sync_tool.py` can be a reference for the summary math and the
CSV columns. It should not be the White Rabbit program: it parses `ptp4l`
3.1 text, starts `ptp4l -i eth1 -s`, and times a software GPIO write.

---------------------------------------------------------------------------------------------

## 6. Reproducing the PetaLinux result

Grandmaster on system 2, then the client on system 1. SFP0 cabled to SFP0.

```bash
# system 2 (192.168.10.119), no phc2sys on this side
sudo ptp4l -m -H -4 -E -i eth1 --domainNumber=19 --masterOnly=1
```

```bash
# system 1 (192.168.10.120)
cd /home/cduey/hdl/ZCU102-PTP
sudo python3 ptp_gpio_sync_tool.py -i eth1
```

Hardware pulse, after writing a 3.1.1 config (`masterOnly` / `slaveOnly`,
interface `eth1`). The files in `ZCU102-PTP/ptp4l-*.conf` are the Kuiper
4.4 files (`serverOnly`, section `[eth0]`).

```bash
# system 2
cd /home/cduey/hdl/ZCU102-PTP
sudo python3 ptp_hw_pulse.py --role server --iface eth1

# system 1
sudo systemctl stop systemd-timesyncd
cd /home/cduey/hdl/ZCU102-PTP
sudo python3 ptp_hw_pulse.py --role client --iface eth1
```

Probe J55 pin 1 on each board and tie the grounds together. The script
prints a sentence about `clientOnly`; on this image `slaveOnly` is the
word `ptp4l` 3.1.1 accepts. Add `--width-ns 1000` for a 1 us pulse.
Ctrl-C prints `disarmed`. Start `systemd-timesyncd` again on the client
afterward.

Files from the PetaLinux night: `ptp_gpio_sync_*_20261227_085433.csv` and
`ptp_gpio_sync_20261227_085433.png` in `/home/cduey/hdl/ZCU102-PTP/` on
system 1.
