#!/usr/bin/env bash
# Limit the Docker TLS API port to DOCKER_API_ALLOWED_SOURCES (plus HOST_IP)
# with an nftables table of our own, loaded at boot by docker-api-firewall.service.
# This also keeps worker containers (172.x sources) off the API. mTLS
# (60-docker-tls.sh) is the main control; this is the second one.
#
# Never enable nftables.service on this host: its stock /etc/nftables.conf
# flushes the whole ruleset, Docker's NAT and isolation rules included.
set -euo pipefail
# Standalone runs (debugging) load host.env themselves; install.sh exports HOST_DIR.
if [ -z "${HOST_DIR:-}" ]; then
    HOST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    set -a; . "$HOST_DIR/host.env"; set +a
fi
. "$HOST_DIR/../lib/common.sh"

need_root
require_var HOST_IP DOCKER_API_PORT DOCKER_API_ALLOWED_SOURCES
[[ "$DOCKER_API_PORT" =~ ^[0-9]+$ ]] || die "DOCKER_API_PORT must be a number"

apt_install nftables

ipv4='^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$'
[[ "$HOST_IP" =~ $ipv4 ]] || die "HOST_IP must be an IPv4 address"
srcs="$HOST_IP"
for s in $DOCKER_API_ALLOWED_SOURCES; do
    [[ "$s" =~ $ipv4 ]] || die "bad entry in DOCKER_API_ALLOWED_SOURCES: $s"
    [ "$s" = "$HOST_IP" ] || srcs="$srcs, $s"
done

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/fw.nft" <<EOF
#!/usr/sbin/nft -f
# Managed by hosts/deathstar/scripts/50-docker-api-firewall.sh
# Only these sources may reach the Docker TLS API. inet family: IPv6 packets
# never match the ip saddr rule, so they fall through to the drop.
table inet docker_api
delete table inet docker_api
table inet docker_api {
	chain input {
		type filter hook input priority filter; policy accept;
		tcp dport $DOCKER_API_PORT ip saddr { $srcs } accept
		tcp dport $DOCKER_API_PORT counter drop
	}
}
EOF
if command -v nft >/dev/null; then
    nft -c -f "$tmp/fw.nft" || die "generated nft rules do not parse"
fi

dest=/etc/docker/docker-api-firewall.nft
rules_changed=0
install_file "$tmp/fw.nft" "$dest" 0644 && rules_changed=1
if install_file "$HOST_DIR/files/etc/systemd/system/docker-api-firewall.service" \
        /etc/systemd/system/docker-api-firewall.service 0644; then
    run systemctl daemon-reload
fi

# Load atomically with nft -f rather than restarting the unit: a restart would
# drop the table for a moment and restart Docker with it (Requires=).
if ! systemctl is-active --quiet docker-api-firewall.service 2>/dev/null; then
    run systemctl enable --now docker-api-firewall.service
    log "enabled and started docker-api-firewall.service"
else
    if [ "$rules_changed" = 1 ] || ! nft list table inet docker_api >/dev/null 2>&1; then
        run nft -f "$dest"
        log "loaded $dest"
    else
        log "firewall rules already loaded"
    fi
    if ! systemctl is-enabled --quiet docker-api-firewall.service 2>/dev/null; then
        run systemctl enable docker-api-firewall.service
    fi
fi
