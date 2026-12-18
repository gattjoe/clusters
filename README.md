# clusters

Public, secret-free repo for the control-plane scripts that set up my hosts. Clusters `git clone` it over HTTPS, so no deploy keys or tokens are needed.

**Never commit key material, tokens or real credentials here**; the repo is public. Secrets live in pathfinder (the private GitOps repo) as SealedSecrets.

## Layout

```
hosts/              host-level setup, run by hand as root on each machine
  lib/common.sh     shared helpers
  maul/ vader/ kenobi/   K3s cluster nodes
  deathstar/        PentAGI's worker Docker host (Kata + mTLS Docker API)
```

Each host has a `README.md` (run order, verify, rollback), `host.env` and an idempotent, numbered `install.sh`. See [hosts/README.md](hosts/README.md).

## Use

```bash
git clone https://github.com/gattjoe/clusters.git
cd clusters/hosts/<host>
sudo ./install.sh --dry-run   # preview
sudo ./install.sh
```

## Note

This repo uses the SHA-256 object format, so cloning needs git 2.29 or later.
