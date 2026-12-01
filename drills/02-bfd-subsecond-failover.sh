#!/usr/bin/env bash
set -euo pipefail

# Drill 02: Sever primary XFRM path silently on HUB via nftables while keeping 180s BGP hold timer;
# verify bfdd (300ms x 3) tears down primary BGP and converges to backup XFRM in <= 3500ms.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=drills/lib.sh
source "${SCRIPT_DIR}/lib.sh"

register_cleanup
require_drill_deps ip vtysh swanctl charon-systemd nft sysctl ping jq

NS_HUB="bfd-hub-$$"
NS_EDGE="bfd-edge-$$"
create_ns "$NS_HUB"
create_ns "$NS_EDGE"
connect_ns_veth "$NS_HUB" "veth-h1" "192.0.2.1/30" "$NS_EDGE" "veth-e1" "192.0.2.2/30"
connect_ns_veth "$NS_HUB" "veth-h2" "192.0.2.5/30" "$NS_EDGE" "veth-e2" "192.0.2.6/30"

create_vrf_ns "$NS_HUB" "vrf-tenant-a" 100
create_vrf_ns "$NS_EDGE" "vrf-tenant-a" 100
create_dummy_vrf_ns "$NS_HUB" "lo-ta" "vrf-tenant-a" "10.10.0.1/24"
create_dummy_vrf_ns "$NS_EDGE" "lo-ta" "vrf-tenant-a" "10.10.1.1/24"

create_xfrm_ns "$NS_HUB" "xfrm-a-1" "veth-h1" 101 "vrf-tenant-a" "172.16.101.1/30"
create_xfrm_ns "$NS_HUB" "xfrm-a-2" "veth-h2" 102 "vrf-tenant-a" "172.16.102.1/30"
create_xfrm_ns "$NS_EDGE" "xfrm-a-1" "veth-e1" 101 "vrf-tenant-a" "172.16.101.2/30"
create_xfrm_ns "$NS_EDGE" "xfrm-a-2" "veth-e2" 102 "vrf-tenant-a" "172.16.102.2/30"

SWAN_HUB="${WORK_DIR}/swan-hub.conf"
SWAN_EDGE="${WORK_DIR}/swan-edge.conf"

cat <<'EOF' >"$SWAN_HUB"
connections {
  pri {
    version = 2
    local_addrs = 192.0.2.1
    remote_addrs = 192.0.2.2
    if_id_in = 101
    if_id_out = 101
    local {
      auth = psk
      id = hub-pri
    }
    remote {
      auth = psk
      id = edge-pri
    }
    children {
      net-pri {
        local_ts = 0.0.0.0/0
        remote_ts = 0.0.0.0/0
        start_action = none
      }
    }
  }
  bak {
    version = 2
    local_addrs = 192.0.2.5
    remote_addrs = 192.0.2.6
    if_id_in = 102
    if_id_out = 102
    local {
      auth = psk
      id = hub-bak
    }
    remote {
      auth = psk
      id = edge-bak
    }
    children {
      net-bak {
        local_ts = 0.0.0.0/0
        remote_ts = 0.0.0.0/0
        start_action = none
      }
    }
  }
}
secrets {
  ike-pri {
    id-h = hub-pri
    id-e = edge-pri
    secret = "drill-bfd-pri"
  }
  ike-bak {
    id-h = hub-bak
    id-e = edge-bak
    secret = "drill-bfd-bak"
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
      id = edge-pri
    }
    remote {
      auth = psk
      id = hub-pri
    }
    children {
      net-pri {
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
      id = edge-bak
    }
    remote {
      auth = psk
      id = hub-bak
    }
    children {
      net-bak {
        local_ts = 0.0.0.0/0
        remote_ts = 0.0.0.0/0
        start_action = none
      }
    }
  }
}
secrets {
  ike-pri {
    id-h = hub-pri
    id-e = edge-pri
    secret = "drill-bfd-pri"
  }
  ike-bak {
    id-h = hub-bak
    id-e = edge-bak
    secret = "drill-bfd-bak"
  }
}
EOF

start_charon_ns "$NS_HUB" "$SWAN_HUB"
start_charon_ns "$NS_EDGE" "$SWAN_EDGE"

EDGE_URI="unix:///run/ipsec-ns/${NS_EDGE}/charon.vici"
swanctl --initiate --uri "$EDGE_URI" --child net-pri
swanctl --initiate --uri "$EDGE_URI" --child net-bak

FRR_HUB="${WORK_DIR}/frr-hub.conf"
FRR_EDGE="${WORK_DIR}/frr-edge.conf"

cat <<'EOF' >"$FRR_HUB"
frr defaults traditional
service integrated-vtysh-config
vrf vrf-tenant-a
exit-vrf
bfd
 profile wan-300ms
  detect-multiplier 3
  receive-interval 300
  transmit-interval 300
 exit
exit
route-map RM_ALLOW permit 10
exit
router bgp 65101 vrf vrf-tenant-a
 bgp router-id 10.200.0.1
 timers bgp 60 180
 neighbor 172.16.101.2 remote-as 65102
 neighbor 172.16.101.2 bfd
 neighbor 172.16.101.2 bfd profile wan-300ms
 neighbor 172.16.102.2 remote-as 65102
 neighbor 172.16.102.2 bfd
 neighbor 172.16.102.2 bfd profile wan-300ms
 address-family ipv4 unicast
  network 10.10.0.0/24
  neighbor 172.16.101.2 route-map RM_ALLOW in
  neighbor 172.16.101.2 route-map RM_ALLOW out
  neighbor 172.16.102.2 route-map RM_ALLOW in
  neighbor 172.16.102.2 route-map RM_ALLOW out
  maximum-paths 2
 exit-address-family
exit
end
EOF

cat <<'EOF' >"$FRR_EDGE"
frr defaults traditional
service integrated-vtysh-config
vrf vrf-tenant-a
exit-vrf
bfd
 profile wan-300ms
  detect-multiplier 3
  receive-interval 300
  transmit-interval 300
 exit
exit
route-map RM_PRI permit 10
 set local-preference 200
exit
route-map RM_BAK permit 10
 set local-preference 100
exit
route-map RM_OUT permit 10
exit
router bgp 65102 vrf vrf-tenant-a
 bgp router-id 10.200.0.2
 timers bgp 60 180
 neighbor 172.16.101.1 remote-as 65101
 neighbor 172.16.101.1 bfd
 neighbor 172.16.101.1 bfd profile wan-300ms
 neighbor 172.16.102.1 remote-as 65101
 neighbor 172.16.102.1 bfd
 neighbor 172.16.102.1 bfd profile wan-300ms
 address-family ipv4 unicast
  network 10.10.1.0/24
  neighbor 172.16.101.1 route-map RM_PRI in
  neighbor 172.16.101.1 route-map RM_OUT out
  neighbor 172.16.102.1 route-map RM_BAK in
  neighbor 172.16.102.1 route-map RM_OUT out
 exit-address-family
exit
end
EOF

start_frr_ns "$NS_HUB" "$FRR_HUB"
start_frr_ns "$NS_EDGE" "$FRR_EDGE"

wait_bgp_established "$NS_EDGE" "vrf-tenant-a" "172.16.101.1"
wait_bgp_established "$NS_EDGE" "vrf-tenant-a" "172.16.102.1"
wait_bgp_established "$NS_HUB" "vrf-tenant-a" "172.16.101.2"
wait_bgp_established "$NS_HUB" "vrf-tenant-a" "172.16.102.2"

wait_bfd_up "$NS_EDGE" "172.16.101.1" "vrf-tenant-a"
wait_bfd_up "$NS_EDGE" "172.16.102.1" "vrf-tenant-a"
wait_bfd_up "$NS_HUB" "172.16.101.2" "vrf-tenant-a"

bfd_brief_json="$(vtysh_json "$NS_EDGE" "show bfd vrf vrf-tenant-a peers brief json")"
jq -e \
  'any(.[]; .peer == "172.16.101.1" and .profile == "wan-300ms") and any(.[]; .peer == "172.16.102.1" and .profile == "wan-300ms")' \
  <<<"$bfd_brief_json" >/dev/null

bfd_full_json="$(vtysh_json "$NS_EDGE" "show bfd vrf vrf-tenant-a peers json")"
jq -e \
  'any(.[]; .peer == "172.16.101.1" and .status == "up" and .["detect-multiplier"] == 3) and any(.[]; .peer == "172.16.102.1" and .status == "up" and .["detect-multiplier"] == 3)' \
  <<<"$bfd_full_json" >/dev/null

wait_vrf_route "$NS_EDGE" "vrf-tenant-a" "10.10.0.0/24" "xfrm-a-1" "172.16.101.1"
vrf_route_get_matches "$NS_EDGE" "vrf-tenant-a" "10.10.0.1" "xfrm-a-1" "172.16.101.1"

DROP_NFT="${WORK_DIR}/drop-pri.nft"
cat <<'EOF' >"$DROP_NFT"
table inet filter
flush table inet filter

table inet filter {
  chain input {
    type filter hook input priority filter; policy accept;
    iifname "veth-h1" drop
  }
  chain output {
    type filter hook output priority filter; policy accept;
    oifname "veth-h1" drop
  }
}
EOF

# Fault injected strictly on NS_HUB so NS_EDGE local xfrm-a-1 stays carrier UP
# and bfdd wan-300ms (not bgp fast-external-failover) drives convergence.
start_ms="$(date +%s%3N)"
ip netns exec "$NS_HUB" nft -f "$DROP_NFT"

converged=0
for _ in $(seq 1 40); do
  if vrf_route_get_matches "$NS_EDGE" "vrf-tenant-a" "10.10.0.1" "xfrm-a-2" "172.16.102.1"; then
    converged=1
    break
  fi
  sleep 0.1
done
end_ms="$(date +%s%3N)"
elapsed_ms=$((end_ms - start_ms))

if [[ $converged -ne 1 ]]; then
  echo "FAIL: BFD failover to xfrm-a-2 did not occur" >&2
  exit 1
fi

if [[ $elapsed_ms -gt 3500 ]]; then
  echo "FAIL: failover took ${elapsed_ms}ms (expected <= 3500ms vs 180000ms BGP hold)" >&2
  exit 1
fi

wait_bfd_down "$NS_EDGE" "172.16.101.1" "vrf-tenant-a"
wait_vrf_route "$NS_EDGE" "vrf-tenant-a" "10.10.0.0/24" "xfrm-a-2" "172.16.102.1"
ip netns exec "$NS_EDGE" ip vrf exec vrf-tenant-a ping -I 10.10.1.1 -c 2 -W 1 10.10.0.1 >/dev/null
echo "PASS: BFD failover shifted primary xfrm-a-1 -> xfrm-a-2 in ${elapsed_ms}ms (BGP hold 180000ms)"
print_diagnostic_views "$NS_EDGE"
