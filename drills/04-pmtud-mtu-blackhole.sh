#!/usr/bin/env bash
set -euo pipefail

# Drill 04: Replicate PMTUD MTU blackhole (1300B transit MTU + dropped frag-needed +
# tcp_mtu_probing=0), prove 64B ICMP works while bulk TCP stalls, then fix with
# nftables MSS clamping and tcp_mtu_probing=1.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=drills/lib.sh
source "${SCRIPT_DIR}/lib.sh"

register_cleanup
require_drill_deps ip swanctl charon-systemd nft sysctl ping python3 tcpdump

NS_HUB="mtu-hub-$$"
NS_TRANSIT="mtu-tr-$$"
NS_EDGE="mtu-edge-$$"
create_ns "$NS_HUB"
create_ns "$NS_TRANSIT"
create_ns "$NS_EDGE"

connect_ns_veth "$NS_HUB" "veth-ht" "192.0.2.1/30" "$NS_TRANSIT" "veth-th" "192.0.2.2/30" 1300
connect_ns_veth "$NS_TRANSIT" "veth-te" "192.0.2.5/30" "$NS_EDGE" "veth-et" "192.0.2.6/30" 1500

ip netns exec "$NS_HUB" ip route add 192.0.2.4/30 via 192.0.2.2 dev veth-ht
ip netns exec "$NS_EDGE" ip route add 192.0.2.0/30 via 192.0.2.5 dev veth-et

create_vrf_ns "$NS_HUB" "vrf-tenant-a" 100
create_vrf_ns "$NS_EDGE" "vrf-tenant-a" 100
create_dummy_vrf_ns "$NS_HUB" "lo-ta" "vrf-tenant-a" "10.10.0.1/24"
create_dummy_vrf_ns "$NS_EDGE" "lo-ta" "vrf-tenant-a" "10.10.1.1/24"

create_xfrm_ns "$NS_HUB" "xfrm-a-1" "veth-ht" 101 "vrf-tenant-a" "172.16.101.1/30" 1400
create_xfrm_ns "$NS_EDGE" "xfrm-a-1" "veth-et" 101 "vrf-tenant-a" "172.16.101.2/30" 1400

ip netns exec "$NS_HUB" ip route add table 100 10.10.1.0/24 via 172.16.101.2 dev xfrm-a-1
ip netns exec "$NS_EDGE" ip route add table 100 10.10.0.0/24 via 172.16.101.1 dev xfrm-a-1

SWAN_HUB="${WORK_DIR}/swan-hub.conf"
SWAN_EDGE="${WORK_DIR}/swan-edge.conf"

cat <<'EOF' >"$SWAN_HUB"
connections {
  mtu-a {
    version = 2
    local_addrs = 192.0.2.1
    remote_addrs = 192.0.2.6
    if_id_in = 101
    if_id_out = 101
    local {
      auth = psk
      id = hub-mtu
    }
    remote {
      auth = psk
      id = edge-mtu
    }
    children {
      net-mtu {
        local_ts = 0.0.0.0/0
        remote_ts = 0.0.0.0/0
        start_action = none
      }
    }
  }
}
secrets {
  ike-mtu {
    id-h = hub-mtu
    id-e = edge-mtu
    secret = "drill-mtu-psk"
  }
}
EOF

cat <<'EOF' >"$SWAN_EDGE"
connections {
  mtu-a {
    version = 2
    local_addrs = 192.0.2.6
    remote_addrs = 192.0.2.1
    if_id_in = 101
    if_id_out = 101
    local {
      auth = psk
      id = edge-mtu
    }
    remote {
      auth = psk
      id = hub-mtu
    }
    children {
      net-mtu {
        local_ts = 0.0.0.0/0
        remote_ts = 0.0.0.0/0
        start_action = none
      }
    }
  }
}
secrets {
  ike-mtu {
    id-h = hub-mtu
    id-e = edge-mtu
    secret = "drill-mtu-psk"
  }
}
EOF

start_charon_ns "$NS_HUB" "$SWAN_HUB"
start_charon_ns "$NS_EDGE" "$SWAN_EDGE"
swanctl --initiate --uri "unix:///run/ipsec-ns/${NS_EDGE}/charon.vici" --child net-mtu

# Broken phase: drop ICMP frag-needed on transit and disable TCP MTU probing.
ip netns exec "$NS_HUB" sysctl -w net.ipv4.tcp_mtu_probing=0 >/dev/null
ip netns exec "$NS_EDGE" sysctl -w net.ipv4.tcp_mtu_probing=0 >/dev/null
ip netns exec "$NS_HUB" ip route flush cache
ip netns exec "$NS_EDGE" ip route flush cache

TRANSIT_NFT="${WORK_DIR}/transit-blackhole.nft"
cat <<'EOF' >"$TRANSIT_NFT"
table inet filter
flush table inet filter

table inet filter {
  chain forward {
    type filter hook forward priority filter; policy accept;
    ip protocol icmp icmp type destination-unreachable icmp code frag-needed drop
  }
  chain output {
    type filter hook output priority filter; policy accept;
    ip protocol icmp icmp type destination-unreachable icmp code frag-needed drop
  }
}
EOF
ip netns exec "$NS_TRANSIT" nft -f "$TRANSIT_NFT"

# 64-byte ICMP must succeed even during MTU blackhole.
ip netns exec "$NS_EDGE" ip vrf exec vrf-tenant-a ping -c 2 -W 1 -I 10.10.1.1 10.10.0.1 >/dev/null
echo "PASS: 64-byte ICMP succeeded across blackholed transit link"

ip netns exec "$NS_HUB" ip vrf exec vrf-tenant-a python3 - <<'PY' &
import socket
import threading

srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("10.10.0.1", 19001))
srv.listen(4)

def handle(conn):
    conn.settimeout(20)
    total = 0
    try:
        while True:
            data = conn.recv(65536)
            if not data:
                break
            total += len(data)
        conn.sendall(f"{total}\n".encode())
    except OSError:
        pass
    finally:
        conn.close()

threads = []
for _ in range(2):
    conn, _ = srv.accept()
    t = threading.Thread(target=handle, args=(conn,), daemon=True)
    t.start()
    threads.append(t)
for t in threads:
    t.join(timeout=20)
srv.close()
PY
TRACKED_PIDS+=("$!")
sleep 0.4

run_tcp_probe() {
  local timeout_sec="$1"
  ip netns exec "$NS_EDGE" ip vrf exec vrf-tenant-a python3 - "$timeout_sec" <<'PY'
import socket
import sys

s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.settimeout(int(sys.argv[1]))
try:
    s.bind(("10.10.1.1", 0))
    s.connect(("10.10.0.1", 19001))
    s.sendall(b"X" * 65536)
    s.shutdown(socket.SHUT_WR)
    reply = s.recv(64)
    assert reply.strip() == b"65536", f"incomplete byte count: {reply!r}"
finally:
    s.close()
PY
}

TCPDUMP_LOG="${WORK_DIR}/pmtud-tcpdump.log"
ip netns exec "$NS_EDGE" timeout 4 tcpdump -nn -c 6 -i xfrm-a-1 tcp port 19001 \
  >"$TCPDUMP_LOG" 2>&1 &
TCPDUMP_PID="$!"
TRACKED_PIDS+=("$TCPDUMP_PID")

if run_tcp_probe 4; then
  echo "FAIL: bulk TCP transfer completed unexpectedly during PMTUD blackhole" >&2
  exit 1
fi
wait "$TCPDUMP_PID" 2>/dev/null || true
echo "PASS: bulk TCP transfer stalled under PMTUD blackhole"

# Remediated phase: clamp TCP MSS to 1180 (< 1198 max over 1300B transit + IPsec NAT-T)
# in both forward and output chains, enable tcp_mtu_probing=1, and flush route caches.
ip netns exec "$NS_HUB" sysctl -w net.ipv4.tcp_mtu_probing=1 >/dev/null
ip netns exec "$NS_EDGE" sysctl -w net.ipv4.tcp_mtu_probing=1 >/dev/null
ip netns exec "$NS_HUB" ip route flush cache
ip netns exec "$NS_EDGE" ip route flush cache

FIX_NFT="${WORK_DIR}/mss-clamp.nft"
cat <<'EOF' >"$FIX_NFT"
table inet mangle
flush table inet mangle

table inet mangle {
  chain forward {
    type filter hook forward priority mangle; policy accept;
    tcp flags & (syn | rst) == syn tcp option maxseg size 1181-65535 tcp option maxseg size set 1180
  }
  chain output {
    type filter hook output priority mangle; policy accept;
    tcp flags & (syn | rst) == syn tcp option maxseg size 1181-65535 tcp option maxseg size set 1180
  }
}
EOF
ip netns exec "$NS_EDGE" nft -f "$FIX_NFT"
ip netns exec "$NS_HUB" nft -f "$FIX_NFT"

run_tcp_probe 15

echo "PASS: bulk TCP transfer (65536 bytes) completed with nftables MSS clamp (1180) and tcp_mtu_probing=1"
print_diagnostic_views "$NS_EDGE" "$TCPDUMP_LOG"
