#!/usr/bin/env bash
set -euo pipefail

# Drill 01: Run overlapping 10.10.0.0/24 subnets in vrf-tenant-a (table 100, if_id 101)
# and vrf-tenant-b (table 200, if_id 201) simultaneously with zero cross-VRF leakage.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=drills/lib.sh
source "${SCRIPT_DIR}/lib.sh"

register_cleanup
require_drill_deps ip vtysh swanctl charon-systemd nft sysctl ping

NS_HUB="vrf-hub-$$"
NS_EDGE="vrf-edge-$$"
create_ns "$NS_HUB"
create_ns "$NS_EDGE"
connect_ns_veth "$NS_HUB" "veth-h" "192.0.2.1/30" "$NS_EDGE" "veth-e" "192.0.2.2/30"

create_vrf_ns "$NS_HUB" "vrf-tenant-a" 100
create_vrf_ns "$NS_HUB" "vrf-tenant-b" 200
create_vrf_ns "$NS_EDGE" "vrf-tenant-a" 100
create_vrf_ns "$NS_EDGE" "vrf-tenant-b" 200

create_dummy_vrf_ns "$NS_HUB" "lo-ta" "vrf-tenant-a" "10.10.0.1/24"
create_dummy_vrf_ns "$NS_HUB" "lo-tb" "vrf-tenant-b" "10.10.0.1/24"
create_dummy_vrf_ns "$NS_EDGE" "lo-ta" "vrf-tenant-a" "10.10.1.1/24"
create_dummy_vrf_ns "$NS_EDGE" "lo-tb" "vrf-tenant-b" "10.10.1.1/24"

create_xfrm_ns "$NS_HUB" "xfrm-a-1" "veth-h" 101 "vrf-tenant-a" "172.16.101.1/30"
create_xfrm_ns "$NS_HUB" "xfrm-b-1" "veth-h" 201 "vrf-tenant-b" "172.16.201.1/30"
create_xfrm_ns "$NS_EDGE" "xfrm-a-1" "veth-e" 101 "vrf-tenant-a" "172.16.101.2/30"
create_xfrm_ns "$NS_EDGE" "xfrm-b-1" "veth-e" 201 "vrf-tenant-b" "172.16.201.2/30"

SWAN_HUB="${WORK_DIR}/swan-hub.conf"
SWAN_EDGE="${WORK_DIR}/swan-edge.conf"

cat <<'EOF' >"$SWAN_HUB"
connections {
  tenant-a {
    version = 2
    local_addrs = 192.0.2.1
    remote_addrs = 192.0.2.2
    if_id_in = 101
    if_id_out = 101
    local {
      auth = psk
      id = hub-tenant-a
    }
    remote {
      auth = psk
      id = edge-tenant-a
    }
    children {
      net-a {
        local_ts = 0.0.0.0/0
        remote_ts = 0.0.0.0/0
        start_action = none
      }
    }
  }
  tenant-b {
    version = 2
    local_addrs = 192.0.2.1
    remote_addrs = 192.0.2.2
    if_id_in = 201
    if_id_out = 201
    local {
      auth = psk
      id = hub-tenant-b
    }
    remote {
      auth = psk
      id = edge-tenant-b
    }
    children {
      net-b {
        local_ts = 0.0.0.0/0
        remote_ts = 0.0.0.0/0
        start_action = none
      }
    }
  }
}
secrets {
  ike-a {
    id-h = hub-tenant-a
    id-e = edge-tenant-a
    secret = "drill-psk-tenant-a"
  }
  ike-b {
    id-h = hub-tenant-b
    id-e = edge-tenant-b
    secret = "drill-psk-tenant-b"
  }
}
EOF

cat <<'EOF' >"$SWAN_EDGE"
connections {
  tenant-a {
    version = 2
    local_addrs = 192.0.2.2
    remote_addrs = 192.0.2.1
    if_id_in = 101
    if_id_out = 101
    local {
      auth = psk
      id = edge-tenant-a
    }
    remote {
      auth = psk
      id = hub-tenant-a
    }
    children {
      net-a {
        local_ts = 0.0.0.0/0
        remote_ts = 0.0.0.0/0
        start_action = none
      }
    }
  }
  tenant-b {
    version = 2
    local_addrs = 192.0.2.2
    remote_addrs = 192.0.2.1
    if_id_in = 201
    if_id_out = 201
    local {
      auth = psk
      id = edge-tenant-b
    }
    remote {
      auth = psk
      id = hub-tenant-b
    }
    children {
      net-b {
        local_ts = 0.0.0.0/0
        remote_ts = 0.0.0.0/0
        start_action = none
      }
    }
  }
}
secrets {
  ike-a {
    id-h = hub-tenant-a
    id-e = edge-tenant-a
    secret = "drill-psk-tenant-a"
  }
  ike-b {
    id-h = hub-tenant-b
    id-e = edge-tenant-b
    secret = "drill-psk-tenant-b"
  }
}
EOF

start_charon_ns "$NS_HUB" "$SWAN_HUB"
start_charon_ns "$NS_EDGE" "$SWAN_EDGE"

EDGE_URI="unix:///run/ipsec-ns/${NS_EDGE}/charon.vici"
swanctl --initiate --uri "$EDGE_URI" --child net-a
swanctl --initiate --uri "$EDGE_URI" --child net-b

FRR_HUB="${WORK_DIR}/frr-hub.conf"
FRR_EDGE="${WORK_DIR}/frr-edge.conf"

cat <<'EOF' >"$FRR_HUB"
frr defaults traditional
service integrated-vtysh-config
vrf vrf-tenant-a
exit-vrf
vrf vrf-tenant-b
exit-vrf
router bgp 65101 vrf vrf-tenant-a
 bgp router-id 10.200.0.1
 no bgp ebgp-requires-policy
 neighbor 172.16.101.2 remote-as 65102
 address-family ipv4 unicast
  network 10.10.0.0/24
 exit-address-family
exit
router bgp 65101 vrf vrf-tenant-b
 bgp router-id 10.200.0.1
 no bgp ebgp-requires-policy
 neighbor 172.16.201.2 remote-as 65102
 address-family ipv4 unicast
  network 10.10.0.0/24
 exit-address-family
exit
end
EOF

cat <<'EOF' >"$FRR_EDGE"
frr defaults traditional
service integrated-vtysh-config
vrf vrf-tenant-a
exit-vrf
vrf vrf-tenant-b
exit-vrf
router bgp 65102 vrf vrf-tenant-a
 bgp router-id 10.200.0.2
 no bgp ebgp-requires-policy
 neighbor 172.16.101.1 remote-as 65101
 address-family ipv4 unicast
  network 10.10.1.0/24
 exit-address-family
exit
router bgp 65102 vrf vrf-tenant-b
 bgp router-id 10.200.0.2
 no bgp ebgp-requires-policy
 neighbor 172.16.201.1 remote-as 65101
 address-family ipv4 unicast
  network 10.10.1.0/24
 exit-address-family
exit
end
EOF

start_frr_ns "$NS_HUB" "$FRR_HUB"
start_frr_ns "$NS_EDGE" "$FRR_EDGE"

wait_frr_bgp_up "$NS_EDGE" "vrf-tenant-a" "172.16.101.1"
wait_frr_bgp_up "$NS_EDGE" "vrf-tenant-b" "172.16.201.1"

for _ in $(seq 1 20); do
  if ip netns exec "$NS_EDGE" ip route show table 100 | grep -q "10.10.0.0/24" &&
    ip netns exec "$NS_EDGE" ip route show table 200 | grep -q "10.10.0.0/24"; then
    break
  fi
  sleep 0.5
done

route_a="$(ip netns exec "$NS_EDGE" ip route get 10.10.0.1 vrf vrf-tenant-a)"
route_b="$(ip netns exec "$NS_EDGE" ip route get 10.10.0.1 vrf vrf-tenant-b)"
grep -q "dev xfrm-a-1" <<<"$route_a"
grep -q "dev xfrm-b-1" <<<"$route_b"

if ip netns exec "$NS_EDGE" ip route get 10.10.0.1 >/dev/null 2>&1; then
  echo "FAIL: overlapping 10.10.0.1 leaked into main routing table" >&2
  exit 1
fi

ip netns exec "$NS_EDGE" ip vrf exec vrf-tenant-a ping -c 2 -W 1 -I 10.10.1.1 10.10.0.1 >/dev/null
ip netns exec "$NS_EDGE" ip vrf exec vrf-tenant-b ping -c 2 -W 1 -I 10.10.1.1 10.10.0.1 >/dev/null

ip netns exec "$NS_EDGE" ip -s xfrm state | grep -qE 'if_id (0x65|101)'
ip netns exec "$NS_EDGE" ip -s xfrm state | grep -qE 'if_id (0xc9|201)'

echo "PASS: overlapping 10.10.0.0/24 isolated across vrf-tenant-a (100/if_id 101) and vrf-tenant-b (200/if_id 201)"
print_diagnostic_views "$NS_EDGE"
