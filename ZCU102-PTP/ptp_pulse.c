/*
 * ptp_pulse.c - drive a ZCU102 (Zynq UltraScale+ MPSoC) GPIO edge on exact
 *               PTP time. Ported from the Raspberry Pi 500 version.
 *
 * Instead of trusting CLOCK_REALTIME to follow the PTP clock (phc2sys), this
 * program reads the NIC's PTP hardware clock (PHC, /dev/ptpN) itself a few
 * hundred microseconds before every edge, using the lowest-latency of several
 * bracketed reads, and converts the edge time into the local system clock
 * right there. The phc2sys servo, and its wander between updates, is no longer
 * in the error chain. The edge itself is a single store to the PS GPIO
 * controller's MASK_DATA register (mapped through /dev/mem) from a
 * SCHED_FIFO thread pinned to one CPU.
 *
 * Edges land on whole multiples of --period in PHC time (normally TAI), so two
 * boards locked to the same Grand Master fire together.
 *
 * Build:  gcc -O2 -Wall -o ptp_pulse ptp_pulse.c
 * Run:    sudo ./ptp_pulse --ptp /dev/ptp0 --gpio emio0 --cpu 3
 *
 * stdout, one line per edge (all integers, ns):
 *   E <sched_phc_ns> <spin_late_ns> <write_flush_ns> <meas_window_ns> <offset_change_ns> <flags> <recheck_diff_ns>
 *     sched_phc_ns     : PHC time the edge was scheduled for
 *     spin_late_ns     : how late the spin loop exited vs. the converted target
 *     write_flush_ns   : time for the GPIO store + read-back (bounds the edge)
 *     meas_window_ns   : bracket width of the PHC read used (offset uncertainty)
 *     offset_change_ns : PHC-vs-sysclk offset after the edge minus before it
 *                        (how much the conversion drifted during the lead time)
 *     flags            : 1 = clock step detected, schedule re-aligned
 *                        2 = the two pre-edge PHC reads disagreed, a third
 *                            read was taken and the median of the 3 used
 *     recheck_diff_ns  : second pre-edge PHC read minus the first
 *
 * ROBUST PHC READS: the macb driver's bracketed read can be silently off by
 * hundreds of ns (the bracket covers only part of the register sequence, so
 * a bus stall doesn't widen it). Seen on the Pi's RP1 (over PCIe); the
 * ZynqMP GEM is the same macb driver on an on-chip bus, so it is probably
 * rarer here, but check with --diag. So each read uses the MEDIAN of the samples
 * rather than the single narrowest one, and the offset is measured twice
 * (at --lead and --lead2 before the edge); if those disagree by more than
 * --tol, a third read breaks the tie. --diag N measures how often this
 * happens on your board without driving the pin.
 * Informational/diagnostic messages go to stderr.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <getopt.h>
#include <inttypes.h>
#include <linux/gpio.h>
#include <linux/ptp_clock.h>
#include <linux/version.h>

/* The "...2" ioctls and ptp_sys_offset_extended.clockid arrived in Linux 6.2.
 * PetaLinux 2022.2 is 5.15: the older ioctl samples CLOCK_REALTIME only. */
#ifndef PTP_SYS_OFFSET_PRECISE2
#define PTP_SYS_OFFSET_PRECISE2 PTP_SYS_OFFSET_PRECISE
#endif
#ifndef PTP_SYS_OFFSET_EXTENDED2
#define PTP_SYS_OFFSET_EXTENDED2 PTP_SYS_OFFSET_EXTENDED
#endif
#ifndef PTP_SYS_OFFSET2
#define PTP_SYS_OFFSET2 PTP_SYS_OFFSET
#endif
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <time.h>
#include <unistd.h>

#define NSEC 1000000000LL
#define FLAG_RESYNC 1

/* ---------------------------------------------------------------- options */
static struct {
    const char *ptp;
    int no_phc;
    const char *gpio, *chip;
    int allow_busy, no_mmio;
    int64_t period, width, lead, lead2, tol, final_spin;
    long diag;
    int cpu, prio, samples;
    long count;
    const char *sysclk;
} o = {
    .ptp = "/dev/ptp0", .gpio = "emio0",
    .period = NSEC, .width = 1000000, .lead = 300000, .lead2 = 60000, .tol = 40,
    .final_spin = 15000, .diag = 0,
    .cpu = 3, .prio = 80, .samples = 9, .count = 0, .sysclk = "auto",
};

static volatile sig_atomic_t stop;
static void on_signal(int sig) { (void)sig; stop = 1; }

/* ------------------------------------------- ZynqMP PS GPIO controller
 *
 * The PS GPIO block (Linux driver gpio-zynq, chip label "zynqmp_gpio",
 * 174 lines) sits at 0xFF0A0000. Linux line offsets map to banks:
 *   bank 0: MIO  0-25   (offsets   0-25)
 *   bank 1: MIO 26-51   (offsets  26-51)
 *   bank 2: MIO 52-77   (offsets  52-77)
 *   bank 3: EMIO  0-31  (offsets  78-109)   <- PL side, routed by the bitstream
 *   bank 4: EMIO 32-63  (offsets 110-141)
 *   bank 5: EMIO 64-95  (offsets 142-173)
 * MASK_DATA_n_{LSW,MSW} take [31:16] = mask (0 = change this pin) and
 * [15:0] = data, so one 32-bit store changes exactly one pin with no
 * read-modify-write. That store is the edge.
 *
 * The line is first claimed through the GPIO character device. That makes
 * the kernel set it to output, stops anyone else taking it, and, importantly,
 * holds a runtime-PM reference so the controller's clock stays on (touching
 * the registers of a clock-gated controller can hang the bus).
 */
#define ZGPIO_BASE 0xFF0A0000UL
#define ZGPIO_LEN  0x1000
#define ZG_MASK_DATA(b, hi) (0x000 + 8 * (b) + 4 * (hi))
#define ZG_DATA_RO(b)       (0x060 + 4 * (b))
#define ZG_DIRM(b)          (0x204 + 0x40 * (b))
#define ZG_OEN(b)           (0x208 + 0x40 * (b))
#define ZG_NLINES 174
static const int zg_bank_min[6] = { 0, 26, 52, 78, 110, 142 };

static volatile uint32_t *gm;            /* NULL = chardev ioctl backend */
static uint32_t w_high, w_low, w_noop, off_md, off_ro;
static int zg_bank, zg_bit;
static uint32_t saved_dirm, saved_oen;
static int restore_dir;                  /* we set direction ourselves (--allow-busy) */
static int line_fd = -1;                 /* chardev line request */
static int line_offset = -1;
#define REG(off) gm[(off) / 4]

/* "mio23" -> 23, "emio0" -> 78, "78" -> 78 */
static int parse_line(const char *s)
{
    char *end;
    long v;
    if (!strncasecmp(s, "emio", 4)) {
        v = strtol(s + 4, &end, 10);
        return (*end || v < 0 || v > 95) ? -1 : 78 + (int)v;
    }
    if (!strncasecmp(s, "mio", 3)) {
        v = strtol(s + 3, &end, 10);
        return (*end || v < 0 || v > 77) ? -1 : (int)v;
    }
    v = strtol(s, &end, 10);
    return (*end || v < 0) ? -1 : (int)v;
}

/* Open --chip (path or label), or the first chip labelled zynqmp_gpio. */
static int open_chip(char *label, size_t llen, unsigned *nlines)
{
    char path[64];
    for (int i = 0; i < 64; i++) {
        const char *try = path;
        if (o.chip && o.chip[0] == '/') {
            if (i) break;
            try = o.chip;
        } else {
            snprintf(path, sizeof path, "/dev/gpiochip%d", i);
        }
        int fd = open(try, O_RDWR | O_CLOEXEC);
        if (fd < 0) {
            if (errno == ENOENT && i > 16) break;
            continue;
        }
        struct gpiochip_info ci;
        memset(&ci, 0, sizeof ci);
        if (ioctl(fd, GPIO_GET_CHIPINFO_IOCTL, &ci) == 0) {
            int want = o.chip ? (o.chip[0] == '/' || !strcmp(ci.label, o.chip) ||
                                 !strcmp(ci.name, o.chip))
                              : !strcmp(ci.label, "zynqmp_gpio");
            if (want) {
                snprintf(label, llen, "%s (%s)", try, ci.label);
                *nlines = ci.lines;
                return fd;
            }
        }
        close(fd);
    }
    return -1;
}

static int gpio_open(const char *spec)
{
    line_offset = parse_line(spec);
    if (line_offset < 0) {
        fprintf(stderr, "ptp_pulse: bad --gpio '%s' (use mioN, emioN or a line offset)\n", spec);
        return -1;
    }
    char label[128];
    unsigned nlines = 0;
    int cfd = open_chip(label, sizeof label, &nlines);
    if (cfd < 0) {
        fprintf(stderr, "ptp_pulse: no GPIO chip %s found (see 'gpiodetect')\n",
                o.chip ? o.chip : "labelled zynqmp_gpio");
        return -1;
    }
    if ((unsigned)line_offset >= nlines) {
        fprintf(stderr, "ptp_pulse: line %d out of range, %s has %u lines\n",
                line_offset, label, nlines);
        close(cfd);
        return -1;
    }
    int is_zynq = nlines == ZG_NLINES && strstr(label, "zynqmp_gpio");

    struct gpio_v2_line_request req;
    memset(&req, 0, sizeof req);
    req.offsets[0] = line_offset;
    req.num_lines = 1;
    snprintf(req.consumer, sizeof req.consumer, "ptp_pulse");
    req.config.flags = GPIO_V2_LINE_FLAG_OUTPUT;
    req.config.num_attrs = 1;
    req.config.attrs[0].attr.id = GPIO_V2_LINE_ATTR_ID_OUTPUT_VALUES;
    req.config.attrs[0].attr.values = 0;
    req.config.attrs[0].mask = 1;
    if (ioctl(cfd, GPIO_V2_GET_LINE_IOCTL, &req) == 0) {
        line_fd = req.fd;
    } else {
        int e = errno;
        struct gpio_v2_line_info li;
        memset(&li, 0, sizeof li);
        li.offset = line_offset;
        ioctl(cfd, GPIO_V2_GET_LINEINFO_IOCTL, &li);
        if (e == EBUSY && o.allow_busy && is_zynq && !o.no_mmio) {
            fprintf(stderr, "ptp_pulse: line %d is held by '%s'; --allow-busy: driving it "
                    "through the registers anyway\n", line_offset, li.consumer);
        } else {
            fprintf(stderr, "ptp_pulse: can't claim line %d on %s: %s%s%s%s\n", line_offset,
                    label, strerror(e), e == EBUSY ? " (used by '" : "",
                    e == EBUSY ? li.consumer : "", e == EBUSY ? "'; pick another "
                    "line, or for an LED set its trigger to none and add --allow-busy)" : "");
            close(cfd);
            return -1;
        }
    }
    close(cfd);

    if (is_zynq && !o.no_mmio) {
        int fd = open("/dev/mem", O_RDWR | O_SYNC | O_CLOEXEC);
        void *p = fd < 0 ? MAP_FAILED
                         : mmap(NULL, ZGPIO_LEN, PROT_READ | PROT_WRITE, MAP_SHARED, fd, ZGPIO_BASE);
        if (fd >= 0) close(fd);
        if (p == MAP_FAILED) {
            fprintf(stderr, "ptp_pulse: WARNING: can't map the GPIO registers via /dev/mem (%s); "
                    "using the slower chardev ioctl\n", strerror(errno));
        } else {
            gm = p;
        }
    }
    if (!gm && line_fd < 0)
        return -1;

    if (gm) {
        zg_bank = 5;
        while (line_offset < zg_bank_min[zg_bank]) zg_bank--;
        zg_bit = line_offset - zg_bank_min[zg_bank];
        int hi = zg_bit >= 16, b = zg_bit & 15;
        off_md = ZG_MASK_DATA(zg_bank, hi);
        off_ro = ZG_DATA_RO(zg_bank);
        uint32_t mask = (0xFFFFu & ~(1u << b)) << 16;
        w_high = mask | (1u << b);
        w_low = mask;
        w_noop = 0xFFFF0000u;                /* every pin masked: changes nothing */
        if (line_fd < 0) {                   /* --allow-busy: set output ourselves */
            saved_dirm = REG(ZG_DIRM(zg_bank));
            saved_oen = REG(ZG_OEN(zg_bank));
            REG(off_md) = w_low;
            REG(ZG_DIRM(zg_bank)) = saved_dirm | (1u << zg_bit);
            REG(ZG_OEN(zg_bank)) = saved_oen | (1u << zg_bit);
            restore_dir = 1;
        } else if (!(REG(ZG_DIRM(zg_bank)) & (1u << zg_bit))) {
            fprintf(stderr, "ptp_pulse: WARNING: line claimed but DIRM bit not set; "
                    "register map mismatch? using the chardev ioctl\n");
            munmap((void *)gm, ZGPIO_LEN);
            gm = NULL;
        }
    }
    fprintf(stderr, "ptp_pulse: GPIO line %d on %s, %s\n", line_offset, label,
            gm ? "direct register writes" : "chardev ioctl writes (slower, more jitter)");
    return 0;
}

static inline void chardev_set(int v)
{
    struct gpio_v2_line_values lv = { .bits = (uint64_t)v, .mask = 1 };
    (void)ioctl(line_fd, GPIO_V2_LINE_SET_VALUES_IOCTL, &lv);
}

static inline void pin_high(void)
{
    if (gm) {
        REG(off_md) = w_high;
        __asm__ volatile("dsb sy" ::: "memory");
    } else {
        chardev_set(1);
    }
}

static inline void pin_low(void)
{
    if (gm) {
        REG(off_md) = w_low;
        __asm__ volatile("dsb sy" ::: "memory");
    } else {
        chardev_set(0);
    }
}

/* A read can't complete until the earlier write to the device landed. */
static inline uint32_t pin_flush(void) { return gm ? REG(off_ro) : 0; }

static inline void pin_warm(void)
{
    if (!gm) return;
    REG(off_md) = w_noop;                 /* fully masked write: warms TLB/path */
    (void)pin_flush();
}

static void gpio_close(void)
{
    if (!gm && line_fd < 0) return;
    pin_low();
    if (gm) {
        if (restore_dir) {
            REG(ZG_OEN(zg_bank)) = saved_oen;
            REG(ZG_DIRM(zg_bank)) = saved_dirm;
        }
        munmap((void *)gm, ZGPIO_LEN);
        gm = NULL;
    }
    if (line_fd >= 0) { close(line_fd); line_fd = -1; }
}

/* ----------------------------------------------------------- clocks */
static clockid_t sysclk = CLOCK_MONOTONIC_RAW;

static inline int64_t ts_ns(const struct timespec *t)
{
    return (int64_t)t->tv_sec * NSEC + t->tv_nsec;
}

static inline int64_t pct_ns(const struct ptp_clock_time *t)
{
    return (int64_t)t->sec * NSEC + t->nsec;
}

static inline int64_t now_sys(void)
{
    struct timespec t;
    clock_gettime(sysclk, &t);
    return ts_ns(&t);
}

/* Sleep until sysclk reaches 'until' (coarse; the spin does the fine part).
 * clock_nanosleep() doesn't accept CLOCK_MONOTONIC_RAW, so sleep relative,
 * in <=100 ms chunks so a stop request or clock step is noticed quickly. */
static void sleep_until(int64_t until)
{
    for (;;) {
        int64_t d = until - now_sys();
        if (d <= 0 || stop) return;
        if (d > 100000000) d = 100000000;
        struct timespec r = { d / NSEC, d % NSEC };
        nanosleep(&r, NULL);
    }
}

/* ------------------------------------------- PHC <-> sysclk offset */
enum method { M_NONE, M_PRECISE, M_EXTENDED, M_BASIC };
static const char *method_name[] = { "none (sysclk only)", "PTP_SYS_OFFSET_PRECISE",
                                     "PTP_SYS_OFFSET_EXTENDED", "PTP_SYS_OFFSET" };
static enum method method;
static int ptp_fd = -1;

typedef struct { int64_t offset, window, spread; } meas_t;  /* offset = phc - sys */

static int cmp64(const void *a, const void *b)
{
    int64_t x = *(const int64_t *)a, y = *(const int64_t *)b;
    return (x > y) - (x < y);
}

/* From n (window, offset) samples: keep those whose window is within 25 ns of
 * the narrowest, return their median offset and their max-min spread. */
static void pick(meas_t *m, const int64_t *win, const int64_t *off, unsigned n)
{
    int64_t best = INT64_MAX, keep[PTP_MAX_SAMPLES];
    unsigned k = 0;
    for (unsigned i = 0; i < n; i++)
        if (win[i] < best) best = win[i];
    for (unsigned i = 0; i < n; i++)
        if (win[i] <= best + 25) keep[k++] = off[i];
    qsort(keep, k, sizeof keep[0], cmp64);
    m->offset = (k & 1) ? keep[k / 2] : (keep[k / 2 - 1] + keep[k / 2]) / 2;
    m->window = best;
    m->spread = keep[k - 1] - keep[0];
}

/* Try the newer "...2" ioctl numbers first, fall back to the originals. */
static int ioctl2(unsigned long req2, unsigned long req1, void *arg)
{
    int r = ioctl(ptp_fd, req2, arg);
    if (r < 0 && errno == ENOTTY)
        r = ioctl(ptp_fd, req1, arg);
    return r;
}

static int measure(meas_t *m)
{
    switch (method) {
    case M_NONE:
        m->offset = 0; m->window = 0; m->spread = 0;
        return 0;
    case M_PRECISE: {
        struct ptp_sys_offset_precise p;
        memset(&p, 0, sizeof p);
        if (ioctl2(PTP_SYS_OFFSET_PRECISE2, PTP_SYS_OFFSET_PRECISE, &p) < 0) return -1;
        int64_t sys = sysclk == CLOCK_MONOTONIC_RAW ? pct_ns(&p.sys_monoraw)
                                                    : pct_ns(&p.sys_realtime);
        m->offset = pct_ns(&p.device) - sys;
        m->window = 0; m->spread = 0;
        return 0;
    }
    case M_EXTENDED: {
        struct ptp_sys_offset_extended e;
        memset(&e, 0, sizeof e);
        e.n_samples = o.samples;
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 2, 0)
        e.clockid = sysclk;
#else
        if (sysclk != CLOCK_REALTIME)
            return -1;
#endif
        if (ioctl2(PTP_SYS_OFFSET_EXTENDED2, PTP_SYS_OFFSET_EXTENDED, &e) < 0) return -1;
        int64_t win[PTP_MAX_SAMPLES], off[PTP_MAX_SAMPLES];
        for (unsigned i = 0; i < e.n_samples; i++) {
            int64_t pre = pct_ns(&e.ts[i][0]), phc = pct_ns(&e.ts[i][1]),
                    post = pct_ns(&e.ts[i][2]);
            win[i] = post - pre;
            off[i] = phc - (pre + win[i] / 2);
        }
        pick(m, win, off, e.n_samples);
        return 0;
    }
    case M_BASIC: {
        struct ptp_sys_offset b;
        memset(&b, 0, sizeof b);
        b.n_samples = o.samples;
        if (ioctl2(PTP_SYS_OFFSET2, PTP_SYS_OFFSET, &b) < 0) return -1;
        int64_t win[PTP_MAX_SAMPLES], off[PTP_MAX_SAMPLES];
        for (unsigned i = 0; i < b.n_samples; i++) {
            int64_t pre = pct_ns(&b.ts[2 * i]), phc = pct_ns(&b.ts[2 * i + 1]),
                    post = pct_ns(&b.ts[2 * i + 2]);
            win[i] = post - pre;
            off[i] = phc - (pre + win[i] / 2);
        }
        pick(m, win, off, b.n_samples);
        return 0;
    }
    }
    return -1;
}

/* Pick the best available PHC read method and system clock.
 * MONOTONIC_RAW is preferred: it is never slewed by NTP/phc2sys, so the
 * conversion made a few hundred us before the edge can't be bent by them. */
static int probe_method(void)
{
    meas_t m;
    int want_raw = strcmp(o.sysclk, "realtime") != 0;
    int want_rt = strcmp(o.sysclk, "raw") != 0;
    const enum method order[] = { M_PRECISE, M_EXTENDED, M_BASIC };

    for (unsigned i = 0; i < sizeof order / sizeof order[0]; i++) {
        method = order[i];
        if (method != M_BASIC && want_raw) {
            sysclk = CLOCK_MONOTONIC_RAW;
            if (measure(&m) == 0) return 0;
        }
        if (want_rt) {
            sysclk = CLOCK_REALTIME;          /* PTP_SYS_OFFSET is REALTIME only */
            if (measure(&m) == 0) return 0;
        }
    }
    return -1;
}

/* ------------------------------------------------------------ diag */
static int64_t pctl(int64_t *a, long n, double q)
{
    long i = (long)(q * (n - 1) + 0.5);
    return a[i < 0 ? 0 : i >= n ? n - 1 : i];
}

/* Take pairs of PHC reads 250 us apart, N times (every 10 ms). Between
 * two reads that close, the true offset can only change by a fraction of a
 * ns, so any difference is read error. Also report the spread of the raw
 * samples inside one read. No GPIO is touched. */
static int run_diag(long n)
{
    int64_t *jump = calloc(n, sizeof *jump), *spr = calloc(n, sizeof *spr),
            *win = calloc(n, sizeof *win);
    if (!jump || !spr || !win) return 1;
    long over_tol = 0, over_100 = 0, got = 0;
    for (long i = 0; i < n && !stop; i++) {
        meas_t a, b;
        if (measure(&a) < 0) { perror("ptp_pulse: PHC read"); return 1; }
        int64_t t = now_sys() + 250000;
        while (now_sys() < t)
            ;
        if (measure(&b) < 0) { perror("ptp_pulse: PHC read"); return 1; }
        int64_t j = b.offset - a.offset;
        jump[got] = j < 0 ? -j : j;
        spr[got] = a.spread;
        win[got] = a.window;
        if (jump[got] > o.tol) over_tol++;
        if (jump[got] > 100) over_100++;
        if (jump[got] > 100)
            printf("D %ld read-to-read jump %+" PRId64 " ns (windows %" PRId64 "/%" PRId64
                   ", spreads %" PRId64 "/%" PRId64 ")\n", i, j, a.window, b.window,
                   a.spread, b.spread);
        got++;
        struct timespec r = { 0, 10000000 };
        nanosleep(&r, NULL);
    }
    if (!got) return 1;
    qsort(jump, got, sizeof *jump, cmp64);
    qsort(spr, got, sizeof *spr, cmp64);
    qsort(win, got, sizeof *win, cmp64);
    printf("diag: %ld read pairs, %d samples/read\n", got, o.samples);
    printf("  read window   ns: p50 %5" PRId64 "  p99 %5" PRId64 "  max %6" PRId64 "\n",
           pctl(win, got, .5), pctl(win, got, .99), win[got - 1]);
    printf("  sample spread ns: p50 %5" PRId64 "  p99 %5" PRId64 "  max %6" PRId64 "\n",
           pctl(spr, got, .5), pctl(spr, got, .99), spr[got - 1]);
    printf("  |pair jump|   ns: p50 %5" PRId64 "  p99 %5" PRId64 "  max %6" PRId64 "\n",
           pctl(jump, got, .5), pctl(jump, got, .99), jump[got - 1]);
    printf("  pairs > tol (%" PRId64 " ns): %ld (%.2f%%), > 100 ns: %ld (%.2f%%)\n",
           o.tol, over_tol, 100.0 * over_tol / got, over_100, 100.0 * over_100 / got);
    return 0;
}

/* ------------------------------------------------------------ main */
static int64_t parse_sec(const char *s) { return (int64_t)(strtod(s, NULL) * 1e9 + 0.5); }

static void usage(void)
{
    fprintf(stderr,
        "usage: ptp_pulse [options]\n"
        "  --ptp DEV        PTP hardware clock to follow (/dev/ptp0)\n"
        "  --no-phc         don't read a PHC; time edges from CLOCK_REALTIME\n"
        "                   (needs phc2sys, like the old Python pulser)\n"
        "  --gpio LINE      mioN, emioN or a line offset on the chip (emio0 = PL LED\n"
        "                   DS38 in ADI's ZCU102 HDL designs)\n"
        "  --chip C         GPIO chip path or label (default: the zynqmp_gpio chip)\n"
        "  --no-mmio        don't write the PS GPIO registers directly; use the ioctl\n"
        "  --allow-busy     drive a line the kernel already holds (e.g. an LED) via\n"
        "                   the registers\n"
        "  --period SEC     edge period, aligned to PHC time (1.0)\n"
        "  --width SEC      high time per pulse (0.001)\n"
        "  --cpu N          CPU to pin to (3; -1 = don't pin)\n"
        "  --prio N         SCHED_FIFO priority, 0 = don't use RT (80)\n"
        "  --samples N      PHC reads per measurement, best one used (9, max %d)\n"
        "  --lead US        first PHC read this long before the edge (300)\n"
        "  --lead2 US       second (check) PHC read this long before the edge (60)\n"
        "  --tol NS         max allowed disagreement between the two reads (40)\n"
        "  --diag N         don't pulse; take N pairs of PHC reads and report read error\n"
        "  --sysclk C       auto | raw | realtime  clock to spin on (auto)\n"
        "  --count N        stop after N edges (0 = run forever)\n", PTP_MAX_SAMPLES);
}

int main(int argc, char **argv)
{
    static const struct option lo[] = {
        {"ptp", 1, 0, 'p'}, {"no-phc", 0, 0, 'N'}, {"gpio", 1, 0, 'g'},
        {"period", 1, 0, 'P'}, {"width", 1, 0, 'w'}, {"cpu", 1, 0, 'c'},
        {"prio", 1, 0, 'r'}, {"samples", 1, 0, 's'}, {"lead", 1, 0, 'l'},
        {"sysclk", 1, 0, 'k'}, {"count", 1, 0, 'n'}, {"help", 0, 0, 'h'},
        {"lead2", 1, 0, 'L'}, {"tol", 1, 0, 'T'}, {"diag", 1, 0, 'D'},
        {"chip", 1, 0, 'C'}, {"no-mmio", 0, 0, 'M'}, {"allow-busy", 0, 0, 'B'},
        {0, 0, 0, 0}};
    int c;
    while ((c = getopt_long(argc, argv, "h", lo, NULL)) != -1) {
        switch (c) {
        case 'p': o.ptp = optarg; break;
        case 'N': o.no_phc = 1; break;
        case 'g': o.gpio = optarg; break;
        case 'C': o.chip = optarg; break;
        case 'M': o.no_mmio = 1; break;
        case 'B': o.allow_busy = 1; break;
        case 'P': o.period = parse_sec(optarg); break;
        case 'w': o.width = parse_sec(optarg); break;
        case 'c': o.cpu = atoi(optarg); break;
        case 'r': o.prio = atoi(optarg); break;
        case 's': o.samples = atoi(optarg); break;
        case 'l': o.lead = (int64_t)(strtod(optarg, NULL) * 1000); break;
        case 'k': o.sysclk = optarg; break;
        case 'n': o.count = atol(optarg); break;
        case 'L': o.lead2 = (int64_t)(strtod(optarg, NULL) * 1000); break;
        case 'T': o.tol = atol(optarg); break;
        case 'D': o.diag = atol(optarg); break;
        default: usage(); return c == 'h' ? 0 : 2;
        }
    }
    if (o.samples < 1) o.samples = 1;
    if (o.samples > PTP_MAX_SAMPLES) o.samples = PTP_MAX_SAMPLES;
    if (o.period < 10000000) {
        fprintf(stderr, "ptp_pulse: --period must be >= 0.01 s\n");
        return 2;
    }
    if (o.lead2 < o.final_spin + 30000 || o.lead2 >= o.lead) {
        fprintf(stderr, "ptp_pulse: need 45 us <= --lead2 < --lead\n");
        return 2;
    }
    if (o.width < 0 || o.width >= o.period / 2) {
        fprintf(stderr, "ptp_pulse: --width must be < period/2\n");
        return 2;
    }

    struct sigaction sa = { .sa_handler = on_signal };
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);
    signal(SIGPIPE, SIG_IGN);
    prctl(PR_SET_PDEATHSIG, SIGTERM);     /* die with the parent tool */

    if (o.no_phc) {
        method = M_NONE;
        sysclk = CLOCK_REALTIME;
    } else {
        ptp_fd = open(o.ptp, O_RDWR);
        if (ptp_fd < 0) {
            fprintf(stderr, "ptp_pulse: open %s: %s\n", o.ptp, strerror(errno));
            return 1;
        }
        if (probe_method() < 0) {
            fprintf(stderr, "ptp_pulse: no working PHC offset ioctl on %s: %s\n",
                    o.ptp, strerror(errno));
            return 1;
        }
    }
    fprintf(stderr, "ptp_pulse: PHC %s via %s, spinning on %s, %d samples, lead %" PRId64 " us\n",
            o.no_phc ? "-" : o.ptp, method_name[method],
            sysclk == CLOCK_MONOTONIC_RAW ? "CLOCK_MONOTONIC_RAW" : "CLOCK_REALTIME",
            method == M_NONE || method == M_PRECISE ? 1 : o.samples, o.lead / 1000);

    if (o.cpu >= 0) {
        cpu_set_t set;
        CPU_ZERO(&set);
        CPU_SET(o.cpu, &set);
        if (sched_setaffinity(0, sizeof set, &set) < 0)
            fprintf(stderr, "ptp_pulse: WARNING: can't pin to CPU %d: %s\n", o.cpu, strerror(errno));
    }
    if (o.prio > 0) {
        struct sched_param sp = { .sched_priority = o.prio };
        if (sched_setscheduler(0, SCHED_FIFO, &sp) < 0)
            fprintf(stderr, "ptp_pulse: WARNING: no SCHED_FIFO: %s\n", strerror(errno));
    }
    if (mlockall(MCL_CURRENT | MCL_FUTURE) < 0)
        fprintf(stderr, "ptp_pulse: WARNING: mlockall: %s\n", strerror(errno));

    if (o.diag > 0) {
        if (method == M_NONE) {
            fprintf(stderr, "ptp_pulse: --diag needs a PHC (drop --no-phc)\n");
            return 2;
        }
        int r = run_diag(o.diag);
        close(ptp_fd);
        return r;
    }

    if (gpio_open(o.gpio) < 0)
        return 1;

    meas_t m, m2;
    if (measure(&m) < 0) {
        perror("ptp_pulse: PHC read");
        gpio_close();
        return 1;
    }
    int64_t last_off = m.offset;
    const int64_t margin = 2000000;       /* wake 2 ms before the measurement */
    int64_t phc_now = now_sys() + last_off;
    int64_t next = (phc_now / o.period + 1) * o.period;
    if (next - phc_now < o.lead + margin) next += o.period;
    int flags = 0;
    long n = 0;

    while (!stop && (o.count == 0 || n < o.count)) {
        sleep_until(next - last_off - o.lead - margin);
        if (stop) break;

        /* Wait until exactly 'lead' before the edge, then measure. */
        while (!stop && now_sys() < next - last_off - o.lead)
            ;
        if (measure(&m) < 0) {
            fprintf(stderr, "ptp_pulse: PHC read failed: %s\n", strerror(errno));
            sleep_until(now_sys() + 100000000);
            continue;
        }
        int64_t t = now_sys();
        int64_t remaining = next - (t + m.offset);
        if (remaining < 0 || remaining > o.lead + margin + 5000000) {
            /* PHC or sysclk stepped (ptp4l's first correction, etc.):
             * re-align to the next boundary rather than firing late/early. */
            last_off = m.offset;
            phc_now = t + m.offset;
            next = (phc_now / o.period + 1) * o.period;
            if (next - phc_now < o.lead + margin) next += o.period;
            flags |= FLAG_RESYNC;
            continue;
        }
        /* Second, independent read closer to the edge. Over ~250 us the
         * true offset changes by well under 1 ns, so any disagreement is a
         * bad read: take a third and use the median of the three. */
        while (!stop && now_sys() < next - m.offset - o.lead2)
            ;
        meas_t mb = m, mc;
        if (measure(&mb) < 0) mb = m;
        int64_t recheck = mb.offset - m.offset;
        if (recheck > o.tol || recheck < -o.tol) {
            if (measure(&mc) < 0) mc = mb;
            int64_t v[3] = { m.offset, mb.offset, mc.offset };
            qsort(v, 3, sizeof v[0], cmp64);
            mb.offset = v[1];
            flags |= 2;
        }
        m = mb;
        last_off = m.offset;
        int64_t target = next - m.offset;   /* edge time in sysclk */

        while (!stop && now_sys() < target - o.final_spin)
            ;
        pin_warm();
        int64_t t0;
        while ((t0 = now_sys()) < target)
            ;
        pin_high();
        (void)pin_flush();
        int64_t t1 = now_sys();
        if (stop) { pin_low(); break; }

        /* Post-edge re-measurement (during the pulse if it's long enough). */
        int post_done = 0;
        if (o.width > 200000) {
            post_done = measure(&m2) == 0;
        }
        while (now_sys() < target + o.width)
            ;
        pin_low();
        if (!post_done && measure(&m2) < 0)
            m2 = m;

        printf("E %" PRId64 " %" PRId64 " %" PRId64 " %" PRId64 " %" PRId64 " %d %" PRId64 "\n",
               next, t0 - target, t1 - t0, m.window, m2.offset - m.offset, flags, recheck);
        if (fflush(stdout) != 0)
            break;                          /* reader went away */
        flags = 0;
        n++;
        next += o.period;
    }

    gpio_close();
    if (ptp_fd >= 0) close(ptp_fd);
    return 0;
}
