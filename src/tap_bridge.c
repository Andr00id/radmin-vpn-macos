/*
 * tap_bridge - Relay ethernet frames between a TAP device and two FIFOs.
 *
 * FIFOs (created by this process):
 *   /tmp/rvpn_b2d       — bridge-to-driver (TAP → Wine): bridge writes, driver reads
 *   /tmp/rvpn_d2b_high  — driver-to-bridge high priority (Wine → TAP): TCP/ICMP/unicast UDP
 *   /tmp/rvpn_d2b_low   — driver-to-bridge low priority (Wine → TAP): broadcasts/multicasts/rest
 *   /tmp/rvpn_d2b       — legacy single pipe — not created by new code
 *
 * Frame protocol on FIFOs: [uint16_t length][uint8_t frame[length]]
 * Length is native byte order (both sides are the same machine).
 *
 * The bridge opens (or attaches to) a TAP device, then runs two independent threads:
 *   - incoming_thread: reads [len][frame] from d2b FIFOs → writes raw frame to TAP
 *   - outgoing_thread: reads frames from TAP → writes [len][frame] to b2d FIFO
 *
 * Dual-threading eliminates head-of-line blocking: a stalled b2d write cannot
 * delay incoming frames arriving from the driver.
 *
 * macOS has no TAP device. There the "TAP" is a pair of fake ethernet (feth)
 * interfaces peered back to back, the same trick ZeroTier uses: the host stack
 * sees the first one (address, routes, ARP) and every frame it sends comes out
 * of the second, where we read it with BPF and inject replies with an AF_NDRV
 * socket. Both need root, so on macOS the bridge runs under sudo.
 *
 * Build: gcc -Wall -O2 -o tap_bridge tap_bridge.c -lpthread
 * Usage: ./tap_bridge [tap-name]                 (Linux, default radminvpn0)
 *        sudo ./tap_bridge [host-feth] [peer-feth]  (macOS, default feth26 feth5026)
 */

#define _GNU_SOURCE

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <time.h>
#include <pthread.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/select.h>
#include <net/if.h>
#include <sys/socket.h>
#include <arpa/inet.h>
#ifdef __APPLE__
#include <net/bpf.h>
#include <net/ndrv.h>
#include <net/if_dl.h>
#include <ifaddrs.h>
#else
#include <linux/if_tun.h>
#endif

/* ── Filter config (read from /tmp/rvpn_filters.json) ── */
#define FILTER_PATH    "/tmp/rvpn_filters.json"
#define MAX_FILTERS    256

typedef struct {
    int   block_ips_enabled;
    char  blocked_ips[MAX_FILTERS][48];
    int   blocked_ips_count;
    int   block_macs_enabled;
    char  blocked_macs[MAX_FILTERS][18];
    int   blocked_macs_count;
    int   block_broadcast_enabled;
    char  broadcast_block_ips[MAX_FILTERS][48];
    int   broadcast_block_ips_count;
} filter_cfg_t;

static filter_cfg_t filters;
static time_t       filters_mtime = 0;
static unsigned long drop_ip = 0, drop_mac = 0, drop_bcast = 0;

static pthread_rwlock_t g_filter_lock = PTHREAD_RWLOCK_INITIALIZER;

/* ── ARP snoop cache ── */
#define ARP_CACHE_SIZE 256
#define ARP_CACHE_TTL_SEC 600

typedef struct {
    time_t   last_seen;
    int      valid;
    uint8_t  ip[4];
    uint8_t  mac[6];
} arp_cache_entry_t;

static arp_cache_entry_t g_arp_cache[ARP_CACHE_SIZE];
static int               g_arp_cache_count = 0;
static unsigned long     g_arp_replies_sent = 0;
static unsigned long     g_arp_snooped = 0;
static uint8_t           g_local_ip[4] = {0};
static int               g_have_local_ip = 0;
/* The TAP's own MAC. The host's frames carry it as sender, and its address is
 * usually assigned only after we start (so detect_local_ip finds nothing):
 * matching on the MAC keeps the host's own IP out of the cache regardless. */
static uint8_t           g_tap_mac[6] = {0};
static int               g_have_tap_mac = 0;

/* Owner allowed for files we read from /tmp: the sudo user when run through
 * sudo (always on macOS, where the bridge is root), else ourselves. */
static uid_t             g_owner_uid = (uid_t)-1;

static pthread_mutex_t g_arp_lock = PTHREAD_MUTEX_INITIALIZER;

#ifdef __APPLE__
#define TAP_DEV_NAME    "feth26"     /* host side: gets the 26.x address */
#define TAP_PEER_NAME   "feth5026"   /* bridge side: BPF read, NDRV write */
#else
#define TAP_DEV_NAME    "radminvpn0"
#endif
#define FIFO_B2D        "/tmp/rvpn_b2d"
#define FIFO_D2B_HIGH   "/tmp/rvpn_d2b_high"
#define FIFO_D2B_LOW    "/tmp/rvpn_d2b_low"
#define MTU             1500
#define FRAME_MAX       (MTU + 14 + 4)
/* The Wine driver (rvpnnetmp.c) bounds d2b frames by RX_FRAME_MAX (1600), which
 * exceeds FRAME_MAX. Size the relay buffer to that ceiling (+ margin) so an
 * oversized frame is read in full rather than desyncing the FIFO or killing the
 * relay loop. Keep in sync with rvpnnetmp.c RX_FRAME_MAX. */
#define RELAY_BUF_MAX   2048

/* Starvation guard: ensure low-priority frames are drained at least this often
 * (microseconds) even when the high-priority pipe is continuously busy. */
#define LOW_DRAIN_INTERVAL_US   50000

#define RETRY_RING_SIZE 8192
#define RETRY_RING_MASK (RETRY_RING_SIZE - 1)

struct retry_entry {
    uint16_t total_len;
    uint8_t  data[2 + RELAY_BUF_MAX];
};

static struct retry_entry g_retry_ring[RETRY_RING_SIZE];
static volatile uint32_t  g_retry_head = 0;
static volatile uint32_t  g_retry_tail = 0;

static volatile int running = 1;

/* Global file descriptors, set once in main() and read-only by the threads.
 * g_tap_fd is what outgoing_thread selects on; on macOS it is the BPF reader
 * and frames toward the host go out through g_ndrv_fd instead. */
static int g_tap_fd = -1;
#ifdef __APPLE__
static int g_ndrv_fd = -1;
#endif
static int g_b2d_fd = -1;
static int g_d2b_high_fd = -1;
static int g_d2b_low_fd = -1;

/* Per-thread counters (only one writer each). */
static unsigned long g_tap_to_drv = 0;      /* outgoing_thread only */
static unsigned long g_drv_to_tap_high = 0; /* incoming_thread only */
static unsigned long g_drv_to_tap_low = 0;  /* incoming_thread only */

/* Signal handler for graceful shutdown */
static void sig_handler(int sig)
{
    (void)sig;
    __atomic_store_n(&running, 0, __ATOMIC_SEQ_CST);
}

/* Forward declarations */
static int write_exact(int fd, const void *buf, size_t n);
static ssize_t tap_write(const void *frame, size_t len);

/* Recalculate IP header checksum for a frame (eth + IP header).
 * Caller must have validated (frame[14] >> 4) == 4, ihl >= 20, 14 + ihl <= frame_len. */
static void fix_ip_checksum(uint8_t *frame)
{
    uint8_t ihl = (uint8_t)((frame[14] & 0x0F) * 4);
    frame[24] = 0; frame[25] = 0;
    uint32_t sum = 0;
    for (int i = 0; i < ihl; i += 2)
        sum += ((uint32_t)frame[14 + i] << 8) | frame[15 + i];
    while (sum >> 16) sum = (sum & 0xFFFF) + (sum >> 16);
    uint16_t csum = (uint16_t)~sum;
    frame[24] = (uint8_t)((csum >> 8) & 0xFF);
    frame[25] = (uint8_t)(csum & 0xFF);
}

/* Write a frame to either FIFO ([len16][frame]) or TAP (raw frame).
 * For the TAP, fd is ignored: tap_write knows the device. */
static int write_frame(int fd, const uint8_t *data, uint16_t len, int is_fifo)
{
    if (is_fifo) {
        /* One write for [len][frame]: two separate ones could leave a length
         * in the FIFO with no frame behind it if the second hits EAGAIN. */
        uint8_t rec[2 + RELAY_BUF_MAX];
        if (len > RELAY_BUF_MAX) return 0;
        memcpy(rec, &len, 2);
        memcpy(rec + 2, data, len);
        if (write_exact(fd, rec, 2 + (size_t)len) < 0)
            return 0;
    } else {
        if (tap_write(data, len) != (ssize_t)len)
            return 0;
    }
    return 1;
}

/* Minecraft LAN multicast replicator:
 * Check if an ethernet frame is IPv4 with destination 224.0.2.60.
 * If so, copy the frame and replicate it as broadcast to both
 * 26.255.255.255 and 255.255.255.255, with:
 *   - dest MAC  → ff:ff:ff:ff:ff:ff (broadcast)
 *   - dest IP   → 26.255.255.255 / 255.255.255.255
 *   - recalculate IP header checksum
 *   - zero UDP checksum (valid for IPv4 UDP — checksum is optional)
 * is_fifo=1: write [len16][frame] to FIFO; is_fifo=0: write raw frame to TAP fd.
 * Returns number of replicas written (0, 1, or 2). */
static int replicate_mcast_to_bcast(int write_fd, const uint8_t *frame, uint16_t frame_len, int is_fifo)
{
    if (frame_len < 42) return 0;  /* 14 eth + 20 IP + 8 UDP minimum */

    /* Must be IPv4 */
    if (frame[12] != 0x08 || frame[13] != 0x00) return 0;

    /* Check destination IP at offset 30 (14 eth + 16 IP offset for dst) */
    if (frame[30] != 224 || frame[31] != 0 || frame[32] != 2 || frame[33] != 60)
        return 0;

    /* Must be UDP (IP protocol field at offset 23) with a valid IPv4 header */
    if ((frame[14] >> 4) != 4) return 0;
    if (frame[23] != 17) return 0;

    uint8_t ihl = (uint8_t)((frame[14] & 0x0F) * 4);
    if (ihl < 20 || (uint16_t)(14 + ihl + 8) > frame_len) return 0;
    int udp_csum_off = 14 + ihl + 6;  /* UDP checksum offset in frame */

    int count = 0;
    uint8_t copy[FRAME_MAX];
    if ((uint16_t)sizeof(copy) < frame_len) return 0;
    static unsigned long mcast_rep_count = 0;

    /* --- Replica 1: 26.255.255.255 --- */
    memcpy(copy, frame, frame_len);
    memset(copy, 0xFF, 6);           /* broadcast MAC */
    copy[30] = 26; copy[31] = 255; copy[32] = 255; copy[33] = 255;
    fix_ip_checksum(copy);
    copy[udp_csum_off] = 0; copy[udp_csum_off + 1] = 0;
    if (write_frame(write_fd, copy, frame_len, is_fifo)) {
        count++;
        unsigned long n = __atomic_add_fetch(&mcast_rep_count, 1, __ATOMIC_RELAXED);
        if (n <= 5 || (n % 100) == 0)
            fprintf(stderr, "tap_bridge: replicated 224.0.2.60 → 26.255.255.255 #%lu (%u bytes)\n", n, frame_len);
    }

    /* --- Replica 2: 255.255.255.255 --- */
    memcpy(copy, frame, frame_len);
    memset(copy, 0xFF, 6);           /* broadcast MAC */
    copy[30] = 255; copy[31] = 255; copy[32] = 255; copy[33] = 255;
    fix_ip_checksum(copy);
    copy[udp_csum_off] = 0; copy[udp_csum_off + 1] = 0;
    if (write_frame(write_fd, copy, frame_len, is_fifo)) {
        count++;
        unsigned long n = __atomic_add_fetch(&mcast_rep_count, 1, __ATOMIC_RELAXED);
        if (n <= 5 || (n % 100) == 0)
            fprintf(stderr, "tap_bridge: replicated 224.0.2.60 → 255.255.255.255 #%lu (%u bytes)\n", n, frame_len);
    }

    return count;
}

/* Once part of a [len][frame] record has crossed a non-blocking FIFO, the rest
 * must follow: giving up would leave the reader mid-record and desync the
 * stream for good. Linux hides this (pipe I/O up to PIPE_BUF = 4096 bytes is
 * all-or-nothing), but macOS's PIPE_BUF is 512, so a 1514-byte frame is
 * routinely split. Wait for the FIFO instead, for as long as the bridge runs:
 * under Rosetta the Wine side can stall for seconds, and giving up would kill
 * the bridge for a hiccup. A stall is logged every FIFO_STALL_MS. */
#define FIFO_STALL_MS 5000

static int wait_fifo(int fd, int for_write, int *waited_ms)
{
    while (__atomic_load_n(&running, __ATOMIC_RELAXED)) {
        fd_set fds;
        FD_ZERO(&fds);
        FD_SET(fd, &fds);
        struct timeval tv = { .tv_sec = 0, .tv_usec = 100000 };
        int r = select(fd + 1, for_write ? NULL : &fds, for_write ? &fds : NULL, NULL, &tv);
        if (r > 0) return 0;
        if (r < 0 && errno != EINTR) return -1;
        *waited_ms += 100;
        if (*waited_ms % FIFO_STALL_MS == 0)
            fprintf(stderr, "tap_bridge: FIFO %s stalled mid-frame for %d s\n",
                    for_write ? "write" : "read", *waited_ms / 1000);
    }
    errno = EINTR;
    return -1;
}

/* Write exactly n bytes. If fd is non-blocking, returns -1 with EAGAIN
 * when the pipe cannot accept any of the buffer right now; a write that has
 * started is always finished (see wait_fifo). */
static int write_exact(int fd, const void *buf, size_t n)
{
    size_t done = 0;
    int waited = 0;
    while (done < n) {
        ssize_t w = write(fd, (const char *)buf + done, n - done);
        if (w < 0) {
            if (errno == EINTR)
                continue;
            if ((errno == EAGAIN || errno == EWOULDBLOCK) && done > 0) {
                if (wait_fifo(fd, 1, &waited) < 0) return -1;
                continue;
            }
            return -1;
        }
        if (w == 0) return -1;
        done += (size_t)w;
    }
    return 0;
}

/* Push a combined [len16][frame] into the retry ring. Returns 0 on success,
 * -1 if the ring is full. Called only from outgoing_thread. */
static int retry_ring_push(const uint8_t *combined, uint16_t total_len)
{
    uint32_t head = __atomic_load_n(&g_retry_head, __ATOMIC_RELAXED);
    uint32_t next = (head + 1) & RETRY_RING_MASK;
    if (next == __atomic_load_n(&g_retry_tail, __ATOMIC_RELAXED))
        return -1;  /* full */

    g_retry_ring[head].total_len = total_len;
    memcpy(g_retry_ring[head].data, combined, total_len);
    __atomic_store_n(&g_retry_head, next, __ATOMIC_RELEASE);
    return 0;
}

/* Try to send one retry-ring entry. Returns 1 if an entry was sent, 0 if empty,
 * -1 on unrecoverable b2d error. */
static int retry_ring_flush_one(void)
{
    uint32_t tail = __atomic_load_n(&g_retry_tail, __ATOMIC_ACQUIRE);
    if (tail == __atomic_load_n(&g_retry_head, __ATOMIC_RELAXED))
        return 0;

    struct retry_entry *e = &g_retry_ring[tail];
    if (write_exact(g_b2d_fd, e->data, e->total_len) < 0) {
        if (errno == EAGAIN || errno == EWOULDBLOCK)
            return 0;
        return -1;
    }

    __atomic_store_n(&g_retry_tail, (tail + 1) & RETRY_RING_MASK, __ATOMIC_RELEASE);
    return 1;
}

/* Drain as much of the retry ring as possible. Returns -1 on unrecoverable
 * b2d error, 0 otherwise. */
static int retry_ring_flush(void)
{
    while (__atomic_load_n(&g_retry_head, __ATOMIC_RELAXED) !=
           __atomic_load_n(&g_retry_tail, __ATOMIC_RELAXED)) {
        int rc = retry_ring_flush_one();
        if (rc < 0) return -1;
        if (rc == 0) break;
    }
    return 0;
}

#ifdef __APPLE__

/* BPF hands back a buffer of several [bpf_hdr][frame] records per read().
 * tap_read() walks it one frame at a time; select() will not fire for frames
 * already sitting in the buffer, hence tap_has_buffered(). Only
 * outgoing_thread reads, so no locking. */
static uint8_t *g_bpf_buf = NULL;
static size_t   g_bpf_buflen = 0;
static size_t   g_bpf_off = 0, g_bpf_end = 0;

/* Open a BPF reader on the peer feth: everything the host sends out of the
 * host feth arrives here as input. SEESENT=0 keeps our own NDRV injections out. */
static int open_bpf(const char *ifname)
{
    /* Try macOS's cloning /dev/bpf first (avoids scanning /dev/bpf0..255). */
    int fd = open("/dev/bpf", O_RDONLY);
    if (fd < 0) {
        for (int i = 0; i < 256; i++) {
            char path[32];
            snprintf(path, sizeof(path), "/dev/bpf%d", i);
            fd = open(path, O_RDONLY);
            if (fd >= 0 || errno != EBUSY) break;
        }
    }
    if (fd < 0) { perror("open /dev/bpf*"); return -1; }

    /* Must precede BIOCSETIF. If 512 KiB exceeds debug.bpf_maxbufsize, step
     * down rather than silently falling back to the 4 KiB default. */
    static const u_int try_blens[] = { 512 * 1024, 256 * 1024, 128 * 1024, 64 * 1024, 32 * 1024 };
    u_int blen = 0;
    for (size_t i = 0; i < sizeof(try_blens) / sizeof(try_blens[0]); i++) {
        u_int req = try_blens[i];
        if (ioctl(fd, BIOCSBLEN, &req) == 0) {
            blen = req;
            break;
        }
    }

    struct ifreq ifr;
    memset(&ifr, 0, sizeof(ifr));
    strlcpy(ifr.ifr_name, ifname, sizeof(ifr.ifr_name));
    if (ioctl(fd, BIOCSETIF, &ifr) < 0) {
        fprintf(stderr, "tap_bridge: BIOCSETIF %s: %s\n", ifname, strerror(errno));
        close(fd);
        return -1;
    }

    u_int one = 1, zero = 0;
    if (ioctl(fd, BIOCIMMEDIATE, &one) < 0) perror("tap_bridge: BIOCIMMEDIATE");
    if (ioctl(fd, BIOCSSEESENT, &zero) < 0) perror("tap_bridge: BIOCSSEESENT");
    /* Frames are addressed to peer MACs, not to this feth's own. */
    if (ioctl(fd, BIOCPROMISC, NULL) < 0) perror("tap_bridge: BIOCPROMISC");

    if (ioctl(fd, BIOCGBLEN, &blen) < 0) { perror("BIOCGBLEN"); close(fd); return -1; }
    g_bpf_buf = malloc(blen);
    if (!g_bpf_buf) { close(fd); return -1; }
    g_bpf_buflen = blen;
    return fd;
}

/* Open an AF_NDRV socket on the peer feth: a frame written here is transmitted
 * out of the peer and received by the host feth as if it came off the wire. */
static int open_ndrv(const char *ifname)
{
    int s = socket(AF_NDRV, SOCK_RAW, 0);
    if (s < 0) { perror("socket AF_NDRV"); return -1; }

    struct sockaddr_ndrv nd;
    memset(&nd, 0, sizeof(nd));
    nd.snd_len = sizeof(nd);
    nd.snd_family = AF_NDRV;
    strlcpy((char *)nd.snd_name, ifname, sizeof(nd.snd_name));
    if (bind(s, (struct sockaddr *)&nd, sizeof(nd)) < 0 ||
        connect(s, (struct sockaddr *)&nd, sizeof(nd)) < 0) {
        fprintf(stderr, "tap_bridge: NDRV bind %s: %s\n", ifname, strerror(errno));
        close(s);
        return -1;
    }
    int sndbuf = 1024 * 1024;
    setsockopt(s, SOL_SOCKET, SO_SNDBUF, &sndbuf, sizeof(sndbuf));
    return s;
}

/* The feth pair itself (create, peer, lladdr, up) is set up by run_macos.sh. */
static int open_tap(const char *dev_name, const char *peer_name)
{
    int fd = open_bpf(peer_name);
    if (fd < 0) return -1;
    g_ndrv_fd = open_ndrv(peer_name);
    if (g_ndrv_fd < 0) {
        free(g_bpf_buf);
        g_bpf_buf = NULL;
        g_bpf_buflen = 0;
        close(fd);
        return -1;
    }
    fprintf(stderr, "tap_bridge: attached to '%s' via peer '%s' (bpf=%d ndrv=%d buf=%zu)\n",
            dev_name, peer_name, fd, g_ndrv_fd, g_bpf_buflen);
    return fd;
}

static ssize_t tap_write(const void *frame, size_t len)
{
    ssize_t w;
    do { w = send(g_ndrv_fd, frame, len, 0); } while (w < 0 && errno == EINTR);
    return w;
}

/* Returns:
 *   > 0 : next frame's length copied into out
 *    -2 : buffered BPF records were skipped (truncated or > cap); return to select
 *     0 : EOF from read()
 *    -1 : error from read() (see errno) */
static ssize_t tap_read(uint8_t *out, size_t cap)
{
    if (g_bpf_off >= g_bpf_end) {
        ssize_t n = read(g_tap_fd, g_bpf_buf, g_bpf_buflen);
        if (n <= 0) return n;
        g_bpf_off = 0;
        g_bpf_end = (size_t)n;
    }
    while (g_bpf_off < g_bpf_end) {
        size_t remain = g_bpf_end - g_bpf_off;
        if (remain < sizeof(struct bpf_hdr)) {
            g_bpf_off = g_bpf_end;
            return -2;
        }
        const struct bpf_hdr *h = (const struct bpf_hdr *)(g_bpf_buf + g_bpf_off);
        size_t hdrlen = h->bh_hdrlen;
        size_t caplen = h->bh_caplen;
        if (hdrlen < sizeof(struct bpf_hdr) || hdrlen > remain || caplen > remain - hdrlen) {
            g_bpf_off = g_bpf_end;
            return -2;
        }
        const uint8_t *pkt = g_bpf_buf + g_bpf_off + hdrlen;
        size_t step = BPF_WORDALIGN(hdrlen + caplen);
        if (step == 0 || step > remain)
            g_bpf_off = g_bpf_end;
        else
            g_bpf_off += step;
        if (caplen == 0 || caplen != h->bh_datalen || caplen > cap)
            continue;
        memcpy(out, pkt, caplen);
        return (ssize_t)caplen;
    }
    return -2;
}

static int tap_has_buffered(void) { return g_bpf_off < g_bpf_end; }

#else /* Linux */

/* Open/attach to the TAP device
 * Creates or attaches to an existing TAP device for ethernet frame I/O.
 * IFF_NO_PI: no packet information header (we want raw ethernet frames) */
static int open_tap(const char *dev_name, const char *peer_name)
{
    (void)peer_name;
    struct ifreq ifr;
    int fd = open("/dev/net/tun", O_RDWR);
    if (fd < 0) { perror("open /dev/net/tun"); return -1; }

    memset(&ifr, 0, sizeof(ifr));
    ifr.ifr_flags = IFF_TAP | IFF_NO_PI;
    strncpy(ifr.ifr_name, dev_name, IFNAMSIZ - 1);

    if (ioctl(fd, TUNSETIFF, &ifr) < 0) {
        perror("ioctl TUNSETIFF");
        close(fd);
        return -1;
    }
    fprintf(stderr, "tap_bridge: attached to '%s' (fd=%d)\n", ifr.ifr_name, fd);
    return fd;
}

static ssize_t tap_write(const void *frame, size_t len)
{
    return write(g_tap_fd, frame, len);
}

static ssize_t tap_read(uint8_t *out, size_t cap)
{
    return read(g_tap_fd, out, cap);
}

static int tap_has_buffered(void) { return 0; }

#endif

/* Parse a non-negative numeric ID string strictly (unlike atoi, rejects junk). */
static int parse_id_str(const char *s, unsigned long *out)
{
    if (!s || !*s || *s < '0' || *s > '9') return -1;
    char *end = NULL;
    errno = 0;
    unsigned long v = strtoul(s, &end, 10);
    if (errno != 0 || !end || *end != '\0') return -1;
    *out = v;
    return 0;
}

/* When run as root through sudo (always the case on macOS), hand the FIFOs to
 * the invoking user: Wine runs as that user and must be able to open them,
 * and mkfifo's 0666 is cut down by root's umask. */
static void give_fifo_to_sudo_user(const char *path)
{
    const char *uid_s = getenv("SUDO_UID"), *gid_s = getenv("SUDO_GID");
    unsigned long uid_v = 0, gid_v = 0;
    if (geteuid() != 0 || parse_id_str(uid_s, &uid_v) < 0 || parse_id_str(gid_s, &gid_v) < 0)
        return;
    /* lchown: never follow a link someone else planted at this path. */
    if (lchown(path, (uid_t)uid_v, (gid_t)gid_v) < 0)
        fprintf(stderr, "tap_bridge: chown %s: %s\n", path, strerror(errno));
}

/* /tmp is world-writable and on macOS we are root: a symlink planted at one of
 * our fixed paths must never make us chown or write through it. mkfifo itself
 * refuses to follow links (EEXIST), so insist that it succeeded and that what
 * now sits at the path is our FIFO; the sticky bit then keeps anyone else from
 * swapping it out. Returns 0 on success. */
static int make_private_fifo(const char *path)
{
    struct stat st;
    unlink(path);
    if (mkfifo(path, 0600) < 0) {
        fprintf(stderr, "tap_bridge: mkfifo %s: %s\n", path, strerror(errno));
        return -1;
    }
    if (lstat(path, &st) < 0 || !S_ISFIFO(st.st_mode) || st.st_uid != geteuid()) {
        fprintf(stderr, "tap_bridge: %s is not our FIFO, refusing it\n", path);
        return -1;
    }
    give_fifo_to_sudo_user(path);
    return 0;
}

/* Create named pipes for communication with Wine driver
 * FIFO_B2D:       bridge-to-driver (TAP → Wine): bridge writes, driver reads
 * FIFO_D2B_HIGH:  driver-to-bridge high priority (Wine → TAP)
 * FIFO_D2B_LOW:   driver-to-bridge low priority (Wine → TAP) */
static int create_fifos(void)
{
    if (make_private_fifo(FIFO_B2D) < 0 ||
        make_private_fifo(FIFO_D2B_HIGH) < 0 ||
        make_private_fifo(FIFO_D2B_LOW) < 0)
        return -1;
    fprintf(stderr, "tap_bridge: FIFOs created: %s, %s, %s\n",
            FIFO_B2D, FIFO_D2B_HIGH, FIFO_D2B_LOW);
    return 0;
}

/* Read exactly n bytes; returns 0 on success, -1 on error or EOF.
 * For non-blocking fds an empty pipe (EAGAIN/EWOULDBLOCK) is reported as
 * -1 so callers can return to select instead of spinning. */
static int read_exact(int fd, void *buf, size_t n)
{
    size_t done = 0;
    int waited = 0;
    while (done < n) {
        ssize_t r = read(fd, (char *)buf + done, n - done);
        if (r < 0) {
            if (errno == EINTR)
                continue;
            /* The writer is mid-record (see wait_fifo): wait for the rest
             * rather than dropping the bytes already consumed. */
            if ((errno == EAGAIN || errno == EWOULDBLOCK) && done > 0) {
                if (wait_fifo(fd, 0, &waited) < 0) return -1;
                continue;
            }
            return -1;
        }
        /* Writer closed (the Wine side died). Say so in errno: callers read
         * EAGAIN as "drained", and a stale one here would spin forever on a
         * FIFO that select() keeps reporting readable at EOF. */
        if (r == 0) { errno = EPIPE; return -1; }
        done += (size_t)r;
    }
    return 0;
}

/* ── Minimal JSON helpers (no library dependency) ── */

static const char *json_find_key(const char *json, const char *key)
{
    char needle[64];
    snprintf(needle, sizeof(needle), "\"%s\"", key);
    const char *p = strstr(json, needle);
    if (!p) return NULL;
    p += strlen(needle);
    while (*p == ' ' || *p == '\t' || *p == ':' || *p == '\n' || *p == '\r') p++;
    return p;
}

static int json_bool(const char *json, const char *key, int defval)
{
    const char *p = json_find_key(json, key);
    if (!p) return defval;
    if (strncmp(p, "true", 4) == 0) return 1;
    if (strncmp(p, "false", 5) == 0) return 0;
    return defval;
}

static int json_str_array(const char *json, const char *key,
                          char *out, int max_out, int elem_size, int max_len)
{
    const char *p = json_find_key(json, key);
    if (!p || *p != '[') return 0;
    p++; /* skip '[' */
    int count = 0;
    while (count < max_out) {
        while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r' || *p == ',') p++;
        if (*p == ']' || *p == '\0') break;
        if (*p != '"') { p++; continue; }
        p++; /* skip opening quote */
        char *entry = out + (size_t)count * (size_t)elem_size;
        int i = 0;
        while (*p && *p != '"' && i < max_len - 1) entry[i++] = *p++;
        entry[i] = '\0';
        if (*p == '"') p++;
        count++;
    }
    return count;
}

/* Load filter config from JSON file. Caller must hold g_filter_lock in write mode.
 * File I/O is performed outside the lock; only the final memcpy into the live
 * filter config happens under the write lock, keeping reader latency minimal. */
static void load_filters_internal(void)
{
    struct stat st;
    if (lstat(FILTER_PATH, &st) != 0) {
        if (errno == ENOENT && filters_mtime != 0) {
            memset(&filters, 0, sizeof(filters));
            filters_mtime = 0;
            fprintf(stderr, "tap_bridge: filter file removed, cleared filters\n");
        }
        return;
    }
    if (st.st_mtime == filters_mtime) return;  /* unchanged */

    /* The bridge may run as root and /tmp is world-writable: read the filter
     * file only if it is a regular file (not a link) owned by our user. */
    int ffd = open(FILTER_PATH, O_RDONLY | O_NOFOLLOW);
    if (ffd < 0) return;
    struct stat fst;
    if (fstat(ffd, &fst) < 0) {
        close(ffd);
        return;
    }
    if (!S_ISREG(fst.st_mode) ||
        (fst.st_uid != geteuid() && fst.st_uid != g_owner_uid)) {
        if (fst.st_mtime != filters_mtime) {
            fprintf(stderr, "tap_bridge: ignoring %s (not a regular file owned by us)\n",
                    FILTER_PATH);
            filters_mtime = fst.st_mtime;
        }
        close(ffd);
        return;
    }
    FILE *f = fdopen(ffd, "r");
    if (!f) { close(ffd); return; }
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return; }
    long sz = ftell(f);
    if (sz <= 0 || sz > 65536) { fclose(f); return; }
    if (fseek(f, 0, SEEK_SET) != 0) { fclose(f); return; }
    char *buf = malloc((size_t)sz + 1);
    if (!buf) { fclose(f); return; }
    size_t rd = fread(buf, 1, (size_t)sz, f);
    fclose(f);
    if (rd != (size_t)sz) { free(buf); return; }
    buf[sz] = '\0';

    filter_cfg_t tmp;
    memset(&tmp, 0, sizeof(tmp));
    tmp.block_ips_enabled       = json_bool(buf, "block_ips_enabled", 0);
    tmp.block_macs_enabled      = json_bool(buf, "block_macs_enabled", 0);
    tmp.block_broadcast_enabled = json_bool(buf, "block_broadcast_enabled", 0);
    tmp.blocked_ips_count       = json_str_array(buf, "blocked_ips",
                                        (char *)tmp.blocked_ips, MAX_FILTERS, 48, 48);
    tmp.blocked_macs_count      = json_str_array(buf, "blocked_macs",
                                        (char *)tmp.blocked_macs, MAX_FILTERS, 18, 18);
    tmp.broadcast_block_ips_count = json_str_array(buf, "broadcast_block_ips",
                                        (char *)tmp.broadcast_block_ips, MAX_FILTERS, 48, 48);
    free(buf);

    filters_mtime = fst.st_mtime;
    memcpy(&filters, &tmp, sizeof(filters));
    fprintf(stderr, "tap_bridge: filters loaded (ip=%d/%d mac=%d/%d bcast=%d/%d)\n",
            filters.block_ips_enabled, filters.blocked_ips_count,
            filters.block_macs_enabled, filters.blocked_macs_count,
            filters.block_broadcast_enabled, filters.broadcast_block_ips_count);
}

/* Parse "A.B.C.D" into 4 bytes. Returns 0 on success. */
static int parse_ip(const char *s, uint8_t out[4])
{
    unsigned a, b, c, d;
    if (sscanf(s, "%u.%u.%u.%u", &a, &b, &c, &d) != 4) return -1;
    if (a > 255 || b > 255 || c > 255 || d > 255) return -1;
    out[0] = (uint8_t)a; out[1] = (uint8_t)b;
    out[2] = (uint8_t)c; out[3] = (uint8_t)d;
    return 0;
}

/* Parse "aa:bb:cc:dd:ee:ff" into 6 bytes. Returns 0 on success. */
static int parse_mac(const char *s, uint8_t out[6])
{
    unsigned m[6];
    if (sscanf(s, "%x:%x:%x:%x:%x:%x",
              &m[0], &m[1], &m[2], &m[3], &m[4], &m[5]) != 6) return -1;
    for (int i = 0; i < 6; i++) { if (m[i] > 255) return -1; out[i] = (uint8_t)m[i]; }
    return 0;
}

/* Check if an IPv4 address matches any entry in a filter list. */
static int ip_in_list(const uint8_t ip[4], const char list[][48], int count)
{
    for (int i = 0; i < count; i++) {
        uint8_t fip[4];
        if (parse_ip(list[i], fip) == 0 &&
            ip[0] == fip[0] && ip[1] == fip[1] && ip[2] == fip[2] && ip[3] == fip[3])
            return 1;
    }
    return 0;
}

/* Check if a MAC address matches any entry in a filter list. */
static int mac_in_list(const uint8_t mac[6], const char list[][18], int count)
{
    for (int i = 0; i < count; i++) {
        uint8_t fmac[6];
        if (parse_mac(list[i], fmac) == 0 &&
            memcmp(mac, fmac, 6) == 0)
            return 1;
    }
    return 0;
}

/*
 * should_drop_frame — decide whether a frame should be dropped.
 * direction: 0 = TAP→driver (outgoing), 1 = driver→TAP (incoming)
 * Returns: 0 = pass, 1 = drop
 *
 * Caller must hold g_filter_lock (read or write mode). drop_* counters are
 * updated atomically since both threads hold rdlock concurrently.
 */
static int should_drop_frame(const uint8_t *frame, uint16_t len, int direction)
{
    if (len < 14) return 0;  /* too short to be ethernet */

    /* ── Block MACs (both directions) ── */
    if (filters.block_macs_enabled && filters.blocked_macs_count > 0) {
        const uint8_t *dst_mac = frame;
        const uint8_t *src_mac = frame + 6;
        if (mac_in_list(src_mac, filters.blocked_macs, filters.blocked_macs_count) ||
            mac_in_list(dst_mac, filters.blocked_macs, filters.blocked_macs_count)) {
            unsigned long c = __atomic_add_fetch(&drop_mac, 1, __ATOMIC_RELAXED);
            if (c <= 5 || (c % 100) == 0)
                fprintf(stderr, "tap_bridge: DROP mac #%lu (dir=%s)\n", c,
                        direction ? "drv→TAP" : "TAP→drv");
            return 1;
        }
    }

    /* Must be IPv4 for IP-based checks */
    if (len < 34 || frame[12] != 0x08 || frame[13] != 0x00) return 0;

    /* Validate IPv4 header: version==4 and IHL>=5 (min 20-byte header) */
    uint8_t ip_ver_ihl = frame[14];
    if ((ip_ver_ihl >> 4) != 4 || (ip_ver_ihl & 0x0F) < 5) return 0;

    /* Validate IP total length fits within the frame payload */
    uint16_t ip_total_len = (uint16_t)(((uint16_t)frame[16] << 8) | frame[17]);
    if (ip_total_len < 20 || ip_total_len > (len - 14)) return 0;

    const uint8_t *src_ip = frame + 26;
    const uint8_t *dst_ip = frame + 30;

    /* ── Block IPs (both directions) ── */
    if (filters.block_ips_enabled && filters.blocked_ips_count > 0) {
        if (ip_in_list(src_ip, filters.blocked_ips, filters.blocked_ips_count) ||
            ip_in_list(dst_ip, filters.blocked_ips, filters.blocked_ips_count)) {
            unsigned long c = __atomic_add_fetch(&drop_ip, 1, __ATOMIC_RELAXED);
            if (c <= 5 || (c % 100) == 0)
                fprintf(stderr, "tap_bridge: DROP ip #%lu (dir=%s, src=%u.%u.%u.%u)\n",
                        c, direction ? "drv→TAP" : "TAP→drv",
                        src_ip[0], src_ip[1], src_ip[2], src_ip[3]);
            return 1;
        }
    }

    /* ── Block Broadcast (incoming only: driver→TAP) ── */
    if (direction == 1 &&
        filters.block_broadcast_enabled && filters.broadcast_block_ips_count > 0) {
        /* Must be UDP */
        if (frame[23] != 17) return 0;

        /* Check if src or dst IP is in broadcast block list */
        if (ip_in_list(src_ip, filters.broadcast_block_ips, filters.broadcast_block_ips_count) ||
            ip_in_list(dst_ip, filters.broadcast_block_ips, filters.broadcast_block_ips_count)) {
            /* Check UDP port 4445 (src or dst) */
            uint8_t ihl = (uint8_t)((frame[14] & 0x0F) * 4);
            if (len < (uint16_t)(14 + ihl + 8)) return 0;  /* too short for UDP hdr */
            const uint8_t *udp_hdr = frame + 14 + ihl;
            uint16_t src_port = (uint16_t)(((uint16_t)udp_hdr[0] << 8) | udp_hdr[1]);
            uint16_t dst_port = (uint16_t)(((uint16_t)udp_hdr[2] << 8) | udp_hdr[3]);
            if (src_port == 4445 || dst_port == 4445) {
                unsigned long c = __atomic_add_fetch(&drop_bcast, 1, __ATOMIC_RELAXED);
                if (c <= 5 || (c % 100) == 0)
                    fprintf(stderr, "tap_bridge: DROP bcast #%lu (ip=%u.%u.%u.%u port=%u/%u)\n",
                            c, src_ip[0], src_ip[1], src_ip[2], src_ip[3],
                            src_port, dst_port);
                return 1;
            }
        }
    }

    return 0;
}

/* Detect local TAP IP so we don't cache our own MAC */
static void detect_local_ip(const char *ifname)
{
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return;
    struct ifreq ifr;
    memset(&ifr, 0, sizeof(ifr));
    strncpy(ifr.ifr_name, ifname, IFNAMSIZ - 1);
    if (ioctl(fd, SIOCGIFADDR, &ifr) == 0) {
        struct sockaddr_in *sin = (struct sockaddr_in *)&ifr.ifr_addr;
        memcpy(g_local_ip, &sin->sin_addr.s_addr, 4);
        g_have_local_ip = 1;
        fprintf(stderr, "tap_bridge: local IP %u.%u.%u.%u\n",
                g_local_ip[0], g_local_ip[1], g_local_ip[2], g_local_ip[3]);
    }
    close(fd);
}

/* Learn the TAP's own MAC (see g_tap_mac). */
static void detect_tap_mac(const char *ifname)
{
#ifdef __APPLE__
    struct ifaddrs *ifa_list, *ifa;
    if (getifaddrs(&ifa_list) != 0) return;
    for (ifa = ifa_list; ifa; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_LINK ||
            strcmp(ifa->ifa_name, ifname) != 0)
            continue;
        const struct sockaddr_dl *sdl = (const struct sockaddr_dl *)ifa->ifa_addr;
        if (sdl->sdl_alen == 6) {
            memcpy(g_tap_mac, LLADDR(sdl), 6);
            g_have_tap_mac = 1;
        }
        break;
    }
    freeifaddrs(ifa_list);
#else
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return;
    struct ifreq ifr;
    memset(&ifr, 0, sizeof(ifr));
    strncpy(ifr.ifr_name, ifname, IFNAMSIZ - 1);
    if (ioctl(fd, SIOCGIFHWADDR, &ifr) == 0) {
        memcpy(g_tap_mac, ifr.ifr_hwaddr.sa_data, 6);
        g_have_tap_mac = 1;
    }
    close(fd);
#endif
    if (g_have_tap_mac)
        fprintf(stderr, "tap_bridge: TAP MAC %02x:%02x:%02x:%02x:%02x:%02x\n",
                g_tap_mac[0], g_tap_mac[1], g_tap_mac[2],
                g_tap_mac[3], g_tap_mac[4], g_tap_mac[5]);
}

/* Inject a gratuitous ARP reply into the TAP device so the Linux kernel
 * learns the IP-MAC mapping immediately, without needing to send its own
 * ARP request through the tunnel (which takes ~1-2s and drops the first ping).
 * Caller must hold g_arp_lock. */
static void inject_gratuitous_arp(const uint8_t ip[4], const uint8_t mac[6])
{
    if (g_tap_fd < 0) return;
#ifdef __APPLE__
    if (g_ndrv_fd < 0) return;
#endif

    uint8_t garp[60];
    memset(garp, 0, sizeof(garp));

    /* Ethernet header: broadcast destination */
    memset(garp, 0xFF, 6);           /* dst = broadcast */
    memcpy(garp + 6, mac, 6);        /* src = announced MAC */
    garp[12] = 0x08; garp[13] = 0x06; /* ARP */

    /* ARP payload */
    garp[14] = 0x00; garp[15] = 0x01; /* HTYPE = Ethernet */
    garp[16] = 0x08; garp[17] = 0x00; /* PTYPE = IPv4 */
    garp[18] = 6;                      /* HLEN */
    garp[19] = 4;                      /* PLEN */
    garp[20] = 0x00; garp[21] = 0x02; /* opcode = reply */
    memcpy(garp + 22, mac, 6);        /* sender MAC */
    memcpy(garp + 28, ip, 4);         /* sender IP */
    memcpy(garp + 32, mac, 6);        /* target MAC */
    memcpy(garp + 38, ip, 4);         /* target IP */

    if (tap_write(garp, 60) == 60) {
        g_arp_replies_sent++;
        fprintf(stderr, "tap_bridge: gratuitous ARP for %u.%u.%u.%u -> "
                "%02x:%02x:%02x:%02x:%02x:%02x\n",
                ip[0], ip[1], ip[2], ip[3],
                mac[0], mac[1], mac[2], mac[3], mac[4], mac[5]);
    }
}

/* Caller must hold g_arp_lock. */
static void arp_cache_update(const uint8_t ip[4], const uint8_t mac[6])
{
    /* Ignore invalid / non-unicast sender entries (e.g. RFC 5227 ARP probes 0.0.0.0). */
    if ((ip[0] == 0 && ip[1] == 0 && ip[2] == 0 && ip[3] == 0) ||
        (ip[0] >= 224) || (mac[0] & 0x01))
        return;
    if (g_have_local_ip && memcmp(ip, g_local_ip, 4) == 0) return;
    /* The host itself: answering its own ARP probes would look like an
     * address conflict to it. */
    if (g_have_tap_mac && memcmp(mac, g_tap_mac, 6) == 0) return;

    time_t now = time(NULL);

    /* Update existing entry */
    for (int i = 0; i < g_arp_cache_count; i++) {
        if (g_arp_cache[i].valid && memcmp(g_arp_cache[i].ip, ip, 4) == 0) {
            memcpy(g_arp_cache[i].mac, mac, 6);
            g_arp_cache[i].last_seen = now;
            return;
        }
    }

    /* Reuse expired slot */
    for (int i = 0; i < g_arp_cache_count; i++) {
        if (!g_arp_cache[i].valid ||
            (now - g_arp_cache[i].last_seen) > ARP_CACHE_TTL_SEC) {
            memcpy(g_arp_cache[i].ip, ip, 4);
            memcpy(g_arp_cache[i].mac, mac, 6);
            g_arp_cache[i].last_seen = now;
            g_arp_cache[i].valid = 1;
            g_arp_snooped++;
            inject_gratuitous_arp(ip, mac);
            return;
        }
    }

    /* Append if room */
    if (g_arp_cache_count < ARP_CACHE_SIZE) {
        int i = g_arp_cache_count++;
        memcpy(g_arp_cache[i].ip, ip, 4);
        memcpy(g_arp_cache[i].mac, mac, 6);
        g_arp_cache[i].last_seen = now;
        g_arp_cache[i].valid = 1;
        g_arp_snooped++;
        inject_gratuitous_arp(ip, mac);
        return;
    }

    /* Overwrite oldest */
    int oldest = 0;
    for (int i = 1; i < ARP_CACHE_SIZE; i++) {
        if (g_arp_cache[i].last_seen < g_arp_cache[oldest].last_seen)
            oldest = i;
    }
    memcpy(g_arp_cache[oldest].ip, ip, 4);
    memcpy(g_arp_cache[oldest].mac, mac, 6);
    g_arp_cache[oldest].last_seen = now;
    g_arp_cache[oldest].valid = 1;
    g_arp_snooped++;
    inject_gratuitous_arp(ip, mac);
}

/* Caller must hold g_arp_lock. */
static int arp_cache_lookup(const uint8_t ip[4], uint8_t out_mac[6])
{
    time_t now = time(NULL);
    for (int i = 0; i < g_arp_cache_count; i++) {
        if (g_arp_cache[i].valid && memcmp(g_arp_cache[i].ip, ip, 4) == 0) {
            if ((now - g_arp_cache[i].last_seen) <= ARP_CACHE_TTL_SEC) {
                memcpy(out_mac, g_arp_cache[i].mac, 6);
                return 1;
            }
            g_arp_cache[i].valid = 0;
        }
    }
    return 0;
}

/* If frame is an ARP request whose target IP is in cache, inject reply into the TAP.
 * Caller must hold g_arp_lock. */
static int try_arp_reply(const uint8_t *frame, uint16_t len)
{
    if (len < 42) return 0;
    if (frame[12] != 0x08 || frame[13] != 0x06) return 0;  /* not ARP */
    if (frame[20] != 0x00 || frame[21] != 0x01) return 0;  /* not request */

    const uint8_t *target_ip = frame + 38;
    uint8_t cached_mac[6];
    if (!arp_cache_lookup(target_ip, cached_mac)) return 0;

    uint8_t reply[60];
    memset(reply, 0, sizeof(reply));

    /* Ethernet header */
    memcpy(reply, frame + 6, 6);        /* dest = requester MAC */
    memcpy(reply + 6, cached_mac, 6);   /* src = cached target MAC */
    reply[12] = 0x08; reply[13] = 0x06; /* ARP ethertype */

    /* ARP payload */
    reply[14] = 0x00; reply[15] = 0x01; /* HTYPE = Ethernet */
    reply[16] = 0x08; reply[17] = 0x00; /* PTYPE = IPv4 */
    reply[18] = 6;                      /* HLEN */
    reply[19] = 4;                      /* PLEN */
    reply[20] = 0x00; reply[21] = 0x02; /* opcode = reply */
    memcpy(reply + 22, cached_mac, 6);  /* sender MAC */
    memcpy(reply + 28, target_ip, 4);   /* sender IP */
    memcpy(reply + 32, frame + 6, 6);   /* target MAC = requester */
    memcpy(reply + 38, frame + 28, 4);  /* target IP = requester IP */

    if (tap_write(reply, 60) == 60) {
        g_arp_replies_sent++;
        if (g_arp_replies_sent <= 5 || (g_arp_replies_sent % 50) == 0)
            fprintf(stderr, "tap_bridge: ARP reply #%lu for %u.%u.%u.%u\n",
                    g_arp_replies_sent,
                    target_ip[0], target_ip[1], target_ip[2], target_ip[3]);
        return 1;
    }
    return 0;
}

/* Process one driver-to-bridge frame: snoop ARP/IP, filter, write to TAP,
 * replicate multicast. On success returns 0 and writes the frame length into
 * *out_len. Returns -1 on fatal read error/EOF; returns 0 with *out_len=0 when
 * the non-blocking pipe is momentarily empty (EAGAIN). */
static int process_incoming_frame(int fd, uint8_t *buf, uint16_t *out_len)
{
    *out_len = 0;

    uint16_t len;
    if (read_exact(fd, &len, 2) < 0) {
        /* EAGAIN/EWOULDBLOCK means the pipe was drained; EOF/error is fatal. */
        if (errno == EAGAIN || errno == EWOULDBLOCK)
            return 0;
        return -1;
    }
    if (len > RELAY_BUF_MAX) {
        fprintf(stderr, "tap_bridge: corrupt frame len %u > %d\n", len, RELAY_BUF_MAX);
        return -1;
    }
    if (read_exact(fd, buf, len) < 0)
        return -1;

    *out_len = len;

    /* ARP snooping under arp_lock. */
    pthread_mutex_lock(&g_arp_lock);
    if (len >= 34 && buf[12] == 0x08 && buf[13] == 0x00)
        arp_cache_update(buf + 26, buf + 6);
    if (len >= 42 && buf[12] == 0x08 && buf[13] == 0x06)
        arp_cache_update(buf + 28, buf + 22);
    pthread_mutex_unlock(&g_arp_lock);

    /* Filter check under read lock. */
    pthread_rwlock_rdlock(&g_filter_lock);
    int drop = should_drop_frame(buf, len, 1);
    pthread_rwlock_unlock(&g_filter_lock);
    if (drop)
        return 0;

    if (tap_write(buf, len) != (ssize_t)len) {
        /* A full queue or a frame the interface won't take is a lost packet,
         * as on a real NIC, not a reason to stop: macOS's NDRV send reports
         * ENOBUFS whenever feth's output queue overflows during a burst. */
        if (errno == EAGAIN || errno == EWOULDBLOCK || errno == ENOBUFS ||
            errno == ENOMEM || errno == EMSGSIZE || errno == ENETDOWN ||
            errno == EHOSTUNREACH || errno == EINTR) {
            static unsigned long tap_drops = 0;
            if (++tap_drops <= 5 || (tap_drops % 1000) == 0)
                fprintf(stderr, "tap_bridge: TAP write dropped frame #%lu (%u bytes): %s\n",
                        tap_drops, len, strerror(errno));
            return 0;
        }
        perror("tap_bridge: write to TAP");
        __atomic_store_n(&running, 0, __ATOMIC_SEQ_CST);
        return -1;
    }

    replicate_mcast_to_bcast(g_tap_fd, buf, len, 0);
    return 0;
}

/* Incoming thread: driver → TAP (high + low priority FIFOs).
 * Never blocks on the outgoing b2d FIFO, so a slow/stalled Wine driver cannot
 * delay frames entering the Linux TAP. */
static void *incoming_thread(void *arg)
{
    (void)arg;
    uint8_t buf[RELAY_BUF_MAX];
    int maxfd = (g_d2b_high_fd > g_d2b_low_fd) ? g_d2b_high_fd : g_d2b_low_fd;

    struct timespec last_low_attempt = {0};
    int have_last_low_attempt = 0;

    int fatal = 0;
    while (__atomic_load_n(&running, __ATOMIC_RELAXED) && !fatal) {
        fd_set rfds;
        FD_ZERO(&rfds);
        FD_SET(g_d2b_high_fd, &rfds);
        FD_SET(g_d2b_low_fd, &rfds);

        struct timeval tv = { .tv_sec = 0, .tv_usec = 200000 };  /* 200ms */
        int ret = select(maxfd + 1, &rfds, NULL, NULL, &tv);
        if (ret < 0) {
            if (errno == EINTR) continue;
            perror("tap_bridge: incoming select");
            break;
        }

        /* HIGH pipe: drain completely before touching low. */
        if (FD_ISSET(g_d2b_high_fd, &rfds)) {
            while (__atomic_load_n(&running, __ATOMIC_RELAXED)) {
                uint16_t len = 0;
                int rc = process_incoming_frame(g_d2b_high_fd, buf, &len);
                if (rc < 0) { fatal = 1; break; }
                if (len == 0)
                    break;  /* drained */
                g_drv_to_tap_high++;
                if (g_drv_to_tap_high <= 5 || (g_drv_to_tap_high % 100) == 0)
                    fprintf(stderr, "tap_bridge: drv→TAP(high) #%lu (%u bytes)\n",
                            g_drv_to_tap_high, len);
            }
        }
        if (fatal) break;

        /* LOW pipe: one frame, with a starvation guard. */
        int low_ready = FD_ISSET(g_d2b_low_fd, &rfds);
        int force_low = 0;
        if (!low_ready && have_last_low_attempt) {
            struct timespec now;
            clock_gettime(CLOCK_MONOTONIC, &now);
            long long us = (now.tv_sec - last_low_attempt.tv_sec) * 1000000LL
                         + (now.tv_nsec - last_low_attempt.tv_nsec) / 1000LL;
            if (us >= LOW_DRAIN_INTERVAL_US)
                force_low = 1;
        }

        if (low_ready || force_low) {
            clock_gettime(CLOCK_MONOTONIC, &last_low_attempt);
            have_last_low_attempt = 1;
            uint16_t len = 0;
            if (process_incoming_frame(g_d2b_low_fd, buf, &len) < 0) {
                fatal = 1;
                break;
            }
            if (len > 0) {
                g_drv_to_tap_low++;
                if (g_drv_to_tap_low <= 5 || (g_drv_to_tap_low % 100) == 0)
                    fprintf(stderr, "tap_bridge: drv→TAP(low) #%lu (%u bytes)\n",
                            g_drv_to_tap_low, len);
            }
        }
    }

    __atomic_store_n(&running, 0, __ATOMIC_SEQ_CST);
    return NULL;
}

static void *outgoing_thread(void *arg)
{
    (void)arg;
    uint8_t buf[RELAY_BUF_MAX];
    struct timespec last_filter_check = {0};

    pthread_rwlock_wrlock(&g_filter_lock);
    load_filters_internal();
    pthread_rwlock_unlock(&g_filter_lock);
    clock_gettime(CLOCK_MONOTONIC, &last_filter_check);

    while (__atomic_load_n(&running, __ATOMIC_RELAXED)) {
        if (retry_ring_flush() < 0) {
            fprintf(stderr, "tap_bridge: b2d write failed (retry flush)\n");
            __atomic_store_n(&running, 0, __ATOMIC_SEQ_CST);
            break;
        }

        /* Periodically reload filters even during continuous traffic. */
        {
            struct timespec now;
            clock_gettime(CLOCK_MONOTONIC, &now);
            if (now.tv_sec - last_filter_check.tv_sec >= 1) {
                last_filter_check = now;
                pthread_rwlock_wrlock(&g_filter_lock);
                load_filters_internal();
                pthread_rwlock_unlock(&g_filter_lock);
            }
        }

        /* Frames left over from the last BPF read (macOS) need no select. */
        if (!tap_has_buffered()) {
            int has_backlog = __atomic_load_n(&g_retry_head, __ATOMIC_RELAXED) !=
                              __atomic_load_n(&g_retry_tail, __ATOMIC_RELAXED);
            fd_set rfds, wfds;
            FD_ZERO(&rfds);
            FD_SET(g_tap_fd, &rfds);
            int maxfd = g_tap_fd;
            if (has_backlog) {
                /* Watch b2d writability so queued frames flush immediately (~0ms)
                 * instead of stalling up to 1s when macOS's 64 KiB pipe fills. */
                FD_ZERO(&wfds);
                FD_SET(g_b2d_fd, &wfds);
                if (g_b2d_fd > maxfd) maxfd = g_b2d_fd;
            }

            struct timeval tv = { .tv_sec = 1, .tv_usec = 0 };
            int ret = select(maxfd + 1, &rfds, has_backlog ? &wfds : NULL, NULL, &tv);
            if (ret < 0) {
                if (errno == EINTR) continue;
                perror("tap_bridge: outgoing select");
                __atomic_store_n(&running, 0, __ATOMIC_SEQ_CST);
                break;
            }
            if (ret == 0)
                continue;

            if (has_backlog && FD_ISSET(g_b2d_fd, &wfds)) {
                if (retry_ring_flush() < 0) {
                    fprintf(stderr, "tap_bridge: b2d write failed (retry flush)\n");
                    __atomic_store_n(&running, 0, __ATOMIC_SEQ_CST);
                    break;
                }
            }

            if (!FD_ISSET(g_tap_fd, &rfds))
                continue;
        }

        ssize_t n = tap_read(buf, sizeof(buf));
        if (n == -2)
            continue;  /* skipped truncated/oversized BPF frame */
        if (n == 0) {
            fprintf(stderr, "tap_bridge: TAP/BPF EOF — exiting\n");
            __atomic_store_n(&running, 0, __ATOMIC_SEQ_CST);
            break;
        }
        if (n < 0) {
            if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)
                continue;
            perror("tap_bridge: read TAP");
            __atomic_store_n(&running, 0, __ATOMIC_SEQ_CST);
            break;
        }

        uint16_t len = (uint16_t)n;

        pthread_mutex_lock(&g_arp_lock);
        if (len >= 42 && buf[12] == 0x08 && buf[13] == 0x06)
            arp_cache_update(buf + 28, buf + 22);
        try_arp_reply(buf, len);
        pthread_mutex_unlock(&g_arp_lock);

        pthread_rwlock_rdlock(&g_filter_lock);
        int drop = should_drop_frame(buf, len, 0);
        pthread_rwlock_unlock(&g_filter_lock);
        if (drop)
            continue;

        uint8_t combined[2 + RELAY_BUF_MAX];
        combined[0] = (uint8_t)(len & 0xFF);
        combined[1] = (uint8_t)((len >> 8) & 0xFF);
        memcpy(combined + 2, buf, len);
        uint16_t total_len = (uint16_t)(2 + len);

        /* Frames still queued from an earlier EAGAIN go first: writing this
         * one past them would reorder TCP segments (dup-ACKs, retransmits,
         * stutter) — common on macOS, whose 64 KiB pipes can't be enlarged. */
        int backlog = __atomic_load_n(&g_retry_head, __ATOMIC_RELAXED) !=
                      __atomic_load_n(&g_retry_tail, __ATOMIC_RELAXED);
        if (backlog) {
            if (retry_ring_push(combined, total_len) < 0)
                fprintf(stderr, "tap_bridge: retry ring full, dropped outgoing frame (%u bytes)\n", len);
            continue;  /* replicas would overtake the backlog too */
        }

        if (write_exact(g_b2d_fd, combined, total_len) < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                if (retry_ring_push(combined, total_len) < 0) {
                    fprintf(stderr, "tap_bridge: retry ring full, dropped outgoing frame (%u bytes)\n", len);
                }
            } else {
                fprintf(stderr, "tap_bridge: b2d write failed\n");
                __atomic_store_n(&running, 0, __ATOMIC_SEQ_CST);
                break;
            }
        } else {
            g_tap_to_drv++;
            if (g_tap_to_drv <= 5 || (g_tap_to_drv % 100) == 0)
                fprintf(stderr, "tap_bridge: TAP→drv #%lu (%d bytes)\n", g_tap_to_drv, (int)n);
            replicate_mcast_to_bcast(g_b2d_fd, buf, len, 1);
        }
    }

    __atomic_store_n(&running, 0, __ATOMIC_SEQ_CST);
    return NULL;
}

static void cleanup_tap_resources(void)
{
    if (g_tap_fd >= 0) { close(g_tap_fd); g_tap_fd = -1; }
#ifdef __APPLE__
    if (g_ndrv_fd >= 0) { close(g_ndrv_fd); g_ndrv_fd = -1; }
    free(g_bpf_buf);
    g_bpf_buf = NULL;
    g_bpf_buflen = 0;
#endif
}

static void unlink_fifos(void)
{
    unlink(FIFO_B2D);
    unlink(FIFO_D2B_HIGH);
    unlink(FIFO_D2B_LOW);
}

int main(int argc, char *argv[])
{
    const char *dev_name = argc > 1 ? argv[1] : TAP_DEV_NAME;
#ifdef __APPLE__
    const char *peer_name = argc > 2 ? argv[2] : TAP_PEER_NAME;
#else
    const char *peer_name = NULL;
#endif

    /* Use sigaction without SA_RESTART so blocking read()/open() wake promptly. */
    {
        struct sigaction sa;
        memset(&sa, 0, sizeof(sa));
        sa.sa_handler = sig_handler;
        sigemptyset(&sa.sa_mask);
        sigaction(SIGINT, &sa, NULL);
        sigaction(SIGTERM, &sa, NULL);
        signal(SIGPIPE, SIG_IGN);
    }

    /* Attach to existing TAP (created by run.sh with ip tuntap add, or the
     * feth pair created by run_macos.sh) */
    int tap_fd = open_tap(dev_name, peer_name);
    if (tap_fd < 0) return 1;
    g_tap_fd = tap_fd;

    detect_local_ip(dev_name);
    detect_tap_mac(dev_name);

    {
        unsigned long uid_v = 0;
        const char *sudo_uid = getenv("SUDO_UID");
        g_owner_uid = (geteuid() == 0 && parse_id_str(sudo_uid, &uid_v) == 0)
                      ? (uid_t)uid_v : geteuid();
    }

    /* Create FIFOs */
    if (create_fifos() < 0) { cleanup_tap_resources(); return 1; }

    fprintf(stderr, "tap_bridge: opening FIFOs (will block until driver connects)...\n");

    /* Open the d2b read ends first (non-blocking) so the driver can open the
     * matching write ends without blocking when it starts up. */
    int d2b_high_fd = open(FIFO_D2B_HIGH, O_RDONLY | O_NONBLOCK | O_NOFOLLOW);
    if (d2b_high_fd < 0) { perror("open d2b_high"); unlink_fifos(); cleanup_tap_resources(); return 1; }
#ifdef F_SETPIPE_SZ  /* Linux only; macOS pipes grow to 64 KiB on their own */
    if (fcntl(d2b_high_fd, F_SETPIPE_SZ, 256 * 1024) < 0)
        perror("tap_bridge: fcntl high pipe size");
#endif

    int d2b_low_fd = open(FIFO_D2B_LOW, O_RDONLY | O_NONBLOCK | O_NOFOLLOW);
    if (d2b_low_fd < 0) { perror("open d2b_low"); close(d2b_high_fd); unlink_fifos(); cleanup_tap_resources(); return 1; }
#ifdef F_SETPIPE_SZ
    if (fcntl(d2b_low_fd, F_SETPIPE_SZ, 1024 * 1024) < 0)
        perror("tap_bridge: fcntl low pipe size");
#endif

    int b2d_fd = open(FIFO_B2D, O_WRONLY | O_NOFOLLOW);
    if (b2d_fd < 0) { perror("open b2d"); close(d2b_high_fd); close(d2b_low_fd); unlink_fifos(); cleanup_tap_resources(); return 1; }
    int flags = fcntl(b2d_fd, F_GETFL, 0);
    if (flags >= 0) fcntl(b2d_fd, F_SETFL, flags | O_NONBLOCK);

    g_d2b_high_fd = d2b_high_fd;
    g_d2b_low_fd = d2b_low_fd;
    g_b2d_fd = b2d_fd;

    fprintf(stderr, "tap_bridge: FIFOs connected! Relaying frames (dual-thread).\n");

    pthread_t in_thr, out_thr;
    if (pthread_create(&out_thr, NULL, outgoing_thread, NULL) != 0) {
        perror("pthread_create outgoing");
        close(d2b_low_fd);
        close(d2b_high_fd);
        close(b2d_fd);
        unlink_fifos();
        cleanup_tap_resources();
        return 1;
    }
    if (pthread_create(&in_thr, NULL, incoming_thread, NULL) != 0) {
        perror("pthread_create incoming");
        __atomic_store_n(&running, 0, __ATOMIC_SEQ_CST);
        pthread_join(out_thr, NULL);
        close(d2b_low_fd);
        close(d2b_high_fd);
        close(b2d_fd);
        unlink_fifos();
        cleanup_tap_resources();
        return 1;
    }

    /* Wait for either thread to exit (error or shutdown). */
    pthread_join(in_thr, NULL);
    pthread_join(out_thr, NULL);

    fprintf(stderr, "tap_bridge: shutting down (TAP→drv=%lu, drv→TAP high=%lu low=%lu, drops: ip=%lu mac=%lu bcast=%lu, arp: snooped=%lu replies=%lu)\n",
            g_tap_to_drv, g_drv_to_tap_high, g_drv_to_tap_low,
            __atomic_load_n(&drop_ip, __ATOMIC_RELAXED),
            __atomic_load_n(&drop_mac, __ATOMIC_RELAXED),
            __atomic_load_n(&drop_bcast, __ATOMIC_RELAXED),
            g_arp_snooped, g_arp_replies_sent);

    close(d2b_low_fd);
    close(d2b_high_fd);
    close(b2d_fd);
    unlink_fifos();
    cleanup_tap_resources();
    return 0;
}
