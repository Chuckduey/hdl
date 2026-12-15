# ZCU102 PTP GPIO sync

This is a port of the Raspberry Pi 500 PTP GPIO sync tools to the Xilinx ZCU102
(Zynq UltraScale+ ZU9EG). It targets ADI Kuiper Linux (Debian, kernel 6.12.77,
Python 3.13, gcc 14.2).

| File | What it is |
|---|---|
| `ptp_pulse.c` | C pulser. It reads the GEM's PTP hardware clock right before each edge and drives the edge with one store to the PS GPIO controller. |
| `ptp_gpio_sync_tool.py` | Runs `ptp4l` and `phc2sys`, starts `ptp_pulse`, and shows the live histograms and CSV logs. It works the same way as on the Pi. |

The PTP side is unchanged. The ZCU102 Ethernet port (GEM3) uses the same Cadence
`macb` driver as the Pi 500, so the PHC read ioctls and the bad-read protection
carry over. Only the GPIO code is new.

## Build

```
sudo apt install linuxptp gpiod python3-matplotlib python3-numpy python3-tk
gcc -O2 -Wall -o ptp_pulse ptp_pulse.c
```

## 1. Pick the GPIO line

`--gpio` takes `mioN`, `emioN`, or a plain line offset on the `zynqmp_gpio` chip
(MIO 0–77 are lines 0–77; EMIO n is line 78+n).

| `--gpio` | Line | Where to probe | Notes |
|---|---|---|---|
| **`emio0`** (default) | 78 | User LED **DS38** (GPIO_LED_0) | The ADI ZCU102 HDL designs connect PS EMIO `gpio_o[7:0]` to the eight PL user LEDs DS38–DS45 (`gpio_bd_o`). Kuiper's `BOOT.BIN` loads that bitstream. `emio1`–`emio7` are the other LEDs. |
| `mio23` | 23 | PS LED **DS50** | Doesn't depend on the bitstream. The kernel already owns it as the heartbeat LED, so run `echo none \| sudo tee /sys/class/leds/heartbeat/trigger` and add `--allow-busy` (C pulser only). |
| a PMOD pin | EMIO | PMOD J55 / J87 | Best signal for a scope, but the stock ADI designs don't route EMIO there. You would have to add it to the HDL project's `system_top.v` and `.xdc` and rebuild the bitstream. |

The LEDs go through a level shifter. That adds a fixed delay of a few ns that is
the same on both boards, so it doesn't add jitter between them. Probe the LED's
anode or the FPGA side of its series resistor, and connect one ground wire
between the two boards.

**Check before trusting it.** Which LEDs are wired to EMIO depends on which ADI
project is in `BOOT.BIN`, and I couldn't test on a ZCU102. On each board:

```
gpiodetect                         # find the zynqmp_gpio chip (174 lines)
gpioinfo -c gpiochipN | sed -n '80,87p'   # lines 78-85 should be unused
sudo gpioset -c gpiochipN 78=1     # DS38 should light; Ctrl+C to release
```

As a visible test, `sudo ./ptp_pulse --gpio emio0 --width 0.2` blinks the LED
for 200 ms every second. The program prints the chip and line it claimed.
A line that the kernel already uses is refused, and the error names its owner.

## 2. Check the PHC reads

```
sudo ./ptp_pulse --ptp /dev/ptp0 --diag 2000
```

This prints which ioctl it used, the read window, and how many read pairs
disagree by more than 40 ns. On the Pi about 1% did, which was traced to the RP1
PCIe bus. The ZynqMP GEM is on the chip's own bus, so it should be cleaner, but
measure it. `ethtool -T eth0` shows which `/dev/ptpN` belongs to `eth0`; the
Python tool finds it automatically.

## 3. Board setup (same ideas as the Pi)

1. **Keep CPU 3 for the pulser.** Add these to the kernel command line:
   `isolcpus=managed_irq,domain,3 irqaffinity=0-2`.
   Check the current command line with `cat /proc/cmdline`. On Kuiper's ZynqMP
   images it normally comes from the device tree's `/chosen/bootargs` in
   `system.dtb` on the BOOT (FAT) partition:
   ```
   sudo apt install device-tree-compiler
   fdtget /boot/system.dtb /chosen bootargs          # path = your BOOT partition
   sudo cp /boot/system.dtb /boot/system.dtb.bak
   sudo fdtput -t s /boot/system.dtb /chosen bootargs "<old args> isolcpus=managed_irq,domain,3 irqaffinity=0-2"
   ```
   If a `uEnv.txt` or `boot.scr` on that partition sets `bootargs`, edit it
   there instead. After rebooting, `cat /sys/devices/system/cpu/isolated`
   should print `3`.
2. **Fixed CPU clock:**
   `echo performance | sudo tee /sys/devices/system/cpu/cpufreq/policy0/scaling_governor`.
   All four A53 cores share one clock.
3. **Turn off NTP.** The tool turns `systemd-timesyncd` off while it runs and
   back on at exit.
4. **If `/dev/mem` is refused**, `ptp_pulse` prints
   `can't map the GPIO registers via /dev/mem` and falls back to the GPIO ioctl
   (about 5 µs per write, with more jitter). Add `iomem=relaxed` to the kernel
   command line to allow the mapping.

## 4. Run (on each board)

```
sudo python3 ptp_gpio_sync_tool.py --iface eth0 --domain <GM domain> --gpio emio0 \
     --pi_proportional_const=0.1 --pi_integral_const=0.003
```

Use `--headless` if the board has no display. Options the tool doesn't know are
passed to `ptp4l`, as on the Pi. On the Pi, the new network switch made the
biggest difference (PTP offset σ 185 → 64 ns). Use the same switch and the same
Grand Master settings here.

## What changed from the Pi version

- **GPIO.** The RP1 `/dev/gpiomem0` RIO registers are replaced by the ZynqMP PS GPIO
  controller at `0xFF0A0000`, mapped through `/dev/mem`. An edge is one store to
  `MASK_DATA_n_LSW/MSW`, which changes only this pin. The flush reads back
  `DATA_RO_n`, and a fully masked write is the warm-up.
- **Line claim.** The line is first claimed through the GPIO character device
  (`linux/gpio.h` v2 ioctls). The kernel then sets it as an output, keeps other
  users off it, and holds a runtime-PM reference so the controller clock isn't
  gated while it's being written.
- **Fallback.** `--gpio-backend chardev` (Python) or `--no-mmio` (C) uses the
  ioctl. This works for any GPIO chip, including a PL AXI GPIO (`--gpio-chip <label>`).
- **No library needed.** `python3-lgpio` is no longer used.
- **Spin clock.** The arch timer is 100 MHz here (10 ns steps), versus 54 MHz on
  the Pi 5.

make a new directory ZCU102-PTP. Copy over the python and c code for this project to this directory. Then modify t… 
  character device (about 4.8 µs per write), and the Python version claims and pulses a pin too. The fast
  direct-register path and the EMIO-to-LED mapping can only be checked on the board.

  GPIO for the scope. The new --gpio option takes emioN, mioN or a plain line number.
  - Default: emio0 (line 78) → user LED DS38. ADI's standard ZCU102 FPGA designs, which Kuiper's BOOT.BIN loads, wire
    the processor's first eight EMIO outputs to the eight user LEDs DS38–DS45. Probe the LED's anode, or the FPGA side
    of its series resistor. The LED level shifter adds a fixed delay of a few ns, the same on both boards, so it
    won't add jitter between them.
  - Alternative: mio23 → LED DS50. This one works whatever FPGA design is loaded, but the kernel already uses it as
    the heartbeat LED. To use it, run echo none | sudo tee /sys/class/leds/heartbeat/trigger and add --allow-busy.
    That only works with the C pulser.
  - Cleanest signal: a PMOD pin (J55/J87). This needs an FPGA rebuild, because ADI's designs don't route EMIO to the
    PMOD headers.
 
  How the edge works now. The C pulser first claims the line through the kernel's GPIO character device. The kernel
  then makes it an output and keeps the GPIO controller's clock on; writing to it with the clock off can hang the bus.
  Each edge is then one 32-bit write to the controller's register at 0xFF0A0000, through /dev/mem, and it changes
  only that pin.
  - If /dev/mem is refused, the pulser falls back to the kernel ioctl (about 5 µs per write, with more jitter) and
    prints a warning. Adding iomem=relaxed to the kernel command line fixes that.
  - --no-mmio / --gpio-backend chardev uses the ioctl on purpose; with --chip / --gpio-chip it also works for an FPGA
    AXI GPIO.
  - The PTP side is unchanged: the ZCU102 Ethernet uses the same macb driver as the Pi.
  - python3-lgpio is no longer needed.
 
  On each board, before trusting it:
  1. Build the pulser: gcc -O2 -Wall -o ptp_pulse ptp_pulse.c.
  2. Run gpiodetect and gpioinfo, and check that lines 78–85 aren't used by anything.
  3. Run sudo ./ptp_pulse --gpio emio0 --width 0.2. DS38 should blink for 200 ms every second.
  4. Run sudo ./ptp_pulse --diag 2000 to see how often the clock reads disagree. On the Pi about 1% did.
  5. Apply the same boot settings as on the P Jump to bottom 

  If the LED doesn't light in step 3, send me the gpioinfo output and the name of the ADI project you booted, and I'll
  find the right line.

