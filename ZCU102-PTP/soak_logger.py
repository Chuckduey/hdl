#!/usr/bin/env python3
"""Long-run health logger for the ZCU102 10G / PTP design.

One line is appended (and fsync'ed, so it survives a crash/power cut) to the log file every
--interval seconds.  After a crash, the LAST lines show what changed just before it.

    sudo python3 soak_logger.py                         # logs to ~/soak.log every 30 s
    sudo python3 soak_logger.py --log /root/soak.log --interval 10

Run it under systemd or tmux/screen (see REBUILD_GUIDE_PTP.md, Part G).  It only reads status
registers / sysfs (plus the harmless "snapshot timers" write) and never pops the timestamp FIFOs.

Each line:  time  uptime  eth0 state/carrier/carrier_changes  rx/tx packets, errors, drops
            RX-ts-FIFO RDFO (words)  TX-ts-FIFO RDFO  PTP timers (sys / tx / rx offset in ns)
            MemAvailable  load  max temperature  kernel-problem counters from dmesg
"""
import argparse
import glob
import mmap
import os
import re
import subprocess
import time

RX_FIFO = 0x84B30000
TX_FIFO = 0x84B20000
PTP = 0x84B10000

BAD_PATTERNS = re.compile(
    r"(Oops|Call trace|BUG:|soft lockup|hard LOCKUP|rcu.*stall|external abort|SError|"
    r"Internal error|Unable to handle|segfault|Out of memory|oom-kill|"
    r"bad RX timestamp|incomplete RX timestamp|Mismatching 2-step tag|TX Timestamp FIFO is empty)",
    re.I)


class Regs:
    """32-bit register window.  memoryview('I') gives ONE access per read; slicing the mmap
    (m[o:o+4]) can become two loads on aarch64 and would pop FIFOs."""

    def __init__(self, base):
        fd = os.open("/dev/mem", os.O_RDWR | os.O_SYNC)
        self.m = mmap.mmap(fd, 0x1000, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE, offset=base)
        self.w = memoryview(self.m).cast("I")

    def rd(self, o):
        return self.w[o >> 2]

    def wr(self, o, v):
        self.w[o >> 2] = v


def read_file(path, default="?"):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return default


def ptp_time(r, ns_off, s0_off, s1_off):
    return ((r.rd(s1_off) << 32) | r.rd(s0_off)) * 10**9 + r.rd(ns_off)


def max_temp_c():
    best = None
    for p in glob.glob("/sys/class/hwmon/hwmon*/temp*_input") + \
            glob.glob("/sys/class/thermal/thermal_zone*/temp"):
        try:
            v = int(read_file(p, "0"))
        except ValueError:
            continue
        v = v / 1000.0 if abs(v) > 1000 else float(v)
        best = v if best is None else max(best, v)
    return best


def mem_available_mb():
    for line in read_file("/proc/meminfo", "").splitlines():
        if line.startswith("MemAvailable:"):
            return int(line.split()[1]) // 1024
    return -1


def dmesg_problem_count():
    try:
        out = subprocess.run(["dmesg"], capture_output=True, text=True, timeout=10).stdout
    except Exception:
        return -1, ""
    hits = [ln for ln in out.splitlines() if BAD_PATTERNS.search(ln)]
    return len(hits), (hits[-1][:160] if hits else "")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--log", default=os.path.expanduser("~/soak.log"))
    ap.add_argument("--interval", type=float, default=30.0)
    ap.add_argument("--if", dest="ifname", default="eth0")
    a = ap.parse_args()

    rxf, txf, ptp = Regs(RX_FIFO), Regs(TX_FIFO), Regs(PTP)
    st = "/sys/class/net/%s/" % a.ifname
    last_hits = 0
    with open(a.log, "a", buffering=1) as log:
        log.write("# start %s  interface=%s interval=%.0fs\n" %
                  (time.strftime("%F %T"), a.ifname, a.interval))
        log.flush()
        os.fsync(log.fileno())
        while True:
            ptp.wr(0x004, 1)  # snapshot all timers
            sys_ns = ptp_time(ptp, 0x108, 0x100, 0x104)
            tx_ns = ptp_time(ptp, 0x214, 0x218, 0x21C)
            rx_ns = ptp_time(ptp, 0x234, 0x238, 0x23C)
            hits, last = dmesg_problem_count()
            s = lambda n: read_file(st + "statistics/" + n)
            line = ("%s up=%.0fs %s carrier=%s chg=%s rx=%s tx=%s rxerr=%s txerr=%s rxdrop=%s "
                    "rxFIFO=%d txFIFO=%d tx-sys=%+dns rx-sys=%+dns mem=%dMB load=%s temp=%s "
                    "dmesg_bad=%d" % (
                        time.strftime("%F %T"), float(read_file("/proc/uptime", "0").split()[0]),
                        read_file(st + "operstate"), read_file(st + "carrier"),
                        read_file(st + "carrier_changes"), s("rx_packets"), s("tx_packets"),
                        s("rx_errors"), s("tx_errors"), s("rx_dropped"),
                        rxf.rd(0x1C), txf.rd(0x1C), tx_ns - sys_ns, rx_ns - sys_ns,
                        mem_available_mb(), read_file("/proc/loadavg", "?").split()[0],
                        "%.0fC" % max_temp_c() if max_temp_c() is not None else "?", hits))
            if hits > last_hits:
                line += "  NEW: " + last
                last_hits = hits
            log.write(line + "\n")
            log.flush()
            os.fsync(log.fileno())
            time.sleep(a.interval)


if __name__ == "__main__":
    main()
