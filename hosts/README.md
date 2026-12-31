# hosts/

Host-level configuration for the machines that run the K3s clusters, and for
Deathstar, the Docker host for PentAGI's worker containers. This is
**not** GitOps-managed: ArgoCD never touches it, and nothing here is picked up
by `argocd-apps/` in the **pathfinder** repo (the GitOps repo; "pathfinder" below means that repo, not this one). Scripts are run by hand, as root, on the host itself.

## Layout

```
hosts/
  lib/common.sh     shared helpers (log, need_root, require_var, install_file)
  <host>/
    README.md       what each script does, run order, verify/rollback
    host.env        non-secret per-host variables
    install.sh      runs scripts/NN-*.sh in order (supports --dry-run)
    scripts/        numbered, one concern per script
    files/          static files installed verbatim, mirroring the target path
```

## Host DNS

Host DNS is set by the **UDM's APP network DHCP setting** (gateway `192.168.1.1`), not by anything here. It must stay on the gateway, not blocky, or the UDM's domain-based egress rules stop matching (apt and image pulls hang). See "DNS on the APP VLAN" in pathfinder's root `CLAUDE.md`.

The DHCP setting alone is not enough on the cluster hosts. k3s runs blocky's `svclb` pod with hostPort 53 on every node, and it can capture lookups sent to the systemd-resolved stub (`127.0.0.53`), so they reach blocky instead of the UDM. `25-dns-resolver.sh` (same on maul, vader and kenobi) points `/etc/resolv.conf` at `/run/systemd/resolve/resolv.conf` to avoid the stub.

- Verify: `grep ^nameserver /etc/resolv.conf` shows the gateway (`192.168.3.1`), not `127.0.0.53`.
- Undo: `sudo ln -sfn /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf`.

## Rules

- Every script is idempotent and safe to re-run.
- One concern per script; the `NN-` prefix is the run order.
- Scripts source `lib/common.sh` and respect `DRY_RUN=1` (use `run` / `install_file`).
- Per-host values live in `host.env`, never hardcoded in scripts.
- No secrets. If one is ever needed, use a gitignored `host.secrets.env`.
- Files under `files/` mirror their destination (`files/etc/foo` -> `/etc/foo`)
  and are copied with `install_file`.

## Adding a script

1. Drop it in `<host>/scripts/` with the next free number.
2. Start with the standard header (see `maul/scripts/10-egress-ip.sh`).
3. Move any hardcoded values into `host.env`.
4. Document it in `<host>/README.md`.
