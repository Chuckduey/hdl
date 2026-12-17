#!/usr/bin/env python3
"""Dump the PL IEEE-1588 timer/syncer registers (system timer and the TX/RX *port*
timers that feed the Ethernet MAC) and measure how fast each one runs.

  sudo python3 ptp_regs.py            # 3 samples, 5 s apart
  sudo python3 ptp_regs.py --n 5 --interval 3

Do NOT run ptp4l / phc2sys at the same time. Register map (ptp_xilinx.c):
  0x004 snapshot   0x100/0x104/0x108 system sec0/sec1/ns
  0x214/0x218/0x21C TX port ns/sec0/sec1      0x234/0x238/0x23C RX port ns/sec0/sec1
  0x130/0x134 system period   0x208/0x20C TX port period   0x228/0x22C RX port period
"""
import argparse
import mmap
import os
import struct
import time

BASE = 0x84B10000


class Regs:
    def __init__(self, base):
        self.fd = os.open("/dev/mem", os.O_RDWR | os.O_SYNC)
        self.m = mmap.mmap(self.fd, 0x1000, mmap.MAP_SHARED,
                           mmap.PROT_READ | mmap.PROT_WRITE, offset=base)
        # single 32-bit accesses (a bytes slice of 4 can become two loads on aarch64)
        self.w = memoryview(self.m).cast("I")

    def rd(self, off):
        return self.w[off >> 2]

    def wr(self, off, val):
        self.w[off >> 2] = val


def snapshot(r):
    r.wr(0x004, 1)
    t = time.monotonic()
    out = {}
    out["sys"] = (r.rd(0x108), r.rd(0x104), r.rd(0x100))
    out["tx"] = (r.rd(0x214), r.rd(0x21C), r.rd(0x218))
    out["rx"] = (r.rd(0x234), r.rd(0x23C), r.rd(0x238))
    return t, out


def secs(v):
    ns, s1, s0 = v
    return ((s1 << 32) | s0) + ns * 1e-9


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--n", type=int, default=3)
    ap.add_argument("--interval", type=float, default=5.0)
    ap.add_argument("--base", type=lambda x: int(x, 0), default=BASE)
    ap.add_argument("--port-period-ns", type=float, default=None,
                    help="live-write TX/RX port timer period (Q16.48 ns), e.g. 6.4 for a "
                         "156.25 MHz MAC clock; then run 'sudo phc_ctl /dev/ptp0 set' to reload")
    ap.add_argument("--config", type=lambda x: int(x, 0), default=None,
                    help="live-write config reg 0x000 (driver sets 0x00010001; try 0x00010011 "
                         "= + AUTO_REF bit4) then run 'sudo phc_ctl /dev/ptp0 set'")
    ap.add_argument("--sys-ppm", type=float, default=None,
                    help="live-write the SYSTEM timer period at 0x034/0x038 as 4 ns * (1+ppm/1e6) "
                         "(e.g. 100); the 'sys ran x1.0001' line then shows whether that register "
                         "really steers the clock. Use 0 to restore 4 ns. Do not run ptp4l meanwhile")
    a = ap.parse_args()
    r = Regs(a.base)

    if a.sys_ppm is not None:
        v = int(round(4.0 * (1.0 + a.sys_ppm * 1e-6) * (1 << 48)))
        print("writing system period (0x034/0x038) = 0x%016x" % v)
        r.wr(0x034, v & 0xFFFFFFFF)
        r.wr(0x038, v >> 32)

    if a.config is not None:
        print("config 0x000 <- 0x%08x (was 0x%08x)" % (a.config, r.rd(0x000)))
        r.wr(0x000, a.config)

    if a.port_period_ns is not None:
        v = int(round(a.port_period_ns * (1 << 48)))
        lo, hi = v & 0xFFFFFFFF, v >> 32
        print("writing port period 0x%016x" % v)
        for o_lo, o_hi in ((0x208, 0x20C), (0x228, 0x22C)):
            r.wr(o_lo, lo)
            r.wr(o_hi, hi)

    print("config 0x000      = 0x%08x" % r.rd(0x000))
    for name, lo, hi in (("system period", 0x130, 0x134), ("TX port period", 0x208, 0x20C),
                         ("RX port period", 0x228, 0x22C), ("system period (v3)", 0x034, 0x038)):
        v = (r.rd(hi) << 32) | r.rd(lo)
        print("%-18s = 0x%016x  (= %.6f ns if Q16.48)" % (name, v, v / float(1 << 48)))

    prev = None
    for i in range(a.n):
        t, s = snapshot(r)
        print("\nsample %d" % i)
        for k in ("sys", "tx", "rx"):
            ns, s1, s0 = s[k]
            print("  %-3s sec=0x%04x_%08x (%d)  ns=%d (0x%08x)" % (k, s1, s0, (s1 << 32) | s0, ns, ns))
        if prev:
            dt = t - prev[0]
            line = ["  elapsed %.3f s (CLOCK_MONOTONIC)" % dt]
            for k in ("sys", "tx", "rx"):
                d = secs(s[k]) - secs(prev[1][k])
                line.append("%s ran %.6f s (x%.6f)" % (k, d, d / dt))
            print("\n".join([line[0], "  " + "   ".join(line[1:])]))
        prev = (t, s)
        if i != a.n - 1:
            time.sleep(a.interval)

    s_t = secs(prev[1]["sys"])
    print("\nport - system:  TX %+.9f s   RX %+.9f s" % (secs(prev[1]["tx"]) - s_t,
                                                        secs(prev[1]["rx"]) - s_t))


if __name__ == "__main__":
    main()
