# vrf-ipsec-frr-wan-gateway

Multi-tenant VRF-lite + strongSwan XFRM IPsec + FRR eBGP/BFD WAN gateway targeting 1 GB RAM Ubuntu 24.04 LTS nodes.

## Kernel and Routing Invariants

| Invariant | Configured Value | Why It Is Required |
| :--- | :--- | :--- |
| VRF Table Map | `vrf-tenant-a` -> `100`, `vrf-tenant-b` -> `200` | Isolates overlapping `10.10.0.0/24` tenant subnets |
| Unreachable VRF Default | `unreachable default metric 4278198272` (`[255/8192]`) | Stops VRF table misses from falling through to `main` |
| XFRM `if_id` Mapping | Tenant A: `101`, `102`; Tenant B: `201`, `202` (`mtu 1400`) | Binds `0.0.0.0/0` IPsec child SAs directly to VRF interfaces |
| Socket & Reverse Path Sysctls | `tcp_l3mdev_accept=0`, `udp_l3mdev_accept=0`, `rp_filter=0` (`all`, `default`, `vrf-*`, `xfrm-*`) | Isolates VRF sockets and overrides Linux `max(all, iface)` RP check |
| BFD Timer Budget | `300ms` rx / `300ms` tx / multiplier `3` (`~900ms` detect) | Subsecond failover vs `180s` BGP hold; UDP `3784` mutex via `stack-toggle.sh` |
| strongSwan Packaging | `charon-systemd` + `strongswan-swanctl` (`install_routes = 0`) | Atomic VICI reload without `strongswan-starter` or kernel route conflicts |
| PMTUD Protection | `tcp option maxseg size set rt mtu` + `tcp_mtu_probing=1` | Recovers bulk TCP when transit links drop ICMP `frag-needed` |

## Multi-VRF and XFRM Topology

```text
  Tenant A (10.10.0.0/24) ---+                  +--- vrf-tenant-a (table 100)
                             |                  |      +-- xfrm-a-1 (if_id 101, 172.16.101.0/30)
  [vrf-tenant-a / table 100] +==[ XFRM IPsec ]==+      +-- xfrm-a-2 (if_id 102, 172.16.102.0/30)
                             |  (0.0.0.0/0 TS)  |
  [vrf-tenant-b / table 200] +==[ charon-systemd]+-- vrf-tenant-b (table 200)
                             |    install_routes=0     +-- xfrm-b-1 (if_id 201, 172.16.201.0/30)
  Tenant B (10.10.0.0/24) ---+                         +-- xfrm-b-2 (if_id 202, 172.16.202.0/30)
```

## Task Runner (`./scripts/lab.sh`)

```bash
./scripts/lab.sh check                                 # Lint .sh/.yml, check LF endings (and vtysh/nft on Linux)
sudo ./scripts/lab.sh lab --node vps1-hub --wan-dev eth0  # Install FRR/strongSwan, sysctls, VRFs, and XFRM links
sudo ./scripts/lab.sh drill                            # Run all 4 isolated ip netns VRF/IPsec/BFD/PMTUD drills
./scripts/lab.sh clean                                 # Remove transient .log, .pid, .bak, and .tmp files
```

## Verification Status

- Local Windows host checks: `./scripts/lab.sh check` validates Unix LF line endings, `shellcheck -S warning`, `shfmt -d -i 2`, and `yamllint -d relaxed` across all `.sh` and `.yml` files.
- Pending Ubuntu 24.04 execution: `vtysh --dryrun -f`, `/usr/lib/frr/frr-reload.py --test`, `nft -c -f`, live `frr.service` + `strongswan.service` startup checks, and all 4 `ip netns` drills (`drills/01` through `drills/04`) execute in [.github/workflows/ci.yml](.github/workflows/ci.yml) on `ubuntu-24.04` or an Ubuntu 24.04 VM.

## Repository Layout

- `configs/`: FRR `daemons` + node configs, `swanctl` templates + `strongswan.conf`, `nftables`, and `99-vrf-xfrm.conf`
- `scripts/`: `lab.sh`, `setup-vrf-xfrm.sh`, `frr-apply.sh`, `render-swanctl.sh`, `install-frr-strongswan.sh`
- `drills/`: 4 isolated `ip netns` scripts using FRR `-N` pathspaces and `STRONGSWAN_CONF` VICI isolation
- `systemd/`: `frr.service.d/hardening.conf` and `strongswan.service.d/hardening.conf`
- `docs/`: ADRs and VRF/IPsec operations runbook


What Broke During Bring-Up
FRR CLI scraping vs. JSON: Early BFD, graceful-drain, and PMTUD drills broke on text output differences; switched the drills to parse vtysh JSON output directly.

Safety choice: Used Linux XFRM interfaces enslaved to VRFs instead of legacy VTIs to keep tenant routing tables isolated without endpoint limits.
