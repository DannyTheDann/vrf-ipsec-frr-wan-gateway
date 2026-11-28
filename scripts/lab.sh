#!/usr/bin/env bash
set -euo pipefail

# Task runner for vrf-ipsec-frr-wan-gateway: check, lab, drill, clean.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

usage() {
  cat <<'EOF' >&2
Usage: ./scripts/lab.sh <check|lab|drill|clean> [args]
EOF
  exit 2
}

augment_windows_path() {
  if [[ -n ${LOCALAPPDATA:-} ]]; then
    local pkg_root="${LOCALAPPDATA}/Microsoft/WinGet/Packages"
    local links_dir="${LOCALAPPDATA}/Microsoft/WinGet/Links"
    local d
    [[ -d $links_dir ]] && PATH="${links_dir}:${PATH}"
    if [[ -d $pkg_root ]]; then
      for d in "$pkg_root"/koalaman.shellcheck_* "$pkg_root"/mvdan.shfmt_*; do
        [[ -d $d ]] && PATH="${d}:${PATH}"
      done
    fi
  fi
  if [[ -n ${USERPROFILE:-} && -d "${USERPROFILE}/.local/bin" ]]; then
    PATH="${USERPROFILE}/.local/bin:${PATH}"
  fi
  export PATH
}

check_lf_endings() {
  local py=""
  if command -v python3 >/dev/null 2>&1; then
    py="python3"
  elif command -v python >/dev/null 2>&1; then
    py="python"
  else
    echo "Missing python/python3 for LF byte check" >&2
    return 1
  fi

  "$py" - "$REPO_ROOT" <<'PY'
import os
import sys

root = sys.argv[1]
exts = (".sh", ".conf", ".service", ".yml", ".yaml", ".nft", ".tmpl")
targets = []
for dirpath, _, filenames in os.walk(root):
    rel_parts = os.path.relpath(dirpath, root).split(os.sep)
    if ".git" in rel_parts:
        continue
    for name in filenames:
        if name.endswith(exts):
            targets.append(os.path.join(dirpath, name))

hook = os.path.join(root, ".git", "hooks", "commit-msg")
if os.path.isfile(hook):
    targets.append(hook)

crlf = []
for path in sorted(targets):
    with open(path, "rb") as fh:
        if b"\r\n" in fh.read():
            crlf.append(path)

if crlf:
    print("CRLF detected in:", crlf, file=sys.stderr)
    sys.exit(1)
print(f"LF check passed ({len(targets)} files)")
PY
}

cmd_check() {
  augment_windows_path

  local -a sh_files=()
  local -a yml_files=()
  local f

  while IFS= read -r -d '' f; do
    sh_files+=("$f")
  done < <(find "$REPO_ROOT" -path '*/.git' -prune -o -type f -name '*.sh' -print0 | LC_ALL=C sort -z)

  while IFS= read -r -d '' f; do
    yml_files+=("$f")
  done < <(find "$REPO_ROOT" -path '*/.git' -prune -o -type f \( -name '*.yml' -o -name '*.yaml' \) -print0 | LC_ALL=C sort -z)

  check_lf_endings

  if [[ ${#sh_files[@]} -eq 0 ]]; then
    echo "No .sh files found" >&2
    return 1
  fi

  shellcheck -S warning "${sh_files[@]}"
  shfmt -d -i 2 "${sh_files[@]}"
  if [[ ${#yml_files[@]} -gt 0 ]]; then
    yamllint -d relaxed "${yml_files[@]}"
  fi
  echo "Static linters passed (${#sh_files[@]} .sh, ${#yml_files[@]} .yml)"

  if [[ "$(uname -s)" != "Linux" ]]; then
    echo "Pending Ubuntu 24.04: vtysh --dryrun -f, frr-reload.py --test, nft -c -f, and 4 ip netns drills"
    return 0
  fi

  if command -v vtysh >/dev/null 2>&1; then
    local cfg
    for cfg in "${REPO_ROOT}"/configs/frr/*.conf; do
      if [[ $EUID -eq 0 ]]; then
        vtysh --dryrun -f "$cfg"
      elif sudo -n true 2>/dev/null; then
        sudo vtysh --dryrun -f "$cfg"
      else
        echo "Skipping vtysh --dryrun -f (requires root/sudo)"
        break
      fi
    done
  else
    echo "Pending Ubuntu 24.04: vtysh not installed"
  fi

  if [[ -x /usr/lib/frr/frr-reload.py ]] && systemctl is-active --quiet frr.service 2>/dev/null; then
    local short_host
    short_host="$(hostname -s)"
    local host_conf="${REPO_ROOT}/configs/frr/${short_host}.conf"
    if [[ -f $host_conf ]]; then
      if [[ $EUID -eq 0 ]]; then
        /usr/lib/frr/frr-reload.py --test --input "$host_conf"
      elif sudo -n true 2>/dev/null; then
        sudo /usr/lib/frr/frr-reload.py --test --input "$host_conf"
      fi
    fi
  else
    echo "Pending live FRR daemon: frr-reload.py --test"
  fi

  if command -v nft >/dev/null 2>&1; then
    local ruleset
    for ruleset in "${REPO_ROOT}"/configs/nftables/*.nft; do
      if [[ $EUID -eq 0 ]]; then
        nft -c -f "$ruleset"
      elif sudo -n true 2>/dev/null; then
        sudo nft -c -f "$ruleset"
      else
        echo "Skipping nft -c -f (requires root/sudo)"
        break
      fi
    done
  else
    echo "Pending Ubuntu 24.04: nft not installed"
  fi
}

cmd_lab() {
  if [[ "$(uname -s)" != "Linux" ]]; then
    echo "lab subcommand requires Ubuntu 24.04 Linux" >&2
    exit 1
  fi
  local node=""
  local wan_dev=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
    --node)
      [[ $# -ge 2 ]] || usage
      node="$2"
      shift 2
      ;;
    --wan-dev)
      [[ $# -ge 2 ]] || usage
      wan_dev="$2"
      shift 2
      ;;
    *)
      usage
      ;;
    esac
  done
  if [[ -z $node || -z $wan_dev ]]; then
    echo "Usage: sudo ./scripts/lab.sh lab --node <vps1-hub|vps2-edge-a|vps3-edge-b> --wan-dev <eth0>" >&2
    exit 2
  fi
  bash "${REPO_ROOT}/scripts/install-frr-strongswan.sh" --node "$node"
  bash "${REPO_ROOT}/scripts/setup-vrf-xfrm.sh" --node "$node" --wan-dev "$wan_dev"
}

cmd_drill() {
  if [[ "$(uname -s)" != "Linux" ]]; then
    echo "ip netns drills require Ubuntu 24.04 Linux; run in CI or Ubuntu VM" >&2
    exit 1
  fi
  if [[ $EUID -ne 0 ]]; then
    echo "drill subcommand must run as root" >&2
    exit 1
  fi
  bash "${REPO_ROOT}/drills/01-overlapping-vrf-isolation.sh"
  bash "${REPO_ROOT}/drills/02-bfd-subsecond-failover.sh"
  bash "${REPO_ROOT}/drills/03-graceful-shutdown-drain.sh"
  bash "${REPO_ROOT}/drills/04-pmtud-mtu-blackhole.sh"
}

cmd_clean() {
  find "$REPO_ROOT" -path '*/.git' -prune -o -type f \
    \( -name '*.log' -o -name '*.pid' -o -name '*.bak' -o -name '*.tmp' \) \
    -delete
}

main() {
  [[ $# -ge 1 ]] || usage
  local subcmd="$1"
  shift
  case "$subcmd" in
  check) cmd_check "$@" ;;
  lab) cmd_lab "$@" ;;
  drill) cmd_drill "$@" ;;
  clean) cmd_clean "$@" ;;
  *) usage ;;
  esac
}

main "$@"
