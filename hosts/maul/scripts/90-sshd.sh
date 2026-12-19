#!/usr/bin/env bash
# Install the hardened sshd config (YubiKey + Secure Enclave keys only).
# Checks the *effective* config with `sshd -T` (other sshd_config.d drop-ins,
# e.g. Ubuntu's 50-cloud-init.conf, are read first and win) and rolls back on
# any failure, so a bad file never reaches a reload. Keep an SSH session open.
set -euo pipefail
# Standalone runs (debugging) load host.env themselves; install.sh exports HOST_DIR.
if [ -z "${HOST_DIR:-}" ]; then
    HOST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    set -a; . "$HOST_DIR/host.env"; set +a
fi
. "$HOST_DIR/../lib/common.sh"

need_root

files="sshd_config sshd_config.d/ssh-audit_hardening.conf"
# Effective values that must hold after install (sshd -T, compared case-insensitively).
expected=(
    "passwordauthentication no"
    "kbdinteractiveauthentication no"
    "permitrootlogin no"
    "pubkeyauthoptions touch-required"
    "pubkeyacceptedalgorithms sk-ssh-ed25519@openssh.com,sk-ecdsa-sha2-nistp256@openssh.com,ecdsa-sha2-nistp256"
)

[ "$DRY_RUN" = 1 ] && {
    for f in $files; do
        install_file "$HOST_DIR/files/etc/ssh/$f" "/etc/ssh/$f" 0644 || true
    done
    exit 0
}

bak="$(mktemp -d)"
backed_up=0 ok=0
# On any failure after the backups exist (install error, sshd -T error, wrong
# effective value), put the previous files back and do not reload.
cleanup() {
    if [ "$backed_up" = 1 ] && [ "$ok" = 0 ]; then
        for f in $files; do
            if [ -f "$bak/$f" ]; then cp -p "$bak/$f" "/etc/ssh/$f"; else rm -f "/etc/ssh/$f"; fi
        done
        log "restored previous sshd config; sshd not reloaded"
    fi
    rm -rf "$bak"
}
trap cleanup EXIT

for f in $files; do
    if [ -f "/etc/ssh/$f" ]; then mkdir -p "$(dirname "$bak/$f")"; cp -p "/etc/ssh/$f" "$bak/$f"; fi
done
backed_up=1

changed=0
for f in $files; do
    install_file "$HOST_DIR/files/etc/ssh/$f" "/etc/ssh/$f" 0644 && changed=1
    # set -e is off inside install_file here (it is the left side of &&), so
    # a failed copy still logs "installed": check the result instead.
    cmp -s "$HOST_DIR/files/etc/ssh/$f" "/etc/ssh/$f" || die "failed to install /etc/ssh/$f"
done

# Runs on the unchanged path too: a drop-in added later can still override us.
eff="$(sshd -T -f "/etc/ssh/sshd_config" -C user=root,host=localhost,addr=127.0.0.1)" \
    || die "sshd -T failed"
for want in "${expected[@]}"; do
    grep -qix "$want" <<<"$eff" \
        || die "effective sshd config is not '$want' (an /etc/ssh/sshd_config.d/*.conf read before ours probably overrides it)"
done
ok=1

if [ "$changed" = 1 ]; then
    # Existing sessions survive a reload. Socket-activated ssh (Ubuntu 24.04+)
    # that is idle picks the new config up on the next connection.
    run systemctl try-reload-or-restart ssh
    log "sshd config applied"
else
    log "sshd config up to date and effective"
fi
