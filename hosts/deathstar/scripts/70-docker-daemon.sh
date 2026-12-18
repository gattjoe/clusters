#!/usr/bin/env bash
# Configure dockerd: Kata as the default runtime for every container, mutual
# TLS on HOST_IP:DOCKER_API_PORT, live-restore (workers survive a daemon
# restart), and a hard dependency on docker-api-firewall.service.
#
# PentAGI never sets a runtime on the workers it creates, so the daemon default
# decides: every worker is a Kata VM. Its own control plane runs on Vader, so
# nothing here needs runc (runc stays available with --runtime runc).
set -euo pipefail
# Standalone runs (debugging) load host.env themselves; install.sh exports HOST_DIR.
if [ -z "${HOST_DIR:-}" ]; then
    HOST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    set -a; . "$HOST_DIR/host.env"; set +a
fi
. "$HOST_DIR/../lib/common.sh"

need_root
require_var HOST_IP DOCKER_API_PORT

if [ "$DRY_RUN" != 1 ]; then
    for f in /opt/kata/bin/containerd-shim-kata-v2 /etc/docker/tls/server-cert.pem /etc/docker/docker-api-firewall.nft; do
        [ -e "$f" ] || die "$f missing: run the earlier scripts first"
    done
fi

json="$HOST_DIR/files/etc/docker/daemon.json"
if command -v dockerd >/dev/null; then
    dockerd --validate --config-file "$json" >/dev/null || die "dockerd rejects $json"
fi

# Drop-in: keep the packaged ExecStart (socket activation via -H fd://) and add
# the TCP listener after it. The TLS settings live in daemon.json; a "hosts"
# key there would clash with the -H flag systemd already passes.
unit="$(systemctl show -P FragmentPath docker.service 2>/dev/null || true)"
dropin=/etc/systemd/system/docker.service.d/10-deathstar.conf
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
changed=0
if [ -z "$unit" ] || [ ! -f "$unit" ]; then
    [ "$DRY_RUN" = 1 ] || die "docker.service not found: run 30-docker.sh first"
    log "[dry-run] would write $dropin (docker.service not installed yet)"
else
    base="$(sed -n 's/^ExecStart=//p' "$unit" | head -1)"
    case "$base" in
        *"-H fd://"*) ;;
        *) die "unexpected ExecStart in $unit: '$base' (update this script)" ;;
    esac
    exec_line="$(sed "s|-H fd://|-H fd:// -H tcp://$HOST_IP:$DOCKER_API_PORT|" <<<"$base")"
    cat >"$tmp/dropin.conf" <<EOF
# Managed by hosts/deathstar/scripts/70-docker-daemon.sh
# TLS API listener (TLS settings: /etc/docker/daemon.json). Requires= keeps
# dockerd down if the firewall unit that filters this port is not running.
[Unit]
Requires=docker-api-firewall.service
After=docker-api-firewall.service

[Service]
ExecStart=
ExecStart=$exec_line
EOF
    if install_file "$tmp/dropin.conf" "$dropin" 0644; then
        changed=1
        run systemctl daemon-reload
    fi
fi

install_file "$json" /etc/docker/daemon.json 0644 && changed=1

if [ "$changed" = 1 ]; then
    run systemctl restart docker
    log "restarted docker with the new configuration"
else
    log "docker configuration unchanged"
fi
