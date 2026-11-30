#!/usr/bin/env bash
set -euo pipefail

# Shared helpers for isolated ip netns VRF, XFRM, FRR (-N), and strongSwan drills.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK_DIR="$(mktemp -d /tmp/vrf-drill.XXXXXX)"
CREATED_NS=()
TRACKED_PIDS=()
FRR_NS_LIST=()
IPSEC_NS_LIST=()

cleanup_drill() {
  local pid ns pidfile

  for pid in "${TRACKED_PIDS[@]:-}"; do
    if [[ -n $pid ]] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    fi
  done

  for ns in "${FRR_NS_LIST[@]:-}"; do
    if [[ -d "/var/run/frr/${ns}" ]]; then
      for pidfile in "/var/run/frr/${ns}"/*.pid; do
        if [[ -f $pidfile ]]; then
          pid="$(cat "$pidfile" 2>/dev/null || true)"
          if [[ -n $pid ]] && kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null || true
          fi
        fi
      done
    fi
    rm -rf "/etc/frr/${ns}" "/var/run/frr/${ns}"
  done

  for ns in "${IPSEC_NS_LIST[@]:-}"; do
    if [[ -f "/run/ipsec-ns/${ns}/charon.pid" ]]; then
      pid="$(cat "/run/ipsec-ns/${ns}/charon.pid" 2>/dev/null || true)"
      if [[ -n $pid ]] && kill -0 "$pid" 2>/dev/null; then
        kill "$pid" 2>/dev/null || true
      fi
    fi
    rm -rf "/etc/ipsec-ns/${ns}" "/run/ipsec-ns/${ns}"
  done

  for ns in "${CREATED_NS[@]:-}"; do
    if [[ -n $ns ]] && ip netns list | awk '{print $1}' | grep -qx "$ns"; then
      ip netns del "$ns" 2>/dev/null || true
    fi
  done

  rm -rf "$WORK_DIR"
}

register_cleanup() {
  trap cleanup_drill EXIT
}

require_drill_deps() {
  if [[ "$(uname -s)" != "Linux" ]]; then
    echo "ip netns drills require Linux (Ubuntu 24.04)" >&2
    exit 1
  fi
  if [[ $EUID -ne 0 ]]; then
    echo "ip netns drills must run as root" >&2
    exit 1
  fi
  local bin
  for bin in "$@"; do
    if ! command -v "$bin" >/dev/null 2>&1; then
      echo "Missing required tool: $bin" >&2
      exit 1
    fi
  done
}

create_ns() {
  local ns="$1"
  ip netns add "$ns"
  CREATED_NS+=("$ns")
  ip netns exec "$ns" ip link set lo up
  ip netns exec "$ns" sysctl -w \
    net.ipv4.tcp_l3mdev_accept=0 \
    net.ipv4.udp_l3mdev_accept=0 \
    net.ipv4.tcp_mtu_probing=1 \
    net.ipv4.ip_forward=1 \
    net.ipv4.conf.all.rp_filter=0 \
    net.ipv4.conf.default.rp_filter=0 >/dev/null
}

connect_ns_veth() {
  local ns_a="$1"
  local if_a="$2"
  local cidr_a="$3"
  local ns_b="$4"
  local if_b="$5"
  local cidr_b="$6"
  local mtu="${7:-1500}"

  ip link add "$if_a" type veth peer name "$if_b"
  ip link set "$if_a" netns "$ns_a"
  ip link set "$if_b" netns "$ns_b"
  ip netns exec "$ns_a" ip link set "$if_a" mtu "$mtu"
  ip netns exec "$ns_a" ip addr add "$cidr_a" dev "$if_a"
  ip netns exec "$ns_a" ip link set "$if_a" up
  ip netns exec "$ns_a" sysctl -w "net.ipv4.conf.${if_a}.rp_filter=0" >/dev/null
  ip netns exec "$ns_b" ip link set "$if_b" mtu "$mtu"
  ip netns exec "$ns_b" ip addr add "$cidr_b" dev "$if_b"
  ip netns exec "$ns_b" ip link set "$if_b" up
  ip netns exec "$ns_b" sysctl -w "net.ipv4.conf.${if_b}.rp_filter=0" >/dev/null
}

create_vrf_ns() {
  local ns="$1"
  local vrf="$2"
  local table="$3"

  ip netns exec "$ns" ip link add "$vrf" type vrf table "$table"
  ip netns exec "$ns" ip link set "$vrf" up
  ip netns exec "$ns" ip route replace table "$table" unreachable default metric 4278198272
  ip netns exec "$ns" sysctl -w "net.ipv4.conf.${vrf}.rp_filter=0" >/dev/null
}

create_dummy_vrf_ns() {
  local ns="$1"
  local dev="$2"
  local vrf="$3"
  local cidr="$4"

  ip netns exec "$ns" ip link add "$dev" type dummy
  ip netns exec "$ns" ip link set "$dev" master "$vrf"
  ip netns exec "$ns" ip addr replace "$cidr" dev "$dev"
  ip netns exec "$ns" ip link set "$dev" up
  ip netns exec "$ns" sysctl -w "net.ipv4.conf.${dev}.rp_filter=0" >/dev/null
}

create_xfrm_ns() {
  local ns="$1"
  local dev="$2"
  local underlay_dev="$3"
  local if_id="$4"
  local vrf="$5"
  local cidr="$6"
  local mtu="${7:-1400}"

  ip netns exec "$ns" ip link add "$dev" mtu "$mtu" type xfrm dev "$underlay_dev" if_id "$if_id"
  ip netns exec "$ns" ip link set "$dev" mtu "$mtu"
  ip netns exec "$ns" ip link set "$dev" master "$vrf"
  ip netns exec "$ns" ip addr replace "$cidr" dev "$dev"
  ip netns exec "$ns" ip link set "$dev" up
  ip netns exec "$ns" sysctl -w "net.ipv4.conf.${dev}.rp_filter=0" >/dev/null
}

start_charon_ns() {
  local ns="$1"
  local swanctl_conf="$2"
  local etc_dir="/etc/ipsec-ns/${ns}"
  local run_dir="/run/ipsec-ns/${ns}"
  local vici_uri="unix://${run_dir}/charon.vici"
  local pid

  IPSEC_NS_LIST+=("$ns")
  install -d -m 0755 "$etc_dir" "$run_dir"

  cat <<EOF >"${etc_dir}/strongswan.conf"
charon {
  load_modular = yes
  install_routes = 0
  install_virtual_ip = no
  plugins {
    include /etc/strongswan.d/charon/*.conf
    bypass-lan {
      load = no
    }
    vici {
      load = yes
      socket = ${vici_uri}
    }
  }
  filelog {
    drill_log {
      path = ${run_dir}/charon.log
      time_format = %b %e %T
      default = 1
      flush_line = yes
    }
  }
}
EOF

  STRONGSWAN_CONF="${etc_dir}/strongswan.conf" \
    ip netns exec "$ns" /usr/sbin/charon-systemd &
  pid="$!"
  echo "$pid" >"${run_dir}/charon.pid"
  TRACKED_PIDS+=("$pid")

  for _ in $(seq 1 30); do
    if swanctl --stats --uri "$vici_uri" >/dev/null 2>&1; then
      swanctl --load-all --uri "$vici_uri" --file "$swanctl_conf"
      return 0
    fi
    sleep 0.3
  done

  echo "charon-systemd failed to start in $ns" >&2
  cat "${run_dir}/charon.log" >&2 || true
  return 1
}

start_frr_ns() {
  local ns="$1"
  local conf="$2"
  local etc_dir="/etc/frr/${ns}"
  local run_dir="/var/run/frr/${ns}"

  FRR_NS_LIST+=("$ns")
  install -d -o frr -g frr -m 0750 "$etc_dir" "$run_dir"
  install -m 0640 -o frr -g frr "${REPO_ROOT}/configs/frr/daemons" "${etc_dir}/daemons"
  install -m 0640 -o frr -g frr "$conf" "${etc_dir}/frr.conf"
  : >"${etc_dir}/vtysh.conf"
  chown frr:frr "${etc_dir}/vtysh.conf"

  ip netns exec "$ns" /usr/lib/frr/zebra -d -N "$ns" -A 127.0.0.1
  ip netns exec "$ns" /usr/lib/frr/bfdd -d -N "$ns" -A 127.0.0.1
  ip netns exec "$ns" /usr/lib/frr/bgpd -d -N "$ns" -A 127.0.0.1

  for _ in $(seq 1 30); do
    if ip netns exec "$ns" vtysh -N "$ns" -c "show version" >/dev/null 2>&1; then
      ip netns exec "$ns" vtysh -N "$ns" -b
      return 0
    fi
    sleep 0.3
  done

  echo "FRR daemons failed to start in pathspace $ns" >&2
  return 1
}

wait_frr_bgp_up() {
  local ns="$1"
  local vrf="$2"
  local neighbor="$3"

  for _ in $(seq 1 60); do
    if ip netns exec "$ns" vtysh -N "$ns" -c "show bgp vrf ${vrf} neighbors ${neighbor}" |
      grep -q "BGP state = Established"; then
      return 0
    fi
    sleep 0.5
  done

  echo "BGP neighbor $neighbor in $ns ($vrf) failed to reach Established" >&2
  ip netns exec "$ns" vtysh -N "$ns" -c "show bgp vrf ${vrf} summary" >&2 || true
  return 1
}

wait_frr_bfd_up() {
  local ns="$1"
  local neighbor="$2"

  for _ in $(seq 1 40); do
    if ip netns exec "$ns" vtysh -N "$ns" -c "show bfd peer ${neighbor}" |
      grep -q "Status: up"; then
      return 0
    fi
    sleep 0.3
  done

  echo "BFD peer $neighbor in $ns failed to come up" >&2
  ip netns exec "$ns" vtysh -N "$ns" -c "show bfd peers" >&2 || true
  return 1
}

print_diagnostic_views() {
  local ns="$1"
  local tcpdump_log="${2:-}"
  local vici_uri="unix:///run/ipsec-ns/${ns}/charon.vici"

  echo "--- [View 1: Routing / BFD ($ns)] ---"
  ip netns exec "$ns" vtysh -N "$ns" -c "show bgp vrf all summary" || true
  ip netns exec "$ns" vtysh -N "$ns" -c "show bfd peers" || true

  echo "--- [View 2: IPsec / XFRM ($ns)] ---"
  if [[ -S "/run/ipsec-ns/${ns}/charon.vici" ]]; then
    swanctl --list-sas --uri "$vici_uri" || true
  fi
  ip netns exec "$ns" ip -s xfrm state || true
  ip netns exec "$ns" cat /proc/net/xfrm_stat || true

  echo "--- [View 3: Kernel / Packet ($ns)] ---"
  ip netns exec "$ns" ip route show table 100 || true
  ip netns exec "$ns" ip route show table 200 || true
  ip netns exec "$ns" nft list ruleset || true
  if [[ -n $tcpdump_log && -f $tcpdump_log ]]; then
    cat "$tcpdump_log" || true
  fi
}
