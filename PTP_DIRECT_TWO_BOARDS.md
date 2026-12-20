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
cd ~/adi_hdl_ptp/ZCU102-PTP
sudo python3 ptp_gpio_sync_tool.py --iface eth0 --domain 19 --prefix ptp_direct
```

What to compare with the switch runs (robust sigma about 18 ns, path delay about 7280 ns):

* Path delay should fall from about 7.3 us to well under 1 us. A direct 10G link has
  only the two MACs and the cable.
* Offset robust sigma is the number this test exists to measure. The switch was the
  previous floor.
* The first pulse may skip several seconds. That is ptp4l stepping the clock at
  startup, the same as on the switch runs. Judge the run after the step.

Ctrl-C writes the CSVs and the PNG. The prefix keeps them separate from the switch runs.

## 5. Putting eth0 back on the lab network

On each board, point the same connection back at DHCP (or at its old static address)
and bring it up:

```bash
CON=$(nmcli -g GENERAL.CONNECTION device show eth0)
sudo nmcli connection modify "$CON" ipv4.method auto ipv4.gateway "" ipv4.never-default no
sudo nmcli connection up "$CON"
```

Stop the master with Ctrl-C in its ptp4l terminal.
