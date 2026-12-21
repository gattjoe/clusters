#!/usr/bin/env bash
# ARTEX (AI pentest platform) from its published images, under ARTEX_DIR.
# Skipped unless ARTEX_ENABLED=1. What it does:
#
# - fetches the release's docker-compose.ghcr.yml at ARTEX_COMMIT and checks its
#   sha256 (no vendor install.sh: it would curl | sh Docker's installer);
# - installs artex/docker-compose.override.yml beside it (images by digest,
#   runner on runc, panel and Postgres on Kata);
# - writes ARTEX_DIR/.env once with fresh POSTGRES_PASSWORD and ARTEX_RUNNER_TOKEN,
#   and keeps the keys this repo manages in step on every run. LLM keys are yours
#   to add to .env by hand; nothing here reads or prints them;
# - pulls the pinned images (task images too) and runs `docker compose up -d`.
#
# The panel listens on HOST_IP:8787; 55-container-egress-firewall.sh lets only
# ARTEX_PANEL_ALLOWED_SOURCES (the k3s nodes, for Traefik) reach it.
set -euo pipefail
# Standalone runs (debugging) load host.env themselves; install.sh exports HOST_DIR.
if [ -z "${HOST_DIR:-}" ]; then
    HOST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    set -a; . "$HOST_DIR/host.env"; set +a
fi
. "$HOST_DIR/../lib/common.sh"

if [ "${ARTEX_ENABLED:-0}" != 1 ]; then
    log "ARTEX_ENABLED is not 1: skipping"
    exit 0
fi

need_root
require_var HOST_IP ARTEX_DIR ARTEX_COMMIT ARTEX_COMPOSE_SHA256 ARTEX_IMAGE_DIGEST \
    ARTEX_RUNNER_DIGEST ARTEX_WORKER_DIGEST ARTEX_PROXY_DIGEST ARTEX_PANEL_ALLOWED_SOURCES
[[ "$ARTEX_COMMIT" =~ ^[0-9a-f]{40}$ ]] || die "ARTEX_COMMIT must be a full commit sha"
for v in ARTEX_IMAGE_DIGEST ARTEX_RUNNER_DIGEST ARTEX_WORKER_DIGEST ARTEX_PROXY_DIGEST; do
    [[ "${!v}" =~ ^sha256:[0-9a-f]{64}$ ]] || die "$v must be sha256:<64 hex>"
done
case "${ARTEX_PANEL_RUNTIME:-kata}" in kata|runc) ;; *) die "ARTEX_PANEL_RUNTIME must be kata or runc" ;; esac

if [ "$DRY_RUN" != 1 ]; then
    docker compose version >/dev/null 2>&1 || die "docker compose plugin missing: run 30-docker.sh first"
    nft list table inet container_fw >/dev/null 2>&1 || die "container_fw table not loaded: run 55-container-egress-firewall.sh first"
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
run install -d -m 0700 "$ARTEX_DIR"

# Vendor Compose file, pinned by commit and content hash.
url="https://raw.githubusercontent.com/BaaRai/ARTEX/$ARTEX_COMMIT/docker-compose.ghcr.yml"
run curl -fsSL --retry 3 -o "$tmp/docker-compose.ghcr.yml" "$url"
if [ "$DRY_RUN" != 1 ]; then
    got="$(sha256sum "$tmp/docker-compose.ghcr.yml" | cut -d' ' -f1)"
    [ "$got" = "$ARTEX_COMPOSE_SHA256" ] || die "docker-compose.ghcr.yml sha256 mismatch: want $ARTEX_COMPOSE_SHA256 got $got"
    install_file "$tmp/docker-compose.ghcr.yml" "$ARTEX_DIR/docker-compose.ghcr.yml" 0644 || true
fi
install_file "$HOST_DIR/artex/docker-compose.override.yml" "$ARTEX_DIR/docker-compose.override.yml" 0644 || true

# .env: secrets generated once, managed keys rewritten every run.
env_file="$ARTEX_DIR/.env"
rand() { head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 40; }
set_env() { # KEY VALUE: replace or append KEY=VALUE, leave other lines alone
    local k="$1" v="$2" t
    t="$(mktemp "$ARTEX_DIR/.env.XXXXXX")"
    awk -v k="$k" -v v="$v" '$0 ~ "^" k "=" { print k "=" v; f=1; next } { print } END { if (!f) print k "=" v }' "$env_file" >"$t"
    chmod 0600 "$t"
    mv "$t" "$env_file"
}
if [ "$DRY_RUN" = 1 ]; then
    log "[dry-run] would write $env_file (0600) and run docker compose pull/up in $ARTEX_DIR"
    exit 0
fi
if [ ! -f "$env_file" ]; then
    (umask 077; printf 'POSTGRES_PASSWORD=%s\nARTEX_RUNNER_TOKEN=%s\n' "$(rand)" "$(rand)" >"$env_file")
    log "created $env_file with new POSTGRES_PASSWORD and ARTEX_RUNNER_TOKEN"
fi
trusted=""
for s in $ARTEX_PANEL_ALLOWED_SOURCES; do
    case "$s" in */*) ;; *) s="$s/32" ;; esac
    trusted="${trusted:+$trusted,}$s"
done
set_env ARTEX_BIND_ADDR "$HOST_IP"
set_env ARTEX_TRUSTED_PROXIES "$trusted"
set_env ARTEX_SANDBOX required
set_env ARTEX_WORKER_MEMORY_MIB "${ARTEX_WORKER_MEMORY_MIB:-2048}"
set_env ARTEX_PANEL_RUNTIME "${ARTEX_PANEL_RUNTIME:-kata}"
for v in ARTEX_IMAGE_DIGEST ARTEX_RUNNER_DIGEST ARTEX_WORKER_DIGEST ARTEX_PROXY_DIGEST; do
    set_env "$v" "${!v}"
done

cd "$ARTEX_DIR"
compose=(docker compose -f docker-compose.ghcr.yml -f docker-compose.override.yml)
"${compose[@]}" config --quiet || die "compose config does not validate"
# --profile build-only also pulls the worker and egress-proxy images the runner starts per task.
"${compose[@]}" --profile build-only pull --quiet
"${compose[@]}" up -d --remove-orphans
log "ARTEX up: panel on $HOST_IP:8787 (reach it via https://artex.echobase.network)"
if ! grep -qE '^(ANTHROPIC_API_KEY|OPENAI_API_KEY)=.' "$env_file"; then
    log "no LLM key in $env_file yet: add one (see README), then rerun this script"
fi
