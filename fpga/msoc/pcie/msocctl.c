#define _DEFAULT_SOURCE
/*
 * msocctl.c - OMP two-register BAR0 mailbox controller (Linux, C11).
 *
 * BAR0: word0 = response (read, also the mandatory write flush),
 *       word1 = command  (write).
 * Every command write is followed by a read of word0.
 *
 * Usage:
 *   msocctl                              read-only: print bare first word (magic)
 *   msocctl HEX_REPLY HEX_BAD DEC_N HEX_TOKEN
 *                              send one packet of 11 frames, print JSON line
 *
 * Preconditions checked before touching resource0 (nothing is written to the
 * PCI config space, sysfs attributes, or any driver):
 *   vendor:device == 22c2:1100, no driver bound, COMMAND[2:0] == 010 (memory
 *   space only). Only resource0[0, page) is mapped and only word0/word1 are
 *   accessed; one flock on the resource file is held for the whole run.
 */

#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif

#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define PCI_DEV     "/sys/bus/pci/devices/0000:01:00.0"
#define RESOURCE0   PCI_DEV "/resource0"

#define MAGIC      0x45484E32u
#define OPCODE(x)  ((uint32_t)(x) << 24)
#define OP_NORMAL  OPCODE(0xA1u)
#define OP_BAD     OPCODE(0xA2u)
#define OP_START   OPCODE(0xA3u)
#define OP_READ    OPCODE(0xA4u)

#define SEL_CONST  0u
#define SEL_STATUS 1u
#define SEL_BITMAP 2u
#define SEL_OBS9   3u
#define SEL_OBS10  4u
#define SEL_OBS11  5u
#define SEL_REPLY  6u
#define SEL_BAD    7u
#define SEL_ACCEPT 8u

#define FRAMES      11u
#define ACCEPT_STEP 1u

/* status layout: {token[15:0], 5'b0, pass, done, busy, count[7:0]} */
#define ST_PASS  (1u << 10)
#define ST_DONE  (1u << 9)
#define ST_BUSY  (1u << 8)
#define ST_COUNT 0xFFu

#define POLL_BUDGET_NS 100000000LL /* bounded poll, strictly < 100 ms */
#define POLL_SLICE_US  2000u

struct regs {
    volatile uint32_t *w; /* w[0] = response, w[1] = command */
};

static void wr(struct regs *r, uint32_t cmd)
{
    /* The demo exposes posted write payloads in TLP byte order. */
    r->w[1] = __builtin_bswap32(cmd);
    __sync_synchronize();
}

static uint32_t rd(struct regs *r)
{
    uint32_t v = r->w[0];
    __sync_synchronize();
    return v;
}

/* Command write followed by the mandatory flushing read (BAR0+0). */
static uint32_t xfer(struct regs *r, uint32_t cmd)
{
    wr(r, cmd);
    return rd(r);
}

static uint32_t xfer_sel(struct regs *r, unsigned sel)
{
    return xfer(r, OP_READ | (uint32_t)(sel & 0xFFu));
}

/*
 * The selector and rdata update on the clock edge after the write, so the
 * flushing read may still return the previous selection (the initial state
 * may select status). Select once, then read twice and keep the last word.
 */
static uint32_t sel_read(struct regs *r, unsigned sel)
{
    (void)xfer_sel(r, sel);
    (void)rd(r);
    return rd(r);
}

static uint64_t now_ns(void)
{
    struct timespec ts;

    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0)
        return 0;
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

/* ---------------- argument checking ---------------- */

static bool parse_hex(const char *s, uint32_t max, uint32_t *out)
{
    char *end = NULL;
    unsigned long v;

    if (s == NULL || *s == '\0' || *s == '-' || *s == '+')
        return false;
    errno = 0;
    v = strtoul(s, &end, 16);
    if (errno != 0 || end == s || *end != '\0' || v > (unsigned long)max)
        return false;
    if (out != NULL)
        *out = (uint32_t)v;
    return true;
}

static bool parse_dec(const char *s, uint32_t max, uint32_t *out)
{
    char *end = NULL;
    unsigned long v;

    if (s == NULL || *s == '\0' || *s == '-' || *s == '+')
        return false;
    errno = 0;
    v = strtoul(s, &end, 10);
    if (errno != 0 || end == s || *end != '\0' || v > (unsigned long)max)
        return false;
    *out = (uint32_t)v;
    return true;
}

static void usage(void)
{
    fprintf(stderr,
            "usage: msocctl                              (read-only magic)\n"
            "       msocctl HEX_REPLY HEX_BAD DEC_N HEX_TOKEN\n");
}

/* ---------------- PCI identity checks (read-only sysfs) ---------------- */

static bool read_sysfs_hex(const char *path, unsigned long *out)
{
    char buf[32];
    char *end = NULL;
    unsigned long v;
    FILE *f = fopen(path, "r");
    size_t n;

    if (f == NULL)
        return false;
    n = fread(buf, 1, sizeof(buf) - 1, f);
    (void)fclose(f);
    buf[n] = '\0';
    errno = 0;
    v = strtoul(buf, &end, 0);
    if (errno != 0 || end == buf || v == 0)
        return false;
    while (*end == ' ' || *end == '\n' || *end == '\t' || *end == '\r')
        end++;
    if (*end != '\0')
        return false;
    *out = v;
    return true;
}

static int check_pci_preconditions(void)
{
    unsigned long vendor = 0, device = 0, command = 0;
    char path[256];

    snprintf(path, sizeof(path), "%s/vendor", PCI_DEV);
    if (!read_sysfs_hex(path, &vendor)) {
        fprintf(stderr, "msocctl: cannot read %s: %s\n", path, strerror(errno));
        return -1;
    }
    snprintf(path, sizeof(path), "%s/device", PCI_DEV);
    if (!read_sysfs_hex(path, &device)) {
        fprintf(stderr, "msocctl: cannot read %s: %s\n", path, strerror(errno));
        return -1;
    }
    if (vendor != 0x22c2ul || device != 0x1100ul) {
        fprintf(stderr, "msocctl: PCI id %04lx:%04lx is not 22c2:1100\n",
                vendor, device);
        return -1;
    }
    snprintf(path, sizeof(path), "%s/config", PCI_DEV);
    {
        unsigned char cfg[64];
        int fd = open(path, O_RDONLY | O_CLOEXEC);
        ssize_t n;

        if (fd < 0) {
            fprintf(stderr, "msocctl: open %s: %s\n", path, strerror(errno));
            return -1;
        }
        n = pread(fd, cfg, sizeof(cfg), 0);
        (void)close(fd);
        if (n < 6) {
            fprintf(stderr, "msocctl: cannot read PCI header from %s\n", path);
            return -1;
        }
        command = (unsigned long)cfg[4] | ((unsigned long)cfg[5] << 8);
    }
    if ((command & 0x7ul) != 0x2ul) {
        fprintf(stderr, "msocctl: PCI COMMAND[2:0]=%03lo, expected 010\n",
                command & 0x7ul);
        return -1;
    }
    snprintf(path, sizeof(path), "%s/driver", PCI_DEV);
    {
        struct stat st;

        if (lstat(path, &st) == 0) {
            fprintf(stderr, "msocctl: a driver is bound to %s\n", PCI_DEV);
            return -1;
        }
        if (errno != ENOENT) {
            fprintf(stderr, "msocctl: cannot stat %s: %s\n", path,
                    strerror(errno));
            return -1;
        }
    }
    return 0;
}

/* ---------------- device access ---------------- */

/* Opens resource0 with a whole-run flock and maps the first system page. */
static int open_dev(int *fd_out, void **map_out, struct regs *r)
{
    struct stat st;
    long ps;
    size_t page;
    void *p;
    int fd;

    if (check_pci_preconditions() != 0)
        return -1;

    fd = open(RESOURCE0, O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        fprintf(stderr, "msocctl: open %s: %s\n", RESOURCE0, strerror(errno));
        return -1;
    }
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        fprintf(stderr, "msocctl: flock %s: %s\n", RESOURCE0, strerror(errno));
        (void)close(fd);
        return -1;
    }
    if (fstat(fd, &st) != 0) {
        fprintf(stderr, "msocctl: fstat %s: %s\n", RESOURCE0, strerror(errno));
        goto fail;
    }
    ps = sysconf(_SC_PAGESIZE);
    if (ps <= 0) {
        fprintf(stderr, "msocctl: sysconf(_SC_PAGESIZE) failed\n");
        goto fail;
    }
    page = (size_t)ps;
    if (page < 2 * sizeof(uint32_t) ||
        st.st_size < (off_t)page || st.st_size < (off_t)(2 * sizeof(uint32_t))) {
        fprintf(stderr, "msocctl: %s too small (%lld bytes)\n", RESOURCE0,
                (long long)st.st_size);
        goto fail;
    }
    p = mmap(NULL, page, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (p == MAP_FAILED) {
        fprintf(stderr, "msocctl: mmap %s: %s\n", RESOURCE0, strerror(errno));
        goto fail;
    }
    *fd_out = fd;
    *map_out = p;
    r->w = (volatile uint32_t *)p;
    return 0;

fail:
    (void)flock(fd, LOCK_UN);
    (void)close(fd);
    return -1;
}

static void close_dev(int fd, void *map)
{
    if (map != NULL && map != MAP_FAILED)
        (void)munmap(map, (size_t)sysconf(_SC_PAGESIZE));
    if (fd >= 0) {
        (void)flock(fd, LOCK_UN);
        (void)close(fd);
    }
}

static bool idle_state(uint32_t status)
{
    return (status & ST_BUSY) == 0;
}

/* ---------------- modes ---------------- */

static int mode_readonly_magic(void)
{
    int fd = -1;
    void *map = NULL;
    struct regs r;
    uint32_t magic;

    if (open_dev(&fd, &map, &r) != 0)
        return 1;
    magic = rd(&r); /* read-only: no writes at all */
    close_dev(fd, map);
    if (magic != MAGIC) {
        fprintf(stderr, "msocctl: first word 0x%08" PRIx32 " != magic 0x%08" PRIx32 "\n",
                magic, MAGIC);
        return 1;
    }
    printf("%" PRIu32 "\n", magic);
    return 0;
}

/* A3 starts all 11 frames internally. */
static int run_packet(struct regs *r, uint32_t reply, uint32_t bad,
                      uint32_t n, uint32_t token, uint32_t *accepted_out)
{
    uint32_t status, acc_before, acc_after, st;
    uint64_t start_ns, end_ns;
    bool converged = false;

    status = sel_read(r, SEL_STATUS);
    if (!idle_state(status)) {
        fprintf(stderr, "msocctl: device not idle before start (status=0x%08" PRIx32 ")\n",
                status);
        return 1;
    }
    acc_before = sel_read(r, SEL_ACCEPT);

    (void)xfer(r, OP_NORMAL | reply);
    (void)xfer(r, OP_BAD | bad);
    (void)xfer(r, OP_START | (n << 16) | token);

    /* Bounded poll (<100 ms): done+idle and accepted exactly +1, twice. */
    start_ns = now_ns();
    acc_after = acc_before;
    st = 0;
    for (int i=0; i<50; ++i) {
        uint32_t prev = acc_after;

        st = sel_read(r, SEL_STATUS);
        acc_after = sel_read(r, SEL_ACCEPT);
        if (acc_after == acc_before + ACCEPT_STEP && prev == acc_after &&
            (st & ST_DONE) != 0 && idle_state(st)) {
            converged = true;
            break;
        }
        end_ns = now_ns();
        if (end_ns - start_ns >= (uint64_t)POLL_BUDGET_NS)
            break;
        usleep(POLL_SLICE_US);
    }
    if (!converged) {
        fprintf(stderr,
                "msocctl: packet did not complete within poll budget"
                " (status=0x%08" PRIx32 ", accepted %" PRIu32 " -> %" PRIu32 ")\n",
                st, acc_before, acc_after);
        return 1;
    }

    *accepted_out = acc_after;
    return 0;
}

static int mode_inject(int argc, char **argv)
{
    uint32_t reply = 0, bad = 0, n = 0, token = 0, accepted = 0;
    uint32_t magic, status, bitmap, obs9, obs10, obs11, lreply, lbad, acc;
    int fd = -1;
    void *map = NULL;
    struct regs r;
    int rc = 1;

    if (argc != 5) {
        usage();
        return 1;
    }
    if (!parse_hex(argv[1], 0xFFFFFFu, &reply) ||
        !parse_hex(argv[2], 0xFFFFFFu, &bad)) {
        fprintf(stderr, "msocctl: HEX_REPLY and HEX_BAD must be 24-bit hex\n");
        return 1;
    }
    if (!parse_dec(argv[3], UINT32_MAX, &n) || !(n == 0 || (n >= 9 && n <= 11))) {
        fprintf(stderr, "msocctl: DEC_N must be 0 or 9..11\n");
        return 1;
    }
    if (!parse_hex(argv[4], 0xFFFFu, &token) || token == 0) {
        fprintf(stderr, "msocctl: HEX_TOKEN must be nonzero 16-bit hex\n");
        return 1;
    }

    if (open_dev(&fd, &map, &r) != 0)
        return 1;

    magic = rd(&r);
    if (magic != MAGIC) {
        fprintf(stderr, "msocctl: first word 0x%08" PRIx32 " is not EHAND\n", magic);
        close_dev(fd, map);
        return 1;
    }
    if (run_packet(&r, reply, bad, n, token, &accepted) != 0)
        goto out;

    magic  = sel_read(&r, SEL_CONST);
    status = sel_read(&r, SEL_STATUS);
    bitmap = sel_read(&r, SEL_BITMAP) & 0xFFFFu;
    obs9   = sel_read(&r, SEL_OBS9) & 0xFFFFFFu;
    obs10  = sel_read(&r, SEL_OBS10) & 0xFFFFFFu;
    obs11  = sel_read(&r, SEL_OBS11) & 0xFFFFFFu;
    lreply = sel_read(&r, SEL_REPLY) & 0xFFFFFFu;
    lbad   = sel_read(&r, SEL_BAD) & 0xFFFFFFu;
    acc    = sel_read(&r, SEL_ACCEPT);
    (void)xfer_sel(&r, SEL_CONST);

    if (magic != MAGIC) {
        fprintf(stderr, "msocctl: magic changed during run (0x%08" PRIx32 ")\n",
                magic);
        goto out;
    }
    if (acc != accepted) {
        fprintf(stderr, "msocctl: accepted mismatch (poll=%" PRIu32 ", read=%" PRIu32 ")\n",
                accepted, acc);
        goto out;
    }
    printf("{\"magic\":%" PRIu32 ",\"status\":%" PRIu32 ",\"bitmap\":%" PRIu32
           ",\"obs9\":%" PRIu32 ",\"obs10\":%" PRIu32 ",\"obs11\":%" PRIu32
           ",\"reply\":%" PRIu32 ",\"bad\":%" PRIu32 ",\"accepted\":%" PRIu32 "}\n",
           magic, status, bitmap, obs9, obs10, obs11, lreply, lbad, acc);
    if (status != ((token << 16) | ST_PASS | ST_DONE | FRAMES) ||
        lreply != reply || lbad != bad ||
        bitmap != (n ? 1u << (n-1) : 0u) ||
        obs9 != (n == 9 ? bad : reply) ||
        obs10 != (n == 10 ? bad : reply) ||
        obs11 != (n == 11 ? bad : reply)) {
        fprintf(stderr, "msocctl: hardware mismatch\n");
        goto out;
    }
    rc = 0;

out:
    if (rc != 0)
        (void)xfer_sel(&r, SEL_CONST); /* leave selector 0 on failure too */
    close_dev(fd, map);
    return rc;
}

int main(int argc, char **argv)
{
    if (argc == 1)
        return mode_readonly_magic();
    if (argc == 5)
        return mode_inject(argc, argv);
    usage();
    return 1;
}
