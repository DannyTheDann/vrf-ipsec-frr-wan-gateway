# ADR 0001: VRF l3mdev Socket Isolation, XFRM Interfaces, and rp_filter=0

## Context

Terminating identical `10.10.0.0/24` tenant subnets in `vrf-tenant-a` (table `100`) and `vrf-tenant-b` (table `200`) over IKEv2 IPsec on Ubuntu 24.04 triggers three Linux kernel failure modes unless explicitly constrained:

1. If a VRF table has no matching route, Linux falls through to the `main` routing table and leaks tenant traffic across the host uplink.
2. Linux evaluates reverse-path filtering as `max(net.ipv4.conf.all.rp_filter, net.ipv4.conf.<iface>.rp_filter)`. Setting `rp_filter=0` only on `all` leaves per-device Ubuntu defaults (`2` or `1`) active on newly created `vrf-*` and `xfrm-*` devices, silently dropping asymmetric or decapsulated XFRM packets.
3. With `tcp_l3mdev_accept=1` or `udp_l3mdev_accept=1`, unbound sockets in the default VRF silently accept VRF-scoped BGP/BFD packets across tenant boundaries, while `frrinit.sh` fails to drop privileges under `ProtectSystem=strict` if `AmbientCapabilities=` or missing bounding capabilities block `lib/privs.c`.

## Decision

1. Slave `xfrm-a-1` (`if_id 101`), `xfrm-a-2` (`if_id 102`) to `vrf-tenant-a` (`table 100`) and `xfrm-b-1` (`if_id 201`), `xfrm-b-2` (`if_id 202`) to `vrf-tenant-b` (`table 200`), each at `mtu 1400`, and install `ip route replace table <N> unreachable default metric 4278198272` (`[255/8192]` in FRR).
2. Configure `charon.install_routes = 0` in `configs/swanctl/strongswan.conf` and `0.0.0.0/0` selectors in `swanctl.conf` using `charon-systemd` + `strongswan-swanctl` (`ExecStartPost=/usr/sbin/swanctl --load-all`), keeping FRR BGP as the sole route installer.
3. Enforce `net.ipv4.tcp_l3mdev_accept=0`, `net.ipv4.udp_l3mdev_accept=0`, and `rp_filter=0` across `all`, `default`, and every `vrf-*` / `xfrm-*` interface in `configs/sysctl/99-vrf-xfrm.conf` and `scripts/setup-vrf-xfrm.sh`.
4. Set `frr.service` drop-in `CapabilityBoundingSet=CAP_SETUID CAP_SETGID CAP_SYS_ADMIN CAP_CHOWN CAP_DAC_OVERRIDE CAP_DAC_READ_SEARCH CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE` without `AmbientCapabilities=` so `frrinit.sh` initializes and daemons drop privileges cleanly.

## Rejected Alternatives

- Policy-based IPsec (`VTI` or raw `xfrm policy` without `if_id` devices): requires per-subnet SPD selectors instead of `0.0.0.0/0`, breaks dynamic BGP route injection, and complicates overlapping VRF multiplexing over one WAN IP.
- `strongswan-starter` (`ipsec.conf`): legacy stroke interface lacks atomic VICI reload via `swanctl --load-all` and conflicts with `charon-systemd` unit hardening.
- Setting `AmbientCapabilities=` on `frr.service`: unnecessary on a root-started `frrinit.sh` wrapper and interferes with FRR internal `lib/privs.c` capability management.

## Consequences

- Overlapping `10.10.0.0/24` prefixes coexist in kernel tables `100` and `200` with zero fallback into `main`.
- Any newly added `vrf-*` or `xfrm-*` interface must disable `rp_filter` dynamically inside `setup-vrf-xfrm.sh` as well as in `99-vrf-xfrm.conf`.

## Verification Command

```bash
sudo bash drills/01-overlapping-vrf-isolation.sh
```
