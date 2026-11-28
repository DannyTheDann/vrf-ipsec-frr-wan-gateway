# ADR 0002: BFD Mutual Exclusion, Graceful Shutdown, and PMTUD Recovery

## Context

Running FRR (`zebra` + `bgpd` + `bfdd`) alongside BIRD 2 on the same 1 GB RAM host causes an immediate UDP port `3784` bind collision if both BFD daemons run simultaneously. On the data plane, silent link blackholes keep default `180s` BGP sessions up for minutes unless BFD detects failure, while WAN paths narrower than the `1400` byte XFRM MTU stall bulk TCP transfers whenever intermediate hops drop ICMP `frag-needed` packets.

## Decision

1. Configure FRR BFD profile `wan-300ms` (`receive-interval 300`, `transmit-interval 300`, `detect-multiplier 3`) on VRF BGP peers (`UDP 3784/3785` permitted strictly on `xfrm-*` devices in `nftables`), yielding subsecond failover (<1s) versus `180s` BGP hold timers.
2. Keep `bfdd=yes` in standalone Repo 2 configs and delegate single-host coexistence ownership to Repo 1 `stack-toggle.sh`: `stack-toggle.sh vrf-ipsec` enables `bfdd=yes` and stops `bird`, while `all` or `bgp` disables `bfdd=no` so BIRD retains UDP `3784`.
3. Configure RFC 8326 `GRACEFUL_SHUTDOWN` (`65535:0`) community matching in `RM_INGRESS` (`set local-preference 0`) so operators drain tunnels with `bgp graceful-shutdown` before session teardown.
4. Set `net.ipv4.tcp_mtu_probing=1` in `99-vrf-xfrm.conf` and clamp TCP MSS (`tcp flags & (syn | rst) == syn tcp option maxseg size set rt mtu`) in `nftables` to recover from PMTUD blackholes.

## Rejected Alternatives

- Aggressive BGP timers alone (`timers bgp 1 3`): burns control-plane CPU on 1 GB RAM hosts and cannot match 300ms BFD hardware/kernel-paced liveness checks.
- Running both BIRD BFD and FRR `bfdd` concurrently: fails deterministically on `bind(0.0.0.0:3784): Address already in use`.
- Lowering tunnel MTU blindly to `1200` everywhere without MSS clamping or PLPMTUD: wastes encapsulation bandwidth on standard 1500B paths and still breaks if a transit link drops below `1200` without ICMP `frag-needed`.

## Consequences

- Operators must switch stacks through `stack-toggle.sh` during single-host coexistence tests rather than starting `bird` and `bfdd` manually at the same time.
- Both `vtysh --dryrun -f` and `frr-reload.py --test` catch invalid policy or BFD edits before live daemon reload.

## Verification Command

```bash
sudo bash drills/02-bfd-subsecond-failover.sh && sudo bash drills/04-pmtud-mtu-blackhole.sh
```
