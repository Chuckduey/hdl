#!/usr/bin/env python3
"""Arm the PL pulse scheduler (DS38 and J55 pin 1) from PTP time.

The FPGA compares the timer-syncer time and drives both pins. This program
only writes the schedule. It does not toggle a GPIO.

System 2, the server, first:

    sudo python3 ptp_hw_pulse.py --role server

System 1, the client, after the server has reached MASTER:

    sudo systemctl stop chronyd
    sudo python3 ptp_hw_pulse.py --role client

Ctrl-C drops the pulse enable, so DS38 returns to the software GPIO, and
stops the ptp4l this program started.

The block is at 0x84B40000. Register 0x20 must read 0x50545031. Any other
value means the running bitstream does not contain the scheduler.
"""
import argparse
import ctypes
import mmap
import os
import pty
import re
import signal
import subprocess
import sys
import threading
import time

BASE = 0x84B40000
ID_VALUE = 0x50545031
NS_PER_SEC = 1_000_000_000

CTRL, SEC_LO, SEC_HI, START_NS, PERIOD, COUNT, WIDTH, STATUS, IDREG = (
    0x00, 0x04, 0x08, 0x0C, 0x10, 0x14, 0x18, 0x1C, 0x20)
ARM, ABORT, OUT_EN = 1 << 0, 1 << 1, 1 << 2
ST_ARMED, ST_PAST, ST_STEP, ST_PARAM, ST_CONT, ST_BUSY = (
    1 << 0, 1 << 1, 1 << 2, 1 << 4, 1 << 5, 1 << 6)

LINE_RE = re.compile(
    r"master offset\s+(?P<offset>[+-]?\d+)\s+s(?P<state>\d)\s+")
MASTER_RE = re.compile(r"to MASTER\b|grand master", re.I)

CLOCKFD = 3


def fd_to_clockid(fd):
    return (~fd << 3) | CLOCKFD


class Timespec(ctypes.Structure):
    _fields_ = [("tv_sec", ctypes.c_long), ("tv_nsec", ctypes.c_long)]


class Regs:
    def __init__(self, base):
        self.fd = os.open("/dev/mem", os.O_RDWR | os.O_SYNC)
        self.m = mmap.mmap(self.fd, 0x1000, mmap.MAP_SHARED,
                           mmap.PROT_READ | mmap.PROT_WRITE, offset=base)
        # One 32-bit access per index. A 4-byte slice can split into two loads.
        self.w = memoryview(self.m).cast("I")

    def rd(self, off):
        return self.w[off >> 2]

    def wr(self, off, val):
        self.w[off >> 2] = val & 0xFFFFFFFF


def phc_time(ptp_dev):
    fd = os.open(ptp_dev, os.O_RDWR)
    try:
        ts = Timespec()
        libc = ctypes.CDLL("libc.so.6", use_errno=True)
        if libc.clock_gettime(fd_to_clockid(fd), ctypes.byref(ts)) != 0:
            err = ctypes.get_errno()
            raise OSError(err, "clock_gettime(%s)" % ptp_dev)
        return ts.tv_sec, ts.tv_nsec
    finally:
        os.close(fd)


def next_second(ptp_dev, lead):
    sec, nsec = phc_time(ptp_dev)
    start = sec + lead
    if nsec > 200_000_000:
        start += 1
    return start


class Sched:
    def __init__(self, base):
        self.r = Regs(base)
        ident = self.r.rd(IDREG)
        if ident != ID_VALUE:
            raise SystemExit(
                "scheduler ID is 0x%08x, expected 0x%08x. "
                "The running BOOT.BIN does not contain the pulse scheduler."
                % (ident, ID_VALUE))

    def wait_idle(self, timeout=2.0):
        deadline = time.monotonic() + timeout
        st = self.r.rd(STATUS)
        while st & ST_BUSY:
            if time.monotonic() > deadline:
                raise TimeoutError("scheduler stayed busy (status 0x%08x)" % st)
            time.sleep(0.001)
            st = self.r.rd(STATUS)
        return st

    def disarm(self):
        self.wait_idle()
        self.r.wr(CTRL, ABORT)

    def arm(self, sec, period_ns, count, width_ns):
        if count < 0 or count > 65535:
            raise SystemExit("count must be 0 (continuous) or 1..65535")
        if not (1 <= period_ns <= NS_PER_SEC):
            raise SystemExit("period must be 1..1000000000 ns")
        if not (1 <= width_ns < period_ns):
            raise SystemExit("width must be shorter than the period")
        self.wait_idle()
        self.r.wr(SEC_LO, sec & 0xFFFFFFFF)
        self.r.wr(SEC_HI, (sec >> 32) & 0xFFFF)
        self.r.wr(START_NS, 0)
        self.r.wr(PERIOD, period_ns)
        self.r.wr(COUNT, count)
        self.r.wr(WIDTH, width_ns)
        self.r.wr(CTRL, OUT_EN | ARM)
        self.wait_idle()
        # The command bit clears before the status snapshot crosses back.
        time.sleep(0.02)
        return self.r.rd(STATUS)


def start_ptp4l(conf, iface):
    master, slave = pty.openpty()
    proc = subprocess.Popen(
        ["ptp4l", "-f", conf, "-m", "-i", iface],
        stdout=slave, stderr=slave, preexec_fn=os.setsid)
    os.close(slave)
    return proc, master


def watch(proc, fd, role, ready, stop):
    buf = b""
    locked = 0
    try:
        while not stop.is_set():
            try:
                chunk = os.read(fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            buf += chunk
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                text = line.decode("utf-8", "replace")
                print(text, flush=True)
                if role == "server" and MASTER_RE.search(text):
                    ready.set()
                elif role == "client":
                    m = LINE_RE.search(text)
                    if m and int(m.group("state")) >= 2 and abs(int(m.group("offset"))) < 5000:
                        locked += 1
                        if locked >= 3:
                            ready.set()
                    else:
                        locked = 0
    finally:
        os.close(fd)
        if proc.poll() is not None and not ready.is_set():
            ready.set()


def default_conf(role):
    if role == "server":
        names = ("/etc/ptp4l-server.conf", "/etc/ptp4l-master.conf")
    else:
        names = ("/etc/ptp4l-client.conf", "/etc/ptp4l-slave.conf")
    for path in names:
        if os.path.isfile(path):
            return path
    return names[0]


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--role", choices=("server", "client", "gm"), required=True,
                    help="server is System 2; gm is the same role")
    ap.add_argument("--iface", default="eth0")
    ap.add_argument("--ptp", default="/dev/ptp0")
    ap.add_argument("--conf", default=None,
                    help="ptp4l config (default /etc/ptp4l-server.conf or -client.conf)")
    ap.add_argument("--base", type=lambda s: int(s, 0), default=BASE)
    ap.add_argument("--period-ns", type=int, default=NS_PER_SEC)
    ap.add_argument("--width-ns", type=int, default=10_000_000,
                    help="pulse high time (default 10 ms, visible on DS38)")
    ap.add_argument("--count", type=int, default=0,
                    help="0 = every period until Ctrl-C")
    ap.add_argument("--lead", type=int, default=2,
                    help="whole seconds from now until the first edge")
    ap.add_argument("--no-ptp4l", action="store_true",
                    help="ptp4l is already running; only arm the scheduler")
    args = ap.parse_args()
    if os.geteuid() != 0:
        raise SystemExit("Run with sudo (needs /dev/mem and ptp4l).")

    if args.role == "gm":
        args.role = "server"
    conf = args.conf or default_conf(args.role)
    text = open(conf).read() if os.path.isfile(conf) else ""
    if "slaveOnly" in text or "masterOnly" in text:
        print("config %s still has slaveOnly or masterOnly; ptp4l will warn. "
              "Use clientOnly and serverOnly." % conf, flush=True)
    sched = Sched(args.base)
    stop = threading.Event()
    ready = threading.Event()
    proc = None

    def shutdown(*_):
        stop.set()
        ready.set()

    signal.signal(signal.SIGINT, shutdown)
    signal.signal(signal.SIGTERM, shutdown)

    if not args.no_ptp4l:
        if not os.path.isfile(conf):
            raise SystemExit("missing %s" % conf)
        proc, fd = start_ptp4l(conf, args.iface)
        threading.Thread(target=watch, args=(proc, fd, args.role, ready, stop),
                         daemon=True).start()
        print("waiting for %s ..." % ("server" if args.role == "server" else "servo lock"),
              flush=True)
        while not ready.wait(0.5):
            if proc.poll() is not None:
                raise SystemExit("ptp4l exited (%s)" % proc.returncode)
        if stop.is_set():
            pass
        elif proc.poll() is not None:
            raise SystemExit("ptp4l exited before the clock was ready (%s)" % proc.returncode)

    try:
        while not stop.is_set():
            start = next_second(args.ptp, args.lead)
            st = sched.arm(start, args.period_ns, args.count, args.width_ns)
            if st & ST_PARAM:
                raise SystemExit("scheduler rejected the parameters (status 0x%08x)" % st)
            if st & ST_PAST:
                print("start %d was already past, trying again" % start, flush=True)
                continue
            if not (st & (ST_ARMED | ST_CONT)):
                raise SystemExit("scheduler did not arm (status 0x%08x)" % st)
            print("armed at PTP second %d, period %d ns, width %d ns, count %d"
                  % (start, args.period_ns, args.width_ns, args.count), flush=True)
            print("DS38 and J55 pin 1. Ctrl-C to stop.", flush=True)
            stepped = False
            while not stop.is_set():
                time.sleep(1.0)
                if stop.is_set():
                    break
                st = sched.r.rd(STATUS)
                if st & ST_STEP:
                    print("PTP time stepped, re-arming", flush=True)
                    stepped = True
                    break
                if args.count and not (st & ST_ARMED) and not (st & (1 << 3)):
                    print("burst finished (status 0x%08x)" % st, flush=True)
                    stop.set()
            if not stepped:
                break
    finally:
        try:
            sched.disarm()
            print("disarmed", flush=True)
        except Exception as exc:
            print("disarm failed: %s" % exc, file=sys.stderr)
        if proc is not None and proc.poll() is None:
            os.killpg(proc.pid, signal.SIGTERM)
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGKILL)


if __name__ == "__main__":
    main()
