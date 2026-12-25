#!/bin/bash
# latency_check.sh - where does ping time to a Radmin peer go?
# Usage (with run_macos.sh up, in another terminal):
#   ./latency_check.sh <peer 26.x address> [pings]
#
# Pings the peer and captures packets in two places at once: on feth26, where
# the ping enters our stack, and on the uplink (Wi-Fi/Ethernet), where Radmin's
# encrypted datagram for it leaves. Matching the two by time splits the RTT:
#   out    — feth26 → bridge → Wine driver → Radmin → uplink   (our stack, Mac→peer)
#   net    — uplink → peer's whole Radmin stack → uplink       (internet + their side)
#   in     — uplink → Radmin → Wine driver → bridge → feth26   (our stack, peer→Mac)
# Needs sudo for tcpdump.
set -euo pipefail

PEER="${1:-}"
COUNT="${2:-40}"
TAP_DEV="${RVPN_TAP_DEV:-feth26}"

[[ "$PEER" =~ ^26\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || { echo "usage: $0 <peer 26.x address> [pings]" >&2; exit 1; }
[[ "$COUNT" =~ ^[0-9]+$ ]] && [ "$COUNT" -ge 1 ] || { echo "pings must be a positive integer" >&2; exit 1; }
[[ "$TAP_DEV" =~ ^feth[0-9]+$ ]] || { echo "invalid RVPN_TAP_DEV: $TAP_DEV" >&2; exit 1; }
ifconfig "$TAP_DEV" >/dev/null 2>&1 || { echo "$TAP_DEV not found — start ./run_macos.sh first" >&2; exit 1; }

if ! python3 -c '' 2>/dev/null; then
    echo "python3 is not runnable (install Xcode Command Line Tools: xcode-select --install)" >&2
    exit 1
fi

UPLINK=$(route -n get 1.1.1.1 2>/dev/null | awk '/interface:/ {print $2; exit}')
[ -n "$UPLINK" ] || { echo "no default route" >&2; exit 1; }
case "$UPLINK" in utun*|feth*) echo "warning: the default route goes through $UPLINK (another VPN?) — Radmin's traffic may not be visible there" >&2 ;; esac

LOCAL_IP=$(ipconfig getifaddr "$UPLINK" 2>/dev/null || true)
if [ -z "$LOCAL_IP" ]; then
    LOCAL_IP=$(ifconfig "$UPLINK" 2>/dev/null | awk '$1 == "inet" {print $2; exit}' || true)
fi
[ -n "$LOCAL_IP" ] || { echo "could not determine IPv4 address of $UPLINK" >&2; exit 1; }

P1=""
P2=""
TMP=$(mktemp -d)
cleanup_lc() {
    [ -n "${P1:-}" ] && sudo -n kill "$P1" 2>/dev/null || true
    [ -n "${P2:-}" ] && sudo -n kill "$P2" 2>/dev/null || true
    rm -rf "$TMP"
}
trap cleanup_lc EXIT

sudo -v
echo "Capturing on $TAP_DEV and $UPLINK ($LOCAL_IP), pinging $PEER x$COUNT..."
sudo tcpdump -i "$TAP_DEV" -n -tt -l -B 4096 "icmp and host $PEER" > "$TMP/vpn" 2>/dev/null & P1=$!
# Radmin's peer traffic on the uplink; skip the obvious other talkers.
sudo tcpdump -i "$UPLINK" -n -tt -l -B 4096 \
    "(udp or tcp) and not port 53 and not port 5353 and not port 443 and not port 80" > "$TMP/wan" 2>/dev/null & P2=$!
sleep 1.5
ping -c "$COUNT" -i 0.5 "$PEER" > "$TMP/ping" || true
sleep 1
sudo -n kill "$P1" "$P2" 2>/dev/null || true
wait "$P1" "$P2" 2>/dev/null || true
P1=""
P2=""

python3 - "$TMP/vpn" "$TMP/wan" "$TMP/ping" "$LOCAL_IP" "$PEER" <<'EOF'
import math, re, sys, statistics
vpn_f, wan_f, ping_f, local_ip, peer_ip = sys.argv[1:6]

# Match ICMP echo request & reply by (id, seq) and direction so packet loss or
# reverse pings from the peer never mis-pair timestamps.
req_by_key = {}   # (icmp_id, seq) -> ts
rep_by_key = {}
req_list = []     # ordered [(key, ts), ...]
icmp_re = re.compile(
    r'(\d+\.\d+) IP ([\d.]+) > ([\d.]+): ICMP echo (request|reply), id (\d+), seq (\d+)'
)
with open(vpn_f) as f:
    for line in f:
        m = icmp_re.match(line)
        if not m:
            continue
        ts, src, dst, kind, icmp_id, seq = float(m.group(1)), m.group(2), m.group(3), m.group(4), m.group(5), m.group(6)
        key = (icmp_id, seq)
        if kind == 'request' and dst == peer_ip:
            if key not in req_by_key:
                req_by_key[key] = ts
                req_list.append((key, ts))
        elif kind == 'reply' and src == peer_ip:
            if key not in rep_by_key:
                rep_by_key[key] = ts

out_pk, in_pk = [], []                 # (ts, remote endpoint) on the uplink
wan_re = re.compile(r'(\d+\.\d+) IP ([\d.]+)\.(\d+) > ([\d.]+)\.(\d+):')
with open(wan_f) as f:
    for line in f:
        m = wan_re.match(line)
        if not m:
            continue
        ts, src, dst = float(m.group(1)), m.group(2), m.group(4)
        if src == local_ip:
            out_pk.append((ts, f'{dst}:{m.group(5)}'))
        elif dst == local_ip:
            in_pk.append((ts, f'{src}:{m.group(3)}'))

WIN = 0.08   # a frame must cross our stack within 80 ms to be matched
def first_after(pk, t, ep=None):
    c = [p for p in pk if t <= p[0] <= t + WIN and (ep is None or p[1] == ep)]
    return min(c) if c else None
def last_before(pk, t, ep=None):
    c = [p for p in pk if t - WIN <= p[0] <= t and (ep is None or p[1] == ep)]
    return max(c) if c else None

def pairs():
    for key, t_req in req_list:
        t_rep = rep_by_key.get(key)
        if t_rep is not None and t_req < t_rep < t_req + 5.0:
            yield t_req, t_rep

# The peer's endpoint: the remote that most often both follows an echo request
# (outgoing) and precedes its reply (incoming). Other traffic rarely does both.
cands = {p[1] for p in out_pk}
votes = {}
for t_req, t_rep in pairs():
    for ep_c in cands:
        if first_after(out_pk, t_req, ep_c) and last_before(in_pk, t_rep, ep_c):
            votes[ep_c] = votes.get(ep_c, 0) + 1
if not votes:
    sys.exit("No Radmin packets matched on the uplink — is the peer online and connected directly (not via relay)?")
ep = max(votes, key=votes.get)

outs, ins, nets = [], [], []
for t_req, t_rep in pairs():
    o = first_after(out_pk, t_req, ep)
    if not o:
        continue
    i = last_before(in_pk, t_rep, ep)
    if not i or i[0] < o[0]:
        continue
    outs.append((o[0] - t_req) * 1000)
    ins.append((t_rep - i[0]) * 1000)
    nets.append((i[0] - o[0]) * 1000)

with open(ping_f) as f:
    rtts = [float(x) for x in re.findall(r'time=([\d.]+) ms', f.read())]

def p90(v):
    sv = sorted(v)
    idx = min(len(sv) - 1, max(0, math.ceil(len(sv) * 0.9) - 1))
    return sv[idx]

def s(v):
    return f"median {statistics.median(v):6.2f} ms   p90 {p90(v):6.2f} ms"

print(f"\npeer endpoint on the internet: {ep}   matched {len(outs)} of {len(req_list)} pings")
if rtts:
    loss = 100 - 100 * len(rtts) // max(len(req_list), 1)
    print(f"ping RTT (total)        : {s(rtts)}   loss {loss}%")
if outs:
    print(f"our stack, Mac → peer   : {s(outs)}")
    print(f"our stack, peer → Mac   : {s(ins)}")
    print(f"internet + peer's side  : {s(nets)}")
    ours = statistics.median(outs) + statistics.median(ins)
    total = statistics.median(rtts) if rtts else (ours + statistics.median(nets))
    print(f"\nour side adds ~{ours:.1f} ms of the ~{total:.1f} ms round trip")
EOF
