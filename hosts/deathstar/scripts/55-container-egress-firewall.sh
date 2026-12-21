#!/usr/bin/env bash
# nftables table `inet container_fw`, loaded at boot by container-fw.service:
#
# - forward: containers (Docker bridges) may not open connections to
#   CONTAINER_BLOCKED_DESTS (default: every private range) except
#   CONTAINER_ALLOWED_DESTS. Kata contains what runs *inside* a worker; this keeps
#   a worker (ARTEX or PentAGI) from scanning the LAN, the cluster or the gateway.
#   Replies to inbound connections (ct established) are not affected.
# - prerouting: when ARTEX_ENABLED=1, only ARTEX_PANEL_ALLOWED_SOURCES may reach the
#   ARTEX panel on HOST_IP:8787. A published port is DNATed to the container before
#   the input hook, so this filters at raw priority, ahead of Docker's NAT.
#
# A separate table: Docker's own rules never undo a drop here. Never enable
# nftables.service on this host (see 50-docker-api-firewall.sh).
set -euo pipefail
# Standalone runs (debugging) load host.env themselves; install.sh exports HOST_DIR.
if [ -z "${HOST_DIR:-}" ]; then
    HOST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    set -a; . "$HOST_DIR/host.env"; set +a
fi
. "$HOST_DIR/../lib/common.sh"

need_root
require_var HOST_IP CONTAINER_BLOCKED_DESTS

apt_install nftables

cidr='^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$'
[[ "$HOST_IP" =~ $cidr ]] || die "HOST_IP must be an IPv4 address"

blocked=""
for d in $CONTAINER_BLOCKED_DESTS; do
    [[ "$d" =~ $cidr ]] || die "bad entry in CONTAINER_BLOCKED_DESTS: $d"
    blocked="${blocked:+$blocked, }$d"
done

# ADDR[/LEN] or ADDR[/LEN]:PORT -> one accept rule per protocol.
allow_rules=""
for a in ${CONTAINER_ALLOWED_DESTS:-}; do
    addr="${a%%:*}" port=""
    [ "$addr" != "$a" ] && port="${a#*:}"
    [[ "$addr" =~ $cidr ]] || die "bad entry in CONTAINER_ALLOWED_DESTS: $a"
    if [ -n "$port" ]; then
        [[ "$port" =~ ^[0-9]+$ ]] || die "bad port in CONTAINER_ALLOWED_DESTS: $a"
        allow_rules+=$'\t\t'"ip daddr $addr tcp dport $port accept"$'\n'
        allow_rules+=$'\t\t'"ip daddr $addr udp dport $port accept"$'\n'
    else
        allow_rules+=$'\t\t'"ip daddr $addr accept"$'\n'
    fi
done

panel_chain=""
if [ "${ARTEX_ENABLED:-0}" = 1 ]; then
    require_var ARTEX_PANEL_ALLOWED_SOURCES
    srcs="$HOST_IP"
    for s in $ARTEX_PANEL_ALLOWED_SOURCES; do
        [[ "$s" =~ $cidr ]] || die "bad entry in ARTEX_PANEL_ALLOWED_SOURCES: $s"
        srcs="$srcs, $s"
    done
    panel_chain="	chain prerouting {
		type filter hook prerouting priority raw; policy accept;
		ip daddr $HOST_IP tcp dport 8787 ip saddr != { $srcs } counter drop
	}"
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/fw.nft" <<EOF
#!/usr/sbin/nft -f
# Managed by hosts/deathstar/scripts/55-container-egress-firewall.sh
table inet container_fw
delete table inet container_fw
table inet container_fw {
	set blocked {
		type ipv4_addr; flags interval;
		elements = { $blocked }
	}
	chain forward {
		type filter hook forward priority filter - 1; policy accept;
		iifname "docker0" jump egress
		iifname "br-*" jump egress
	}
	chain egress {
		# Container to container on a bridge stays inside Docker's own policy.
		oifname "docker0" return
		oifname "br-*" return
		ct state established,related accept
${allow_rules}		ip daddr @blocked counter drop
	}
${panel_chain}
}
EOF
if command -v nft >/dev/null; then
    nft -c -f "$tmp/fw.nft" || die "generated nft rules do not parse"
fi

dest=/etc/docker/container-fw.nft
rules_changed=0
install_file "$tmp/fw.nft" "$dest" 0644 && rules_changed=1
units_changed=0
install_file "$HOST_DIR/files/etc/systemd/system/container-fw.service" \
    /etc/systemd/system/container-fw.service 0644 && units_changed=1
install_file "$HOST_DIR/files/etc/systemd/system/docker.service.d/20-container-fw.conf" \
    /etc/systemd/system/docker.service.d/20-container-fw.conf 0644 && units_changed=1
[ "$units_changed" = 1 ] && run systemctl daemon-reload

if ! systemctl is-active --quiet container-fw.service 2>/dev/null; then
    run systemctl enable --now container-fw.service
    log "enabled and started container-fw.service"
else
    if [ "$rules_changed" = 1 ] || ! nft list table inet container_fw >/dev/null 2>&1; then
        run nft -f "$dest"
        log "loaded $dest"
    else
        log "firewall rules already loaded"
    fi
    systemctl is-enabled --quiet container-fw.service 2>/dev/null || run systemctl enable container-fw.service
fi
