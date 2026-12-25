/*
 * netsh_wrapper.exe - Replaces Wine's stub netsh.exe
 * Intercepts "interface ip add address" commands and executes
 * them on the Linux TAP device via system().
 *
 * Build:
 *   i686-w64-mingw32-gcc -o netsh.exe netsh_wrapper.c -mconsole
 */

#include <windows.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <stdarg.h>

#define NETSH_CMD_DELAY_MS    1500
#define NETSH_ENABLE_DELAY_MS  500

/* The parsed address is interpolated into a shell command run as root by the
 * relay (run.sh: sudo sh -c). Validate it strictly at this trust boundary so no
 * shell metacharacter can ever reach the relay, regardless of what the service
 * hands us. IPv4: exactly four 0-255 octets. IPv6: hex digits and ':' only. */
static int valid_ipv4(const char *s, unsigned *out_u32) {
    int octets = 0;
    unsigned packed = 0;
    while (octets < 4) {
        unsigned val = 0;
        int digits = 0;
        while (*s >= '0' && *s <= '9') {
            val = val * 10u + (unsigned)(*s - '0');
            digits++;
            s++;
            if (val > 255u || digits > 3) return 0;
        }
        if (digits == 0) return 0;
        packed = (packed << 8) | val;
        octets++;
        if (octets < 4) { if (*s != '.') return 0; s++; }
    }
    if (*s != '\0' || octets != 4) return 0;
    if (out_u32) *out_u32 = packed;
    return 1;
}

/* Convert a dotted IPv4 netmask to a CIDR prefix length (0..32), or -1 if invalid. */
static int mask_to_cidr(const char *mask_str) {
    unsigned m = 0;
    if (!mask_str || !valid_ipv4(mask_str, &m)) return -1;
    /* Contiguous 1-bits followed by 0-bits: ~m + 1 must be a power of 2 (or 0). */
    unsigned inv = ~m;
    if ((inv & (inv + 1u)) != 0) return -1;
    int cidr = 0;
    while (m & 0x80000000u) { cidr++; m <<= 1; }
    return cidr;
}

static int valid_ipv6_addr(const char *s) {
    if (!s || !*s) return 0;
    size_t len = strlen(s);
    if (len < 2 || len > 39) return 0;
    int colons = 0, dbl_colon = 0, hex_run = 0, total_hex = 0;
    for (size_t i = 0; i < len; i++) {
        char c = s[i];
        int is_hex = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') ||
                     (c >= 'A' && c <= 'F');
        if (is_hex) {
            if (++hex_run > 4) return 0;
            total_hex++;
        } else if (c == ':') {
            colons++;
            if (i + 1 < len && s[i + 1] == ':') {
                if (++dbl_colon > 1) return 0;
                if (i + 2 < len && s[i + 2] == ':') return 0; /* ":::" */
                i++;
                colons++;
            } else if (i == 0 || i + 1 == len) {
                return 0; /* leading or trailing single ':' */
            }
            hex_run = 0;
        } else {
            return 0;
        }
    }
    return (colons >= 2) && (total_hex > 0 || dbl_colon == 1);
}

/* Extract the whitespace-delimited value following key (e.g. "addr=") without
 * mutating cmdline, so later keys (like "mask=") are never truncated away. */
static int extract_param(const char *cmdline, const char *key, char *out, size_t outsz) {
    const char *p = strstr(cmdline, key);
    if (!p) return 0;
    p += strlen(key);
    size_t n = 0;
    while (p[n] && p[n] != ' ' && p[n] != '\t' && p[n] != '\r' && p[n] != '\n') {
        if (n + 1 >= outsz) return 0;
        out[n] = p[n];
        n++;
    }
    out[n] = '\0';
    return n > 0;
}

/* Convert wide string arg to narrow */
static char *to_narrow(const WCHAR *w) {
    int len = WideCharToMultiByte(CP_UTF8, 0, w, -1, NULL, 0, NULL, NULL);
    char *buf = malloc(len + 1);
    if (!buf) return NULL;
    WideCharToMultiByte(CP_UTF8, 0, w, -1, buf, len + 1, NULL, NULL);
    return buf;
}

static void spy_log(const char *fmt, ...) {
    WCHAR log_path[MAX_PATH];
    DWORD n = GetEnvironmentVariableW(L"RVPN_NETSH_LOG", log_path, MAX_PATH);
    const WCHAR *path = (n > 0 && n < MAX_PATH) ? log_path : L"Z:\\tmp\\radmin_netsh_all.log";
    FILE *f = _wfopen(path, L"a");
    if (f) {
        SYSTEMTIME st;
        GetLocalTime(&st);
        fprintf(f, "[%02d:%02d:%02d.%03d] ", st.wHour, st.wMinute, st.wSecond, st.wMilliseconds);
        va_list ap;
        va_start(ap, fmt);
        vfprintf(f, fmt, ap);
        va_end(ap);
        fprintf(f, "\n");
        fclose(f);
    }
}

/* Deliver a command line to the host relay.
 * When RVPN_CMD_DIR is set (macOS private 0700 dir), write a unique temp file
 * and atomically rename it to cmd.<pid>.<tick> so the relay never reads a
 * partial file and no other local user can tamper with /tmp.
 * Otherwise (Linux), append to Z:\tmp\radmin_netsh_cmd for compatibility. */
static int emit_relay_cmd(const char *line) {
    WCHAR cmd_dir[MAX_PATH];
    DWORD n = GetEnvironmentVariableW(L"RVPN_CMD_DIR", cmd_dir, MAX_PATH);
    if (n > 0 && n < MAX_PATH - 48) {
        static DWORD seq = 0;
        DWORD pid = GetCurrentProcessId();
        DWORD tick = GetTickCount();
        DWORD s = ++seq;
        WCHAR tmp_path[MAX_PATH], dst_path[MAX_PATH];
        _snwprintf(tmp_path, MAX_PATH - 1, L"%ls\\tmp.%010lu.%010lu.%lu",
                   cmd_dir, (unsigned long)tick, (unsigned long)pid, (unsigned long)s);
        tmp_path[MAX_PATH - 1] = L'\0';
        _snwprintf(dst_path, MAX_PATH - 1, L"%ls\\cmd.%010lu.%010lu.%lu",
                   cmd_dir, (unsigned long)tick, (unsigned long)pid, (unsigned long)s);
        dst_path[MAX_PATH - 1] = L'\0';
        FILE *f = _wfopen(tmp_path, L"wb");
        if (!f) return 0;
        fputs(line, f);
        fflush(f);
        fclose(f);
        if (!MoveFileExW(tmp_path, dst_path, MOVEFILE_REPLACE_EXISTING)) {
            DeleteFileW(tmp_path);
            return 0;
        }
        return 1;
    }

    FILE *f = _wfopen(L"Z:\\tmp\\radmin_netsh_cmd", L"a");
    if (!f) return 0;
    fputs(line, f);
    fclose(f);
    return 1;
}

int wmain(int argc, WCHAR *argv[])
{
    char cmdline[2048] = "";
    int i;
    char addr[64] = "";
    char mask[64] = "";

    /* Reconstruct command line */
    for (i = 1; i < argc; i++) {
        char *a = to_narrow(argv[i]);
        if (!a) continue;
        
        size_t current_len = strlen(cmdline);
        size_t arg_len = strlen(a);
        size_t space_needed = arg_len + 1; /* +1 for space */
        
        if (i > 1) space_needed += 1; /* Account for the space we'll add */
        
        if (current_len + space_needed >= sizeof(cmdline)) {
            fprintf(stderr, "netsh_wrapper: command line too long\n");
            free(a);
            break;
        }
        
        if (i > 1) strcat(cmdline, " ");
        strcat(cmdline, a);
        free(a);
    }

    spy_log("args(%d): %s", argc - 1, cmdline);
    fprintf(stderr, "netsh_wrapper: %s\n", cmdline);

    /* Parse "interface ip add address name=XXX addr=YYY mask=ZZZ" */
    /* Also: "interface ip set address name=XXX source=static address=YYY mask=ZZZ" */
    /* Also: "interface set interface XXX ENABLE" */
    /* Also: "interface ipv6 add address interface=XXX address=YYY" */

    if (strstr(cmdline, "interface") &&
        !strstr(cmdline, "ipv6") &&
        (strstr(cmdline, "add address") || strstr(cmdline, "set address"))) {
        int have_addr = 0;
        if (strstr(cmdline, "set address")) {
            have_addr = extract_param(cmdline, "address=", addr, sizeof(addr)) ||
                        extract_param(cmdline, "addr=", addr, sizeof(addr));
        } else {
            have_addr = extract_param(cmdline, "addr=", addr, sizeof(addr)) ||
                        extract_param(cmdline, "address=", addr, sizeof(addr));
        }
        int have_mask = extract_param(cmdline, "mask=", mask, sizeof(mask));

        if (have_addr) {
            /* Convert mask to CIDR if present (default /8 for 26.x.x.x) */
            int cidr = 8;
            if (have_mask) {
                int parsed = mask_to_cidr(mask);
                if (parsed >= 0) cidr = parsed;
            }

            /* Skip IPv6 link-local only */
            if (strstr(addr, "fe80")) {
                spy_log("skipping link-local %s", addr);
                return 0;
            }

            /* Reject anything that is not a clean dotted-quad before it reaches
             * the root relay (defence against shell-metachar injection). */
            if (!valid_ipv4(addr, NULL)) {
                spy_log("rejecting non-IPv4 addr: %s", addr);
                fprintf(stderr, "netsh_wrapper: rejecting non-IPv4 addr\n");
                return 0;
            }

            char line[256];
            snprintf(line, sizeof(line),
                     "ip addr add %s/%d dev radminvpn0 2>/dev/null; "
                     "ip link set radminvpn0 up 2>/dev/null\n",
                     addr, cidr);
            if (emit_relay_cmd(line))
                Sleep(NETSH_CMD_DELAY_MS);
            return 0;
        }
    }

    if (strstr(cmdline, "interface set interface") && strstr(cmdline, "ENABLE")) {
        if (emit_relay_cmd("ip link set radminvpn0 up\n"))
            Sleep(NETSH_ENABLE_DELAY_MS);
        return 0;
    }

    if (strstr(cmdline, "interface ipv6 add address")) {
        if (extract_param(cmdline, "address=", addr, sizeof(addr))) {
            /* Skip fe80 link-local */
            if (strstr(addr, "fe80") || strstr(addr, "FE80")) {
                spy_log("skipping link-local v6 %s", addr);
                return 0;
            }
            /* Reject anything outside strict IPv6 syntax before the root relay. */
            if (!valid_ipv6_addr(addr)) {
                spy_log("rejecting non-IPv6 addr: %s", addr);
                fprintf(stderr, "netsh_wrapper: rejecting non-IPv6 addr\n");
                return 0;
            }
            char line[256];
            snprintf(line, sizeof(line),
                     "ip -6 addr add %s/128 dev radminvpn0 2>/dev/null\n", addr);
            if (emit_relay_cmd(line)) {
                spy_log("ipv6 add: %s", addr);
                Sleep(NETSH_CMD_DELAY_MS);
            }
        }
        return 0;
    }

    if (strstr(cmdline, "interface ip delete") && strstr(cmdline, "address")) {
        if (emit_relay_cmd("ip addr flush dev radminvpn0\n"))
            Sleep(NETSH_ENABLE_DELAY_MS);
        return 0;
    }

    /* Anything else: silently succeed */
    return 0;
}
