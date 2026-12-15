#!/usr/bin/env python3
"""Inspect / drain the PL AXI4-Stream FIFOs that carry the MAC timestamp records.

  sudo python3 fifo_dump.py watch            # RX-ts FIFO occupancy vs eth0 rx_packets, 1 Hz
  sudo python3 fifo_dump.py dump  [-n 20]    # pop N packets, print length + words + decoded record
  sudo python3 fifo_dump.py reset            # RDFR/SRR reset of the RX ts FIFO

Use 'dump'/'reset' with  `sudo ip link set eth0 down`  first, otherwise the axienet driver pops
records at the same time.  RX ts FIFO = 0x84B30000, TX ts FIFO = 0x84B20000.
Registers (PG080): ISR 0x00, IER 0x04, TDFV 0x0C, RDFR 0x18, RDFO 0x1C, RDFD 0x20, RLR 0x24, SRR 0x28.
Expected RX record (sfp10g_ptp_rx_glue.v): 12 bytes = {ns, sec[31:0], 0}.
"""
import argparse
import mmap
import os
import struct
import time

ISR, TDFV, RDFR, RDFO, RDFD, RLR, SRR = 0x00, 0x0C, 0x18, 0x1C, 0x20, 0x24, 0x28


class Fifo:
    def __init__(self, base):
        fd = os.open("/dev/mem", os.O_RDWR | os.O_SYNC)
        self.m = mmap.mmap(fd, 0x1000, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE, offset=base)
        # NOTE: do NOT use m[o:o+4] / struct.unpack on this mapping.  glibc's aarch64 memcpy()
        # does TWO 32-bit loads for a 4-byte copy, and every read of the FIFO data port (RDFD)
        # or length register (RLR) pops the FIFO.  A memoryview cast to 'I' is a single access.
        self.w = memoryview(self.m).cast("I")

    def rd(self, o):
        return self.w[o >> 2]

    def wr(self, o, v):
        self.w[o >> 2] = v


def stat(ifname, name):
    try:
        with open("/sys/class/net/%s/statistics/%s" % (ifname, name)) as f:
            return int(f.read())
    except OSError:
        return -1


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=("watch", "dump", "reset"))
    ap.add_argument("-n", type=int, default=20)
    ap.add_argument("--base", type=lambda x: int(x, 0), default=0x84B30000)
    ap.add_argument("--if", dest="ifname", default="eth0")
    a = ap.parse_args()
    f = Fifo(a.base)

    if a.cmd == "reset":
        f.wr(RDFR, 0xA5)
        f.wr(SRR, 0xA5)
        print("reset done: RDFO=%d ISR=0x%08x" % (f.rd(RDFO), f.rd(ISR)))
    elif a.cmd == "watch":
        prev = None
        while True:
            o, p, d, e = f.rd(RDFO), stat(a.ifname, "rx_packets"), stat(a.ifname, "rx_dropped"), \
                stat(a.ifname, "rx_errors")
            if prev:
                print("RDFO=%5d words (%+d = %+.1f rec)  rx_pkts=%d (%+d)  drop=%d err=%d  ISR=0x%08x" %
                      (o, o - prev[0], (o - prev[0]) / 3.0, p, p - prev[1], d, e, f.rd(ISR)))
            prev = (o, p)
            time.sleep(1)
    else:
        print("ISR=0x%08x RDFO=%d words" % (f.rd(ISR), f.rd(RDFO)))
        for i in range(a.n):
            occ = f.rd(RDFO)
            if occ == 0:
                print("FIFO empty")
                break
            ln = f.rd(RLR) & 0x7FFFFFFF
            words = [f.rd(RDFD) for _ in range(ln // 4)]
            dec = ""
            if len(words) == 3:
                dec = "  -> ns=%d sec=%d pad=0x%x" % tuple(words)
            print("pkt %2d: RDFO=%d len=%d bytes  words=%s%s" %
                  (i, occ, ln, " ".join("%08x" % w for w in words), dec))
        print("ISR=0x%08x RDFO=%d words" % (f.rd(ISR), f.rd(RDFO)))


if __name__ == "__main__":
    main()
