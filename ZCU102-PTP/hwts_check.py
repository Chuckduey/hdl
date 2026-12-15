#!/usr/bin/env python3
"""Compare hardware RX/TX packet timestamps with the PHC time.

Run this INSTEAD of ptp4l (it configures hardware time stamping on the NIC).

  # RX: wait for UDP packets on a port, print hw timestamp vs PHC time
  sudo python3 hwts_check.py --iface eth0 rx --port 9999
  #   then, from another machine:   echo hi | nc -u -w1 <board-ip> 9999    (repeat a few times)

  # TX: send UDP packets, print the TX hw timestamp vs PHC time
  sudo python3 hwts_check.py --iface eth0 tx 192.168.10.1

Output columns (seconds):
  hw      raw hardware timestamp the NIC/driver delivered
  phc     PHC time read just after the packet was received / sent
  phc-hw  should be small and positive (microseconds to a few ms)
"""
import argparse
import ctypes
import fcntl
import os
import re
import socket
import struct
import subprocess
import sys
import time

SIOCSHWTSTAMP = 0x89B0
SO_TIMESTAMPING = 37
SCM_TIMESTAMPING = SO_TIMESTAMPING
SOF_TIMESTAMPING_TX_HARDWARE = 1 << 0
SOF_TIMESTAMPING_RX_HARDWARE = 1 << 2
SOF_TIMESTAMPING_RAW_HARDWARE = 1 << 6
HWTSTAMP_TX_ON = 1
HWTSTAMP_FILTER_ALL = 1


def phc_for(iface):
    out = subprocess.run(["ethtool", "-T", iface], capture_output=True, text=True,
                         env=dict(os.environ, LC_ALL="C")).stdout
    m = re.search(r"PTP Hardware Clock:\s*(\d+)", out)
    if not m:
        sys.exit(f"no PHC reported by 'ethtool -T {iface}'")
    return f"/dev/ptp{m.group(1)}"


def open_phc(path):
    fd = os.open(path, os.O_RDWR)
    return fd, ((~fd) << 3) | 3          # dynamic POSIX clock id


def enable_hwtstamp(sock, iface):
    cfg = ctypes.create_string_buffer(struct.pack("iii", 0, HWTSTAMP_TX_ON,
                                                  HWTSTAMP_FILTER_ALL))
    ifr = struct.pack("16sP", iface.encode(), ctypes.addressof(cfg))
    fcntl.ioctl(sock.fileno(), SIOCSHWTSTAMP, ifr)
    # also ask for the kernel's software RX stamp (taken when the frame enters the
    # network stack, i.e. no application/scheduling delay): shown as "sw-hw"
    flags = (SOF_TIMESTAMPING_TX_HARDWARE | SOF_TIMESTAMPING_RX_HARDWARE |
             SOF_TIMESTAMPING_RAW_HARDWARE | (1 << 3) | (1 << 4))
    sock.setsockopt(socket.SOL_SOCKET, SO_TIMESTAMPING, flags)


def hw_stamp(ancdata):
    for level, typ, data in ancdata:
        if level == socket.SOL_SOCKET and typ == SCM_TIMESTAMPING:
            v = struct.unpack("6q", data[:48])   # sw, hw-sys (deprecated), hw-raw
            hw_stamp.last_sw = v[0] + v[1] * 1e-9 if v[0] else None
            return v[4], v[5]
    return None


hw_stamp.last_sw = None


def show(tag, hw, phc, rt):
    if hw is None:
        print(f"{tag}: no hardware timestamp delivered")
        return
    hws = hw[0] + hw[1] * 1e-9
    sw = hw_stamp.last_sw
    swtxt = f"  sw-hw={sw - hws:+.6f}" if sw else ""
    print(f"{tag}: hw={hw[0]}.{hw[1]:09d}  phc={phc:.9f}  phc-hw={phc - hws:+.9f}  "
          f"(realtime-hw={rt - hws:+.6f}){swtxt}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--iface", default="eth0")
    sub = ap.add_subparsers(dest="mode", required=True)
    r = sub.add_parser("rx")
    r.add_argument("--port", type=int, default=9999)
    t = sub.add_parser("tx")
    t.add_argument("dest")
    t.add_argument("--port", type=int, default=9)
    t.add_argument("--count", type=int, default=10)
    args = ap.parse_args()

    phc_path = phc_for(args.iface)
    fd, clk = open_phc(phc_path)
    print(f"using {phc_path} for {args.iface}")

    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    enable_hwtstamp(s, args.iface)

    if args.mode == "rx":
        s.bind(("", args.port))
        print(f"waiting for UDP on port {args.port} ...")
        while True:
            _, anc, _, addr = s.recvmsg(2048, 1024)
            phc = time.clock_gettime(clk)
            rt = time.time()
            show(f"rx from {addr[0]}", hw_stamp(anc), phc, rt)
    else:
        for i in range(args.count):
            before = time.clock_gettime(clk)
            s.sendto(b"hwts-check %d" % i, (args.dest, args.port))
            got = None
            for _ in range(40):
                try:
                    _, anc, _, _ = s.recvmsg(2048, 1024, socket.MSG_ERRQUEUE)
                    got = hw_stamp(anc)
                    break
                except BlockingIOError:
                    time.sleep(0.05)
                except OSError:
                    time.sleep(0.05)
            after = time.clock_gettime(clk)
            if got is None:
                print(f"tx #{i}: no TX hardware timestamp returned in 2 s")
            else:
                hws = got[0] + got[1] * 1e-9
                print(f"tx #{i}: hw={got[0]}.{got[1]:09d}  phc_before={before:.9f}  "
                      f"phc_after={after:.9f}  hw-before={hws - before:+.9f}  "
                      f"after-hw={after - hws:+.9f}")
            time.sleep(0.3)


if __name__ == "__main__":
    main()
