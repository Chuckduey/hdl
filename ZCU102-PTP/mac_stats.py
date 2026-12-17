#!/usr/bin/env python3
"""Read the 10G/25G Ethernet MAC statistics counters (PG210) at the PL base address.

Purpose: find out what kind of frame makes the MAC timestamp a frame that never
reaches the DMA ("RX timestamp FIFO resync" in dmesg).  Every interval the script
writes TICK_REG (this latches the counters and clears the accumulators), so each line
is the number of events in that interval.  It also prints how many frames the Linux
driver delivered in the same interval (rx_packets), so you can see

      mac_total - driver_rx   =  frames the MAC saw but the DMA/driver never delivered

and which MAC counter (bad FCS, pause, runt, ...) matches that difference.

  sudo python3 mac_stats.py                    # every 10 s, until Ctrl-C
  sudo python3 mac_stats.py --interval 30 --n 20
  sudo python3 mac_stats.py --all              # also show counters that are zero

Only counters that are non-zero in an interval are printed (unless --all).
The  resync=  column is the number of "RX timestamp FIFO resync" kernel messages in the
interval.  Use a LONG interval (60 s or more): mac-drv has +-1 of timing noise per
interval, so only a sum over many intervals is meaningful.  If the sum of mac-drv is
about equal to the sum of resync, the leaked records are frames lost after the MAC.
"""
import argparse
import mmap
import os
import re
import subprocess
import time

BASE = 0x84B00000
TICK_REG = 0x0020

# name -> LSB offset (MSB is +4, 48-bit counters)
COUNTERS = [
    ("rx_total_packets",   0x0808),
    ("rx_total_good_pkts", 0x0810),
    ("rx_total_bytes",     0x0818),
    ("rx_bad_fcs",         0x08C0),
    ("rx_packet_bad_fcs",  0x08C8),
    ("rx_stomped_fcs",     0x08D0),
    ("rx_pause",           0x08F8),
    ("rx_user_pause",      0x0900),
    ("rx_undersize",       0x0898),
    ("rx_fragment",        0x08A0),
    ("rx_oversize",        0x08A8),
    ("rx_toolong",         0x08B0),
    ("rx_jabber",          0x08B8),
    ("rx_packet_small",    0x0890),
    ("rx_packet_large",    0x0888),
    ("rx_inrangeerr",      0x0908),
    ("rx_truncated",       0x0910),
    ("rx_framing_err",     0x0648),
    ("rx_bad_code",        0x0660),
    ("rx_unicast",         0x08D8),
    ("rx_multicast",       0x08E0),
    ("rx_broadcast",       0x08E8),
]


def drv(ifname, name):
    try:
        with open("/sys/class/net/%s/statistics/%s" % (ifname, name)) as f:
            return int(f.read())
    except OSError:
        return 0


def uptime():
    with open("/proc/uptime") as f:
        return float(f.read().split()[0])


def resyncs(since):
    """'RX timestamp FIFO resync' kernel messages newer than 'since' (uptime seconds).

    Counting only NEW lines (by their [timestamp]) keeps this correct when the kernel
    ring buffer is full and old lines are being overwritten (a plain line count then
    stays constant or even shrinks)."""
    try:
        out = subprocess.run(["dmesg"], capture_output=True, text=True).stdout
    except OSError:
        return 0
    n = 0
    for m in re.finditer(r"^\[\s*([0-9.]+)\].*RX timestamp FIFO resync", out, re.M):
        if float(m.group(1)) > since:
            n += 1
    return n


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--interval", type=float, default=10.0)
    ap.add_argument("--n", type=int, default=0, help="number of samples (0 = forever)")
    ap.add_argument("--base", type=lambda x: int(x, 0), default=BASE)
    ap.add_argument("--if", dest="ifname", default="eth0")
    ap.add_argument("--all", action="store_true")
    a = ap.parse_args()

    fd = os.open("/dev/mem", os.O_RDWR | os.O_SYNC)
    mm = mmap.mmap(fd, 0x10000, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE,
                   offset=a.base)
    w = memoryview(mm).cast("I")          # single 32-bit accesses (see fifo_dump.py)

    def rd(o):
        return w[o // 4]

    def rd48(o):
        return rd(o) | ((rd(o + 4) & 0xFFFF) << 32)

    def tick():
        w[TICK_REG // 4] = 1

    tick()                                # discard everything before we started
    last_rx = drv(a.ifname, "rx_packets")
    last_dropped = drv(a.ifname, "rx_dropped")
    up0 = uptime()
    last_resync = 0
    t_last = time.time()
    k = 0
    while a.n == 0 or k < a.n:
        time.sleep(a.interval)
        tick()
        now = time.time()
        vals = {name: rd48(off) for name, off in COUNTERS}
        rx = drv(a.ifname, "rx_packets")
        dr = drv(a.ifname, "rx_dropped")
        drv_rx = rx - last_rx
        diff = vals["rx_total_packets"] - drv_rx
        parts = ["%s=%d" % (n, v) for n, v in vals.items()
                 if n != "rx_total_packets" and (v or a.all)]
        rs = resyncs(up0)
        print("%s  %5.1fs  mac_total=%d  driver_rx=%d  mac-drv=%+d  resync=%+d  "
              "drv_rx_dropped=%+d  | %s" % (
                  time.strftime("%H:%M:%S"), now - t_last, vals["rx_total_packets"], drv_rx,
                  diff, rs - last_resync, dr - last_dropped, " ".join(parts)), flush=True)
        last_rx, last_dropped, last_resync, t_last = rx, dr, rs, now
        k += 1


if __name__ == "__main__":
    main()
