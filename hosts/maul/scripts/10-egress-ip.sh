#!/usr/bin/env bash
# Add the sandbox egress IP as a secondary address on the primary NIC.
# The egress-proxy (hostNetwork) binds outbound connections to this IP so
# UniFi can apply a separate policy to sandbox traffic.
set -euo pipefail
# Standalone runs (debugging) load host.env themselves; install.sh exports HOST_DIR.
if [ -z "${HOST_DIR:-}" ]; then
    HOST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    set -a; . "$HOST_DIR/host.env"; set +a
fi
. "$HOST_DIR/../lib/common.sh"

need_root
require_var IFACE EGRESS_IP2 PREFIX

ip link show "$IFACE" >/dev/null 2>&1 || die "interface $IFACE not found"

has_addr() { grep -qF "inet $EGRESS_IP2/" <<<"$(ip -4 addr show dev "$IFACE")"; }

# Refuse to claim an address another host already answers for.
if ! has_addr; then
    command -v arping >/dev/null || die "arping not installed (needed for duplicate-address check)"
    arping -V 2>&1 | grep -qi iputils || die "need iputils-arping (found a different arping); apt install iputils-arping"
    # iputils: exit 0 = nobody answered, 1 = duplicate, 2 = probe error (output shown, not hidden)
    rc=0; arping -D -I "$IFACE" -c 2 "$EGRESS_IP2" || rc=$?
    case "$rc" in
        0) ;;
        1) die "$EGRESS_IP2 is already in use on the VLAN" ;;
        *) die "arping probe failed (exit $rc) on $IFACE; see output above" ;;
    esac
    run ip addr add "$EGRESS_IP2/$PREFIX" dev "$IFACE"
    log "added $EGRESS_IP2/$PREFIX to $IFACE (runtime)"
else
    log "$EGRESS_IP2 already on $IFACE"
fi

# Persist across reboots.
if command -v nmcli >/dev/null && nmcli -t -f DEVICE connection show --active | grep -qx "$IFACE"; then
    conn="$(nmcli -t -f NAME,DEVICE connection show --active | awk -F: -v d="$IFACE" '$2==d{print $1; exit}')"
    if grep -qF "$EGRESS_IP2/" <<<"$(nmcli -g ipv4.addresses connection show "$conn")"; then
        log "NetworkManager profile '$conn' already has $EGRESS_IP2"
    else
        run nmcli connection modify "$conn" +ipv4.addresses "$EGRESS_IP2/$PREFIX"
        log "persisted in NetworkManager profile '$conn'"
    fi
elif [ -d /etc/netplan ]; then
    # Our file only merges extra addresses; it needs the NIC defined elsewhere under the same key.
    np="$(netplan get "ethernets.$IFACE" 2>/dev/null || true)"
    case "$np" in ""|null*) die "netplan has no ethernets.$IFACE; refusing to write a conflicting definition" ;; esac
    dest=/etc/netplan/60-egress-ip.yaml
    tmp="$(mktemp)"
    trap 'rm -f "$tmp"' EXIT
    cat >"$tmp" <<YAML
network:
  version: 2
  ethernets:
    $IFACE:
      addresses: [$EGRESS_IP2/$PREFIX]
YAML
    if install_file "$tmp" "$dest" 0600; then
        # Roll back so a broken file can't take the node offline at next boot.
        run netplan generate || { run rm -f "$dest"; die "netplan generate failed; removed $dest"; }
    fi
else
    log "WARNING: no NetworkManager/netplan found; address is runtime-only"
fi
