# Maul host config

Host setup for the Maul NUC (K3s control plane). Run on the host as root.

## Quick start

```bash
git clone <repo-url> pathfinder && cd pathfinder/hosts/maul
$EDITOR host.env              # confirm IFACE (check with `ip -br link`) and the IPs
sudo ./install.sh --dry-run   # show what would change
sudo ./install.sh
```

Then run the Verify steps below. To pick up later changes: `git pull`, then re-run `sudo ./install.sh` (idempotent).

Edit `host.env` first (interface and IPs). `install.sh` sources it and the scripts as root, so keep the checkout root-owned or review it before running. Requires `arping`; netplan hosts must already define the NIC under `ethernets:`.

## Scripts (run order)

| Script | Purpose |
|--------|---------|
| `10-egress-ip.sh` | Adds `EGRESS_IP2` as a secondary address on `IFACE` (runtime + persisted via NetworkManager or netplan). Used by `egress-proxy/` as the source IP for sandbox egress. |
| `20-disable-ipv6.sh` | Disables IPv6 (`/etc/sysctl.d/60-disable-ipv6.conf`, applied immediately). Maul has no working v6 route, and AAAA-preferring lookups made image pulls from dual-stack CDNs (cdn01.quay.io) time out. |
| `25-dns-resolver.sh` | Points `/etc/resolv.conf` at the DHCP nameserver (the UDM) if it currently uses a local stub (`127.0.0.53`); otherwise does nothing. Same script on all three cluster hosts; see "Host DNS" in `hosts/README.md`. |
| `30-etcd-peer-routes.sh` | Pins the source address (`K3S_NODE_IP`) of host routes to the other control-plane nodes (`PEER_IPS`). Without it the kernel uses `PRIMARY_IP`, and etcd rejects the connection because the peer certificate lists only the node IP (this stalled Kenobi's join). Runtime plus NetworkManager/netplan. No k3s restart. |
| `90-sshd.sh` | Installs `/etc/ssh/sshd_config` and `sshd_config.d/ssh-audit_hardening.conf` (same on all four hosts): key-only login, hardware-backed key types only (YubiKey FIDO2 or Secure Enclave). Checks the effective config with `sshd -T` (fails if another `sshd_config.d` drop-in, e.g. Ubuntu's `50-cloud-init.conf`, re-enables passwords or root login) and rolls back on any failure before reloading `ssh`. Keep a session open while running it. |

## Verify

```bash
ip -4 addr show dev "$IFACE"          # both IPs present
arping -c2 -I "$IFACE" "$EGRESS_IP2"  # from another host on the VLAN
sysctl net.ipv6.conf.all.disable_ipv6  # = 1
for p in $PEER_IPS; do ip -4 route get "$p"; done  # each shows src $K3S_NODE_IP
curl -sI --max-time 10 https://cdn01.quay.io/ | head -3  # connects (getent still lists AAAA records; that's DNS, not the kernel)
```

## Rollback

```bash
sudo ip addr del "$EGRESS_IP2/$PREFIX" dev "$IFACE"
# then remove it from the NM profile (nmcli connection modify <conn> -ipv4.addresses ...)
# or delete /etc/netplan/60-egress-ip.yaml

# etcd peer routes (30-etcd-peer-routes.sh): remove the runtime routes and the persisted ones.
# Removing them breaks Maul's etcd peer connections (new ones come from PRIMARY_IP and are rejected) until they are restored.
for p in $PEER_IPS; do sudo ip route del "$p/32" dev "$IFACE"; done
# NetworkManager: nmcli connection modify <conn> -ipv4.routes "<peer>/32 0.0.0.0 src=$K3S_NODE_IP"   (per peer)
# netplan: delete /etc/netplan/61-etcd-peer-routes.yaml && sudo netplan apply
```

To re-enable IPv6: `sudo rm /etc/sysctl.d/60-disable-ipv6.conf && sudo sysctl -w net.ipv6.conf.all.disable_ipv6=0 net.ipv6.conf.default.disable_ipv6=0`.

Persisted routes (`30-etcd-peer-routes.sh`) apply only at the next activation. Before relying on them across a reboot, run `sudo nmcli device reapply "$IFACE"` (NetworkManager) or `sudo netplan try` (netplan) with console access ready, then re-run the `ip route get` check under Verify.

Reserve `EGRESS_IP2` in UniFi (outside the DHCP pool) before running.
