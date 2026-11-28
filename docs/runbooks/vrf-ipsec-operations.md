# Runbook: Multi-VRF IPsec and FRR Operations

## 1. Validate Static Configs and Reload Safely

Run static checks locally or in CI:

```bash
./scripts/lab.sh check
```

Validate and apply an updated FRR configuration on a live Ubuntu 24.04 gateway:

```bash
sudo ./scripts/frr-apply.sh configs/frr/vps1-hub.conf
```

`frr-apply.sh` runs `vtysh --dryrun -f` and `/usr/lib/frr/frr-reload.py --test` before copying `/etc/frr/frr.conf` and invoking `frr-reload.py --reload`.

## 2. Render strongSwan XFRM Configuration

Render `/etc/swanctl/swanctl.conf` from `configs/swanctl/*.conf.tmpl` using host IPs in `peers.env` and secrets in `/etc/swanctl/conf.d/`:

```bash
sudo ./scripts/render-swanctl.sh --node vps1-hub --peers-env /root/peers.env
sudo swanctl --load-all
```

## 3. Graceful Maintenance Drain

Inject RFC 8326 `(65535, 0)` prior to taking a tunnel offline:

```bash
sudo vtysh -c "configure terminal" \
  -c "router bgp 65101 vrf vrf-tenant-a" \
  -c "bgp graceful-shutdown" \
  -c "end"
```

## 4. Three Diagnostic Views

1. Routing and BFD: `sudo vtysh -c "show bgp vrf all summary"`, `sudo vtysh -c "show bfd peers"`
2. IPsec and XFRM: `sudo swanctl --list-sas`, `sudo ip -s xfrm state`, `cat /proc/net/xfrm_stat`
3. Kernel and packet: `ip route show table 100`, `ip route show table 200`, `sudo nft list ruleset`, `sudo tcpdump -nn -i xfrm-a-1`
