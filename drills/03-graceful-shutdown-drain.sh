#!/usr/bin/env bash
set -euo pipefail

# Drill 03: Enable bgp graceful-shutdown on primary hub; verify edge shifts best path
# via local-preference 0 before primary BGP session teardown.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=drills/lib.sh
source "${SCRIPT_DIR}/lib.sh"

register_cleanup
require_drill_deps ip vtysh swanctl charon-systemd nft sysctl ping jq

NS_HUB1="gs-hub1-$$"
NS_HUB2="gs-hub2-$$"
NS_EDGE="gs-edge-$$"
create_ns "$NS_HUB1"
create_ns "$NS_HUB2"
create_ns "$NS_EDGE"

connect_ns_veth "$NS_HUB1" "veth-h1" "192.0.2.1/30" "$NS_EDGE" "veth-e1" "192.0.2.2/30"
connect_ns_veth "$NS_HUB2" "veth-h2" "192.0.2.5/30" "$NS_EDGE" "veth-e2" "192.0.2.6/30"

create_vrf_ns "$NS_HUB1" "vrf-tenant-a" 100
create_vrf_ns "$NS_HUB2" "vrf-tenant-a" 100
create_vrf_ns "$NS_EDGE" "vrf-tenant-a" 100

create_dummy_vrf_ns "$NS_HUB1" "lo-ta" "vrf-tenant-a" "10.10.0.1/24"
create_dummy_vrf_ns "$NS_HUB2" "lo-ta" "vrf-tenant-a" "10.10.0.1/24"
create_dummy_vrf_ns "$NS_EDGE" "lo-ta" "vrf-tenant-a" "10.10.1.1/24"

create_xfrm_ns "$NS_HUB1" "xfrm-a-1" "veth-h1" 101 "vrf-tenant-a" "172.16.101.1/30"
create_xfrm_ns "$NS_HUB2" "xfrm-a-2" "veth-h2" 102 "vrf-tenant-a" "172.16.102.1/30"
create_xfrm_ns "$NS_EDGE" "xfrm-a-1" "veth-e1" 101 "vrf-tenant-a" "172.16.101.2/30"
create_xfrm_ns "$NS_EDGE" "xfrm-a-2" "veth-e2" 102 "vrf-tenant-a" "172.16.102.2/30"

SWAN_H1="${WORK_DIR}/swan-h1.conf"
SWAN_H2="${WORK_DIR}/swan-h2.conf"
SWAN_EDGE="${WORK_DIR}/swan-edge.conf"

cat <<'EOF' >"$SWAN_H1"
connections {
  pri {
    version = 2
    local_addrs = 192.0.2.1
    remote_addrs = 192.0.2.2
    if_id_in = 101
    if_id_out = 101
    local {
      auth = psk
      id = hub1-a
    }
    remote {
      auth = psk
      id = edge-a1
    }
    children {
      net-1 {
        local_ts = 0.0.0.0/0
        remote_ts = 0.0.0.0/0
        start_action = none
      }
    }
  }
}
secrets {
  ike-1 {
    id-h = hub1-a
    id-e = edge-a1
    secret = "drill-gs-1"
  }
}
EOF

cat <<'EOF' >"$SWAN_H2"
connections {
  bak {
    version = 2
    local_addrs = 192.0.2.5
    remote_addrs = 192.0.2.6
    if_id_in = 102
    if_id_out = 102
    local {
      auth = psk
      id = hub2-a
    }
    remote {
      auth = psk
      id = edge-a2
    }
    children {
      net-2 {
        local_ts = 0.0.0.0/0
        remote_ts = 0.0.0.0/0
        start_action = none
      }
    }
  }
}
secrets {
  ike-2 {
    id-h = hub2-a
    id-e = edge-a2
    secret = "drill-gs-2"
  }
}
EOF

cat <<'EOF' >"$SWAN_EDGE"
connections {
  pri {
    version = 2
    local_addrs = 192.0.2.2
    remote_addrs = 192.0.2.1
    if_id_in = 101
    if_id_out = 101
    local {
      auth = psk
      id = edge-a1
    }
    remote {
      auth = psk
      id = hub1-a
    }
    children {
      net-1 {
        local_ts = 0.0.0.0/0
        remote_ts = 0.0.0.0/0
        start_action = none
      }
    }
  }
  bak {
    version = 2
    local_addrs = 192.0.2.6
    remote_addrs = 192.0.2.5
    if_id_in = 102
    if_id_out = 102
    local {
      auth = psk
      id = edge-a2
    }
    remote {
      auth = psk
      id = hub2-a
    }
    children {
      net-2 {
        local_ts = 0.0.0.0/0
        remote_ts = 0.0.0.0/0
        start_action = none
      }
    }
  }
}
secrets {
  ike-1 {
    id-h = hub1-a
    id-e = edge-a1
    secret = "drill-gs-1"
  }
  ike-2 {
    id-h = hub2-a
    id-e = edge-a2
    secret = "drill-gs-2"
  }
}
EOF

start_charon_ns "$NS_HUB1" "$SWAN_H1"
start_charon_ns "$NS_HUB2" "$SWAN_H2"
start_charon_ns "$NS_EDGE" "$SWAN_EDGE"

EDGE_URI="unix:///run/ipsec-ns/${NS_EDGE}/charon.vici"
swanctl --initiate --uri "$EDGE_URI" --child net-1
swanctl --initiate --uri "$EDGE_URI" --child net-2

FRR_H1="${WORK_DIR}/frr-h1.conf"
FRR_H2="${WORK_DIR}/frr-h2.conf"
FRR_EDGE="${WORK_DIR}/frr-edge.conf"

cat <<'EOF' >"$FRR_H1"
frr defaults traditional
service integrated-vtysh-config
vrf vrf-tenant-a
exit-vrf
route-map RM_IN permit 10
exit
route-map RM_OUT permit 10
exit
router bgp 65101 vrf vrf-tenant-a
 bgp router-id 10.200.0.1
 neighbor 172.16.101.2 remote-as 65102
 address-family ipv4 unicast
  network 10.10.0.0/24
  neighbor 172.16.101.2 send-community
  neighbor 172.16.101.2 route-map RM_IN in
  neighbor 172.16.101.2 route-map RM_OUT out
 exit-address-family
exit
end
EOF

cat <<'EOF' >"$FRR_H2"
frr defaults traditional
service integrated-vtysh-config
vrf vrf-tenant-a
exit-vrf
route-map RM_IN permit 10
exit
route-map RM_OUT permit 10
exit
router bgp 65103 vrf vrf-tenant-a
 bgp router-id 10.200.0.3
 neighbor 172.16.102.2 remote-as 65102
 address-family ipv4 unicast
  network 10.10.0.0/24
  neighbor 172.16.102.2 send-community
  neighbor 172.16.102.2 route-map RM_IN in
  neighbor 172.16.102.2 route-map RM_OUT out
 exit-address-family
exit
end
EOF

cat <<'EOF' >"$FRR_EDGE"
frr defaults traditional
service integrated-vtysh-config
vrf vrf-tenant-a
exit-vrf
bgp community-list standard GRACEFUL_SHUTDOWN permit graceful-shutdown
route-map RM_PRI_IN permit 5
 match community GRACEFUL_SHUTDOWN
 set local-preference 0
exit
route-map RM_PRI_IN permit 10
 set local-preference 200
exit
route-map RM_BAK_IN permit 5
 match community GRACEFUL_SHUTDOWN
 set local-preference 0
exit
route-map RM_BAK_IN permit 10
 set local-preference 100
exit
route-map RM_EDGE_OUT permit 10
exit
router bgp 65102 vrf vrf-tenant-a
 bgp router-id 10.200.0.2
 neighbor 172.16.101.1 remote-as 65101
 neighbor 172.16.102.1 remote-as 65103
 address-family ipv4 unicast
  network 10.10.1.0/24
  neighbor 172.16.101.1 route-map RM_PRI_IN in
  neighbor 172.16.101.1 route-map RM_EDGE_OUT out
  neighbor 172.16.102.1 route-map RM_BAK_IN in
  neighbor 172.16.102.1 route-map RM_EDGE_OUT out
 exit-address-family
exit
end
EOF

start_frr_ns "$NS_HUB1" "$FRR_H1"
start_frr_ns "$NS_HUB2" "$FRR_H2"
start_frr_ns "$NS_EDGE" "$FRR_EDGE"

wait_bgp_established "$NS_EDGE" "vrf-tenant-a" "172.16.101.1"
wait_bgp_established "$NS_EDGE" "vrf-tenant-a" "172.16.102.1"
wait_bgp_established "$NS_HUB1" "vrf-tenant-a" "172.16.101.2"
wait_bgp_established "$NS_HUB2" "vrf-tenant-a" "172.16.102.2"

wait_vrf_route "$NS_HUB1" "vrf-tenant-a" "10.10.1.0/24" "xfrm-a-1" "172.16.101.2"
wait_vrf_route "$NS_HUB2" "vrf-tenant-a" "10.10.1.0/24" "xfrm-a-2" "172.16.102.2"
wait_vrf_route "$NS_EDGE" "vrf-tenant-a" "10.10.0.0/24" "xfrm-a-1" "172.16.101.1"

PING_LOG="${WORK_DIR}/drain-ping.log"
ip netns exec "$NS_EDGE" ip vrf exec vrf-tenant-a \
  ping -i 0.2 -I 10.10.1.1 10.10.0.1 >"$PING_LOG" 2>&1 &
PING_PID="$!"
TRACKED_PIDS+=("$PING_PID")
sleep 1

ip netns exec "$NS_HUB1" vtysh -N "$NS_HUB1" \
  -c "configure terminal" \
  -c "router bgp 65101 vrf vrf-tenant-a" \
  -c "bgp graceful-shutdown" \
  -c "end"

shifted=0
for _ in $(seq 1 30); do
  bgp_json="$(vtysh_json "$NS_EDGE" "show bgp vrf vrf-tenant-a ipv4 unicast 10.10.0.0/24 json" || true)"
  if [[ -n $bgp_json ]] && jq -e '
    (.paths // []) as $paths |
    any($paths[]; any(.nexthops[]?; .ip == "172.16.101.1") and
      ((.localpref // .locPrf) == 0) and
      (((.community.string // "") | test("graceful-shutdown|gracefulShutdown|65535:0"; "i")) or
       any(.community.list[]?; . == "graceful-shutdown" or . == "gracefulShutdown" or . == "65535:0"))) and
    any($paths[]; any(.nexthops[]?; .ip == "172.16.102.1") and
      ((.bestpath | if type == "object" then .overall else . end) == true))
  ' <<<"$bgp_json" >/dev/null 2>&1 &&
    vrf_route_get_matches "$NS_EDGE" "vrf-tenant-a" "10.10.0.1" "xfrm-a-2" "172.16.102.1"; then
    shifted=1
    break
  fi
  sleep 0.5
done

if [[ $shifted -ne 1 ]]; then
  echo "FAIL: graceful-shutdown did not shift bestpath and FIB to xfrm-a-2" >&2
  vtysh_json "$NS_EDGE" "show bgp vrf vrf-tenant-a ipv4 unicast 10.10.0.0/24 json" >&2 || true
  kill -INT "$PING_PID" 2>/dev/null || true
  wait "$PING_PID" 2>/dev/null || true
  exit 1
fi

wait_vrf_route "$NS_EDGE" "vrf-tenant-a" "10.10.0.0/24" "xfrm-a-2" "172.16.102.1"
sleep 1

ip netns exec "$NS_HUB1" vtysh -N "$NS_HUB1" \
  -c "configure terminal" \
  -c "router bgp 65101 vrf vrf-tenant-a" \
  -c "neighbor 172.16.101.2 shutdown" \
  -c "end"
sleep 1

kill -INT "$PING_PID" 2>/dev/null || true
wait "$PING_PID" 2>/dev/null || true

ping_stats="$(grep -E 'packets transmitted' "$PING_LOG" || true)"
tx_count="$(sed -nE 's/^([0-9]+) packets transmitted.*/\1/p' <<<"$ping_stats")"
if [[ -z $tx_count || $tx_count -lt 10 ]] || ! grep -q "0% packet loss" <<<"$ping_stats"; then
  echo "FAIL: drain ping did not meet >=10 tx and 0% loss: $ping_stats" >&2
  cat "$PING_LOG" >&2 || true
  exit 1
fi

echo "PASS: graceful-shutdown drained xfrm-a-1 -> xfrm-a-2 (${ping_stats})"
print_diagnostic_views "$NS_EDGE"
