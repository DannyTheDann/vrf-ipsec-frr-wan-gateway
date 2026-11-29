#!/usr/bin/env bash
set -euo pipefail

# Provision VRF tables (100/200), unreachable defaults, dummy tenant subnets,
# XFRM interfaces (if_id 101/102/201/202, mtu 1400), and per-device rp_filter=0.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NODE=""
WAN_DEV=""

usage() {
  cat <<'EOF' >&2
Usage: setup-vrf-xfrm.sh --node <vps1-hub|vps2-edge-a|vps3-edge-b> --wan-dev <iface>
EOF
  exit 2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
  --node)
    [[ $# -ge 2 ]] || usage
    NODE="$2"
    shift 2
    ;;
  --wan-dev)
    [[ $# -ge 2 ]] || usage
    WAN_DEV="$2"
    shift 2
    ;;
  *)
    usage
    ;;
  esac
done

case "$NODE" in
vps1-hub | vps2-edge-a | vps3-edge-b) ;;
*) usage ;;
esac
[[ -n $WAN_DEV ]] || usage

if [[ $EUID -ne 0 ]]; then
  echo "setup-vrf-xfrm.sh must run as root" >&2
  exit 1
fi

ensure_vrf() {
  local vrf_name="$1"
  local table_id="$2"

  if ! ip link show "$vrf_name" >/dev/null 2>&1; then
    ip link add "$vrf_name" type vrf table "$table_id"
  fi
  ip link set "$vrf_name" up
  ip route replace table "$table_id" unreachable default metric 4278198272
  sysctl -w "net.ipv4.conf.${vrf_name}.rp_filter=0" >/dev/null
}

ensure_dummy_in_vrf() {
  local dev="$1"
  local vrf_name="$2"
  local cidr="$3"

  if ! ip link show "$dev" >/dev/null 2>&1; then
    ip link add "$dev" type dummy
  fi
  ip link set "$dev" master "$vrf_name"
  ip addr replace "$cidr" dev "$dev"
  ip link set "$dev" up
  sysctl -w "net.ipv4.conf.${dev}.rp_filter=0" >/dev/null
}

ensure_xfrm_in_vrf() {
  local dev="$1"
  local vrf_name="$2"
  local if_id="$3"
  local cidr="$4"

  if ! ip link show "$dev" >/dev/null 2>&1; then
    ip link add "$dev" mtu 1400 type xfrm dev "$WAN_DEV" if_id "$if_id"
  fi
  ip link set "$dev" mtu 1400
  ip link set "$dev" master "$vrf_name"
  ip addr replace "$cidr" dev "$dev"
  ip link set "$dev" up
  sysctl -w "net.ipv4.conf.${dev}.rp_filter=0" >/dev/null
}

sysctl -p "${REPO_ROOT}/configs/sysctl/99-vrf-xfrm.conf" >/dev/null || true

ensure_vrf "vrf-tenant-a" 100
ensure_vrf "vrf-tenant-b" 200

case "$NODE" in
vps1-hub)
  ensure_dummy_in_vrf "lo-tenant-a" "vrf-tenant-a" "10.10.0.1/24"
  ensure_dummy_in_vrf "lo-tenant-b" "vrf-tenant-b" "10.10.0.1/24"
  ensure_xfrm_in_vrf "xfrm-a-1" "vrf-tenant-a" 101 "172.16.101.1/30"
  ensure_xfrm_in_vrf "xfrm-a-2" "vrf-tenant-a" 102 "172.16.102.1/30"
  ensure_xfrm_in_vrf "xfrm-b-1" "vrf-tenant-b" 201 "172.16.201.1/30"
  ensure_xfrm_in_vrf "xfrm-b-2" "vrf-tenant-b" 202 "172.16.202.1/30"
  ;;
vps2-edge-a)
  ensure_dummy_in_vrf "lo-tenant-a" "vrf-tenant-a" "10.10.1.1/24"
  ensure_dummy_in_vrf "lo-tenant-b" "vrf-tenant-b" "10.10.1.1/24"
  ensure_xfrm_in_vrf "xfrm-a-1" "vrf-tenant-a" 101 "172.16.101.2/30"
  ensure_xfrm_in_vrf "xfrm-b-1" "vrf-tenant-b" 201 "172.16.201.2/30"
  ;;
vps3-edge-b)
  ensure_dummy_in_vrf "lo-tenant-a" "vrf-tenant-a" "10.10.2.1/24"
  ensure_dummy_in_vrf "lo-tenant-b" "vrf-tenant-b" "10.10.2.1/24"
  ensure_xfrm_in_vrf "xfrm-a-2" "vrf-tenant-a" 102 "172.16.102.2/30"
  ensure_xfrm_in_vrf "xfrm-b-2" "vrf-tenant-b" 202 "172.16.202.2/30"
  ;;
esac

sysctl -p "${REPO_ROOT}/configs/sysctl/99-vrf-xfrm.conf"
ip vrf show
