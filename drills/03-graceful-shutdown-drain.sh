#!/usr/bin/env bash
set -euo pipefail

# Drill 03: Enable bgp graceful-shutdown on primary hub; verify edge shifts best path
# via local-preference 0 before primary BGP session teardown.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=drills/lib.sh
source "${SCRIPT_DIR}/lib.sh"

register_cleanup
require_drill_deps ip vtysh swanctl charon-systemd nft sysctl ping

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
route-map RM_OUT permit 10
exit
router bgp 65101 vrf vrf-tenant-a
 bgp router-id 10.200.0.1
 neighbor 172.16.101.2 remote-as 65102
 address-family ipv4 unicast
  network 10.10.0.0/24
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
route-map RM_OUT permit 10
exit
router bgp 65103 vrf vrf-tenant-a
 bgp router-id 10.200.0.3
 neighbor 172.16.102.2 remote-as 65102
 address-family ipv4 unicast
  network 10.10.0.0/24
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
bgp community-list standard GRACEFUL_SHUTDOWN permit 65535:0
route-map RM_PRI_IN permit 10
 match community GRACEFUL_SHUTDOWN
 set local-preference 0
exit
route-map RM_PRI_IN permit 20
 set local-preference 200
exit
route-map RM_BAK_IN permit 10
 match community GRACEFUL_SHUTDOWN
 set local-preference 0
exit
route-map RM_BAK_IN permit 20
 set local-preference 100
exit
router bgp 65102 vrf vrf-tenant-a
 bgp router-id 10.200.0.2
 no bgp ebgp-requires-policy
 neighbor 172.16.101.1 remote-as 65101
 neighbor 172.16.102.1 remote-as 65103
 address-family ipv4 unicast
  network 10.10.1.0/24
  neighbor 172.16.101.1 route-map RM_PRI_IN in
  neighbor 172.16.102.1 route-map RM_BAK_IN in
 exit-address-family
exit
end
EOF

start_frr_ns "$NS_HUB1" "$FRR_H1"
start_frr_ns "$NS_HUB2" "$FRR_H2"
start_frr_ns "$NS_EDGE" "$FRR_EDGE"

wait_frr_bgp_up "$NS_EDGE" "vrf-tenant-a" "172.16.101.1"
wait_frr_bgp_up "$NS_EDGE" "vrf-tenant-a" "172.16.102.1"

for _ in $(seq 1 20); do
  if ip netns exec "$NS_EDGE" ip route get 10.10.0.1 vrf vrf-tenant-a | grep -q "dev xfrm-a-1"; then
    break
  fi
  sleep 0.3
done
ip netns exec "$NS_EDGE" ip route get 10.10.0.1 vrf vrf-tenant-a | grep -q "dev xfrm-a-1"

ip netns exec "$NS_HUB1" vtysh -N "$NS_HUB1" \
  -c "configure terminal" \
  -c "router bgp 65101 vrf vrf-tenant-a" \
  -c "bgp graceful-shutdown" \
  -c "end"

shifted=0
for _ in $(seq 1 30); do
  bgp_out="$(ip netns exec "$NS_EDGE" vtysh -N "$NS_EDGE" -c "show bgp vrf vrf-tenant-a ipv4 unicast 10.10.0.0/24")"
  if grep -q "graceful-shutdown" <<<"$bgp_out" &&
    ip netns exec "$NS_EDGE" ip route get 10.10.0.1 vrf vrf-tenant-a | grep -q "dev xfrm-a-2"; then
    shifted=1
    break
  fi
  sleep 0.5
done

if [[ $shifted -ne 1 ]]; then
  echo "FAIL: graceful-shutdown did not shift traffic to xfrm-a-2" >&2
  exit 1
fi

ip netns exec "$NS_EDGE" vtysh -N "$NS_EDGE" -c "show bgp vrf vrf-tenant-a neighbors 172.16.101.1" |
  grep -q "BGP state = Established"
ip netns exec "$NS_EDGE" ip vrf exec vrf-tenant-a ping -c 2 -W 1 -I 10.10.1.1 10.10.0.1 >/dev/null

echo "PASS: bgp graceful-shutdown shifted best path to xfrm-a-2 via local-preference 0 while session stayed Established"
print_diagnostic_views "$NS_EDGE"
