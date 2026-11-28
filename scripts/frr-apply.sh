#!/usr/bin/env bash
set -euo pipefail

# Validate and apply an FRR integrated config using vtysh --dryrun -f and frr-reload.py.

CANDIDATE=""
TARGET="/etc/frr/frr.conf"

usage() {
  cat <<'EOF' >&2
Usage: frr-apply.sh [--target /etc/frr/frr.conf] <candidate.conf>
EOF
  exit 2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
  --target)
    [[ $# -ge 2 ]] || usage
    TARGET="$2"
    shift 2
    ;;
  -*)
    usage
    ;;
  *)
    [[ -z $CANDIDATE ]] || usage
    CANDIDATE="$1"
    shift
    ;;
  esac
done

[[ -n $CANDIDATE && -f $CANDIDATE ]] || usage

if [[ $EUID -ne 0 ]]; then
  echo "frr-apply.sh must run as root" >&2
  exit 1
fi

vtysh --dryrun -f "$CANDIDATE"
/usr/lib/frr/frr-reload.py --test --input "$CANDIDATE"

if [[ -f $TARGET && "$(readlink -f "$CANDIDATE")" != "$(readlink -f "$TARGET")" ]]; then
  cp -a "$TARGET" "${TARGET}.pre-apply.bak"
fi
install -m 0640 -o frr -g frr "$CANDIDATE" "$TARGET"

/usr/lib/frr/frr-reload.py --reload --input "$TARGET"
vtysh -c "show bgp vrf all summary"
vtysh -c "show bfd peers"
