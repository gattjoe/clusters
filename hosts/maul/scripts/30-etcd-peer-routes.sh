#!/usr/bin/env bash
# Make Maul reach the other control-plane nodes from K3S_NODE_IP.
# Maul has a second address, and the kernel chooses PRIMARY_IP as the source toward the other nodes. etcd
# checks the connecting address against the peer certificate (which lists K3S_NODE_IP only), so it rejects
# every connection ("tls: ... does not match any of DNSNames"). Kenobi's join stalled on exactly this; an
# already-open connection (Vader's) hides it until the next reconnect. Pinning `src` on a host route fixes it.
set -euo pipefail
# Standalone runs (debugging) load host.env themselves; install.sh exports HOST_DIR.
if [ -z "${HOST_DIR:-}" ]; then
    HOST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    set -a; . "$HOST_DIR/host.env"; set +a
fi
. "$HOST_DIR/../lib/common.sh"

need_root
require_var IFACE K3S_NODE_IP PEER_IPS

ip link show "$IFACE" >/dev/null 2>&1 || die "interface $IFACE not found"
# The pinned source must be an address this host owns, or `ip route replace ... src` is meaningless.
ip -4 addr show dev "$IFACE" | grep -qF "inet $K3S_NODE_IP/" \
    || die "$K3S_NODE_IP is not assigned to $IFACE (10-egress-ip.sh adds it)"

# Runtime (no k3s restart; new etcd connections pick it up).
for peer in $PEER_IPS; do
    if [ "$(ip -4 route get "$peer" | sed -n 's/.* src \([0-9.]*\).*/\1/p')" = "$K3S_NODE_IP" ]; then
        log "$peer already routed from $K3S_NODE_IP"
    else
        run ip route replace "$peer/32" dev "$IFACE" src "$K3S_NODE_IP"
        log "$peer now routed from $K3S_NODE_IP (runtime)"
    fi
done

# Persist across reboots.
if command -v nmcli >/dev/null && nmcli -t -f DEVICE connection show --active | grep -qx "$IFACE"; then
    conn="$(nmcli -t -f NAME,DEVICE connection show --active | awk -F: -v d="$IFACE" '$2==d{print $1; exit}')"
    for peer in $PEER_IPS; do
        if grep -qF "$peer/32" <<<"$(nmcli -g ipv4.routes connection show "$conn")"; then
            log "NetworkManager profile '$conn' already has a route for $peer"
        else
            run nmcli connection modify "$conn" +ipv4.routes "$peer/32 0.0.0.0 src=$K3S_NODE_IP"
            log "persisted $peer in NetworkManager profile '$conn' (applies at next activation)"
        fi
    done
elif [ -d /etc/netplan ]; then
    np="$(netplan get "ethernets.$IFACE" 2>/dev/null || true)"
    case "$np" in ""|null*) die "netplan has no ethernets.$IFACE; refusing to write a conflicting definition" ;; esac
    dest=/etc/netplan/61-etcd-peer-routes.yaml
    tmp="$(mktemp)"
    trap 'rm -f "$tmp"' EXIT
    {
        printf 'network:\n  version: 2\n  ethernets:\n    %s:\n      routes:\n' "$IFACE"
        for peer in $PEER_IPS; do
            printf '        - to: %s/32\n          scope: link\n          from: %s\n' "$peer" "$K3S_NODE_IP"
        done
    } >"$tmp"
    if install_file "$tmp" "$dest" 0600; then
        # Roll back so a broken file can't take the node offline at next boot.
        run netplan generate || { run rm -f "$dest"; die "netplan generate failed; removed $dest"; }
    fi
else
    log "WARNING: no NetworkManager/netplan found; routes are runtime-only"
fi
