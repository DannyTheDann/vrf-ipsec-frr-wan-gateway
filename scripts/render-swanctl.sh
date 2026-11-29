#!/usr/bin/env bash
set -euo pipefail

# Render swanctl.conf from template without committing secrets to Git.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NODE=""
PEERS_ENV=""
OUT_FILE="/etc/swanctl/swanctl.conf"

usage() {
  cat <<'EOF' >&2
Usage: render-swanctl.sh --node <vps1-hub|vps2-edge-a|vps3-edge-b> --peers-env <file> [--out /etc/swanctl/swanctl.conf]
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
  --peers-env)
    [[ $# -ge 2 ]] || usage
    PEERS_ENV="$2"
    shift 2
    ;;
  --out)
    [[ $# -ge 2 ]] || usage
    OUT_FILE="$2"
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

if [[ -z $PEERS_ENV || ! -f $PEERS_ENV ]]; then
  echo "Missing peers env file: $PEERS_ENV" >&2
  exit 1
fi

# shellcheck source=/dev/null
source "$PEERS_ENV"

install -d -m 0750 "$(dirname "$OUT_FILE")"
sed \
  -e "s|@VPS1_PUBLIC_IP@|${VPS1_PUBLIC_IP:?missing VPS1_PUBLIC_IP}|g" \
  -e "s|@VPS2_PUBLIC_IP@|${VPS2_PUBLIC_IP:?missing VPS2_PUBLIC_IP}|g" \
  -e "s|@VPS3_PUBLIC_IP@|${VPS3_PUBLIC_IP:?missing VPS3_PUBLIC_IP}|g" \
  "${REPO_ROOT}/configs/swanctl/${NODE}.conf.tmpl" >"$OUT_FILE"
chmod 0640 "$OUT_FILE"
