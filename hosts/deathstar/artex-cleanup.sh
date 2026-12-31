#!/usr/bin/env bash
# One-off: remove a deployed ARTEX from deathstar (the deployment was removed
# from pathfinder in its #395). Run as root right after pulling, and BEFORE re-running
# install.sh: it stops the panel first, then regenerates the firewall without the
# panel's :8787 source filter. Not numbered, so install.sh never runs it.
#   sudo bash hosts/deathstar/artex-cleanup.sh
# Delete this file once deathstar is clean.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "run as root (sudo)"; exit 1; }

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fw="$repo/hosts/deathstar/scripts/55-container-egress-firewall.sh"
dir=/opt/artex

# Containers, volumes (Postgres data), networks and images of the Compose project.
if [ -f "$dir/docker-compose.ghcr.yml" ]; then
    (cd "$dir" && docker compose -f docker-compose.ghcr.yml -f docker-compose.override.yml \
        --profile build-only down -v --rmi all --remove-orphans) || echo "compose down failed; sweeping below"
fi

# Anything left: per-task containers the runner started, stray networks, images.
ids="$(docker ps -aq --filter label=com.docker.compose.project=artex)"
ids="$ids $(docker ps -a --format '{{.ID}} {{.Image}}' | awk '/baarai\/artex/ {print $1}')"
if [ -n "${ids// /}" ]; then docker rm -f $ids || echo "container rm failed; continuing"; fi
for n in egress-net capture-net artex_default artex_runner-net; do
    docker network rm "$n" >/dev/null 2>&1 && echo "removed network $n" || true
done
docker volume ls -q --filter label=com.docker.compose.project=artex | xargs -r docker volume rm || echo "volume rm failed; continuing"
docker images --format '{{.Repository}} {{.ID}}' | awk '$1 ~ /baarai\/artex/ {print $2}' | sort -u | xargs -r docker rmi -f || echo "image rm failed; continuing"

rm -rf "$dir"
echo "removed $dir"

# Firewall: regenerate from the pulled host.env (no ARTEX panel chain any more).
if [ -x "$fw" ] && ! grep -q '^ARTEX_' "$repo/hosts/deathstar/host.env"; then
    HOST_DIR="$repo/hosts/deathstar" bash -c 'set -a; . "$HOST_DIR/host.env"; set +a; exec "$0"' "$fw"
else
    echo "NOT reloading the firewall: pull the repo first (host.env still has ARTEX_ settings or $fw missing)"
fi

echo "== check (expect nothing):"
docker ps -a --format '{{.Names}} {{.Image}}' | grep -i artex || true
nft list table inet container_fw | grep -n 8787 || true
