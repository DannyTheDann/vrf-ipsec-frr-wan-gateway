#!/usr/bin/env bash
set -euo pipefail

# Install FRRouting (deb.frrouting.org noble frr-stable + frr-pythontools),
# strongSwan (charon-systemd + strongswan-swanctl, never strongswan-starter),
# sysctls, and hardened systemd drop-ins.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NODE=""

usage() {
  cat <<'EOF' >&2
Usage: install-frr-strongswan.sh --node <vps1-hub|vps2-edge-a|vps3-edge-b>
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
  *)
    usage
    ;;
  esac
done

case "$NODE" in
vps1-hub | vps2-edge-a | vps3-edge-b) ;;
*) usage ;;
esac

if [[ $EUID -ne 0 ]]; then
  echo "install-frr-strongswan.sh must run as root" >&2
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y curl ca-certificates gnupg nftables iproute2 tcpdump python3

install -d -m 0755 /etc/apt/keyrings
curl -fsSL https://deb.frrouting.org/frr/keys.gpg -o /etc/apt/keyrings/frr.gpg
cat <<'EOF' >/etc/apt/sources.list.d/frr.list
deb [signed-by=/etc/apt/keyrings/frr.gpg] https://deb.frrouting.org/frr noble frr-stable
EOF

apt-get update
apt-get install -y frr frr-pythontools charon-systemd strongswan-swanctl

systemctl disable --now strongswan-starter.service 2>/dev/null || true
systemctl mask strongswan-starter.service 2>/dev/null || true
if dpkg -s strongswan-starter >/dev/null 2>&1; then
  apt-get purge -y strongswan-starter
fi

install -m 0644 "${REPO_ROOT}/configs/sysctl/99-vrf-xfrm.conf" /etc/sysctl.d/99-vrf-xfrm.conf
sysctl -p /etc/sysctl.d/99-vrf-xfrm.conf

install -m 0640 -o frr -g frr "${REPO_ROOT}/configs/frr/daemons" /etc/frr/daemons
install -m 0640 -o frr -g frr "${REPO_ROOT}/configs/frr/${NODE}.conf" /etc/frr/frr.conf
install -d -m 0755 /etc/systemd/system/frr.service.d
install -m 0644 "${REPO_ROOT}/systemd/frr.service.d/hardening.conf" \
  /etc/systemd/system/frr.service.d/hardening.conf

install -m 0644 "${REPO_ROOT}/configs/swanctl/strongswan.conf" /etc/strongswan.conf
install -d -m 0750 /etc/swanctl/conf.d
install -d -m 0755 /etc/systemd/system/strongswan.service.d
install -m 0644 "${REPO_ROOT}/systemd/strongswan.service.d/hardening.conf" \
  /etc/systemd/system/strongswan.service.d/hardening.conf

vtysh --dryrun -f /etc/frr/frr.conf
systemctl daemon-reload
systemctl enable --now strongswan.service
systemctl enable --now frr.service
