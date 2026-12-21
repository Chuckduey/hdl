# Direct SFP link: System 2 grandmaster, System 1 slave

Two ZCU102 boards, SFP0 (`eth0`) cabled straight to each other. No switch.
System 2 is the PTP grandmaster. System 1 runs `ptp_gpio_sync_tool.py`.

| Board | Role | eth0 address |
|-------|------|----------------|
| System 2 | grandmaster | 10.0.0.2/24 |
| System 1 | slave | 10.0.0.1/24 |

Domain 19, hardware timestamps, two-step, end-to-end delay. Same as the GMR1000 tests.

Do this from the copper port (`eth1`) or the serial console. Changing `eth0` drops a
session that is using the SFP port.

---------------------------------------------------------------------------------------------

## 1. Cable and link

Plug the two SFP0 cages together (DAC, or a fiber pair with a module in each cage).
On both boards:

```bash
sudo ip link set eth0 up
ethtool eth0 | grep -E "Speed|Link|Duplex"
```

Both must show `Speed: 10000Mb/s`, `Duplex: Full`, `Link detected: yes` before continuing.
`Speed: 10Mb/s` or `Link detected: no` is the cable or the module, not PTP.

## 2. Static addresses

Leave `eth1` on the lab network. Only `eth0` moves to 10.0.0.0/24, and it must not
become the default route.

On System 2:

```bash
CON=$(nmcli -g GENERAL.CONNECTION device show eth0)
# if CON is empty, create one:
#   sudo nmcli connection add type ethernet ifname eth0 con-name sfp-direct
#   CON=sfp-direct
sudo nmcli connection modify "$CON" \
  ipv4.method manual \
  ipv4.addresses 10.0.0.2/24 \
  ipv4.gateway "" \
  ipv4.never-default yes
sudo nmcli connection up "$CON"
ip -br addr show eth0
```

On System 1, the same commands with `ipv4.addresses 10.0.0.1/24`.

The device tree gives both boards the same `eth0` MAC, `02:0a:35:10:90:83`. ptp4l builds its clock
identity from that MAC (`020a35.fffe.109083`). With two copies of the same identity on the
cable, each side treats the other's Announce as its own and never locks. Ping still works.
Set a different MAC on System 2 only:

```bash
CON=$(nmcli -g GENERAL.CONNECTION device show eth0)
sudo nmcli connection modify "$CON" 802-3-ethernet.cloned-mac-address 02:0a:35:10:90:84
sudo nmcli connection up "$CON"
ip link show eth0
```

`link/ether` must show `02:0a:35:10:90:84` on System 2 and `02:0a:35:10:90:83` on System 1.

Check, from System 1:

```bash
ping -c 3 10.0.0.2
```

`ip route` on each board should still show the lab gateway via `eth1`, not via `eth0`.

## 3. System 2: grandmaster

`masterOnly 1` stops the best-master election from ever making System 2 a slave.
One file, then run it in its own terminal and leave it running:

```bash
sudo tee /etc/ptp4l-master.conf >/dev/null << 'EOF'
[global]
domainNumber            19
masterOnly              1
time_stamping           hardware
network_transport       UDPv4
delay_mechanism         E2E
slaveOnly               0
[eth0]
EOF

sudo pkill ptp4l; sudo pkill phc2sys
sudo ptp4l -f /etc/ptp4l-master.conf -m -i eth0
```

Pass: a line `port 1 (eth0): ... to MASTER` and no `LISTENING` stuck forever.
`ethtool -T eth0` must still say `PTP Hardware Clock: 0`. Do not start phc2sys on
the master. Its PHC is the time source for this test.

## 4. System 1: the sync test

The tool starts its own slave ptp4l and phc2sys. Stop anything already running:

```bash
sudo pkill ptp4l; sudo pkill phc2sys
sudo systemctl stop chronyd
cd ~/adi_hdl_ptp/ZCU102-PTP
sudo python3 ptp_gpio_sync_tool.py --iface eth0 --domain 19 --prefix ptp_direct --echo
```

Leave the window open. The line "Discarding the first 10 s..." is printed before ptp4l has
locked, and the histograms stay empty until about 20 s: the same ~10 s your manual run
took to reach s2, plus 10 s the tool throws away. Closing the window ends the run, and
with no stored samples it writes no ptp csv. `--echo` shows the same text as the manual
command. The tool does not stop chronyd itself; that service fights phc2sys.

What to compare with the switch runs (robust sigma about 18 ns, path delay about 7280 ns):

* Path delay should fall from about 7.3 us to well under 1 us. A direct 10G link has
  only the two MACs and the cable.
* Offset robust sigma is the number this test exists to measure. The switch was the
  previous floor.
* The first pulse may skip several seconds. That is ptp4l stepping the clock at
  startup, the same as on the switch runs. Judge the run after the step.

Ctrl-C writes the CSVs and the PNG. The prefix keeps them separate from the switch runs.

## 5. Keeping one bad timestamp from moving the clock

Direct-link result (`ptp_direct_*_20261220_154229`, 12 minutes, 1 Hz): offset robust
sigma 3.0 ns, path delay 139 ns. One sample was wrong by +73 us. The path delay did not
move. The servo then pulled the real clock by about 73 us and took about 10 s to settle.
That is 1 bad sample in 700, which is the "1 in 1k" rate. The floor between jumps is a
few nanoseconds, so a tighter servo is not the missing piece. The bad sample has to be
ignored.

`servo_offset_threshold` does **not** drop that sample. It only decides when the
printed state changes from `s2` to `s3`. The PI servo still runs on the outlier.
`ptp_direct_*_20261220_164946` (49 minutes, this config loaded) still has one +71 us
sample, and the frequency on that line jumped to +75105 ppb.

Current upstream linuxptp already has a spike filter. `linuxptp-ignore-locked-outlier.patch`
does not apply to that tree (hunk 3 fails). Do not leave a half-applied `clock.c`.
On the slave board, from the `linuxptp` clone:

```bash
git checkout -- clock.c
rm -f clock.c.rej
```

Add these four lines to `/etc/ptp4l-slave.conf` under `[global]`:

```
popcorn_spike_filter                    1
popcorn_spike_gate                      10
popcorn_min_jitter                      20
popcorn_max_consecutive_spike_rejects   3
```

A locked offset that jumps by more than `10 * max(jitter, 20 ns)` inside two sync
intervals is skipped. Normal samples here are within about ±20 ns, so they pass.
One 71 us sample is skipped. Three in a row are accepted, so a real step still
tracks. Then build and install that `ptp4l` only:

```bash
make
sudo cp "$(which ptp4l)" /usr/sbin/ptp4l.distro
sudo cp ptp4l /usr/sbin/ptp4l
```

A skipped sample prints `popcorn filter: spike suppressed`. The frequency on the
following offset line stays near +3700 ppb.

```bash
sudo tee /etc/ptp4l-slave.conf >/dev/null << 'EOF'
[global]
domainNumber              19
slaveOnly                 1
time_stamping             hardware
network_transport         UDPv4
delay_mechanism           E2E
servo_offset_threshold    500
servo_num_offset_values   5
[eth0]
EOF

sudo pkill ptp4l; sudo pkill phc2sys
sudo systemctl stop chronyd
sudo ptp4l -f /etc/ptp4l-slave.conf -m -i eth0
```

If ptp4l exits immediately complaining about `servo_offset_threshold`, that linuxptp is
too old for the option. Paste that error. Do not set `step_threshold`. A step on a 73 us
sample would move the clock on purpose.

The sync tool does not read this file unless you pass it through:

```bash
cd ~/adi_hdl_ptp/ZCU102-PTP
sudo python3 ptp_gpio_sync_tool.py --iface eth0 --domain 19 --prefix ptp_direct --echo \
  -- -f /etc/ptp4l-slave.conf
```

What "better" looks like: offsets stay within a few tens of nanoseconds across a jump that
used to reach 73 us. phc2sys jumps in the same run (tens of microseconds) were it following
that kick, so they should shrink with it. One ignored sample in 700 is still not a measured
1-in-1e6. At 1 Hz, a million samples is about 12 days. Raise confidence with a long run
after the gate, not with a faster Sync rate. A faster rate still feeds the one bad sample
into the servo.

## 6. Putting eth0 back on the lab network

On each board, point the same connection back at DHCP (or at its old static address)
and bring it up:

```bash
CON=$(nmcli -g GENERAL.CONNECTION device show eth0)
sudo nmcli connection modify "$CON" ipv4.method auto ipv4.gateway "" ipv4.never-default no
sudo nmcli connection up "$CON"
```

Stop the master with Ctrl-C in its ptp4l terminal.
