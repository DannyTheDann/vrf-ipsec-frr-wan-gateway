# Verification Evidence

Populate this directory with live captures from Ubuntu 24.04 CI or Gate 3 VPS cutover:

- `frr-vrf-summary.txt`: `vtysh -c "show bgp vrf all summary"` and `show bfd peers`
- `swanctl-sas.txt`: `swanctl --list-sas` confirming `if_id_in` / `if_id_out`
- `xfrm-stat.txt`: `ip -s xfrm state` and `/proc/net/xfrm_stat`
- `pmtud-tcpdump.txt`: `tcpdump` capture from PMTUD blackhole and MSS clamp recovery
- `ci-drill-summary.txt`: output from `sudo ./scripts/lab.sh drill`
