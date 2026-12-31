# Kenobi host config

Host setup for Kenobi. Run on the host as root. Kenobi is the third embedded-etcd server of the Maul + Vader + Kenobi cluster (it joined on 2026-12-18, which gave etcd a real quorum); this directory holds its config and the runbook it joined with. Same model as `hosts/vader`.

```bash
git clone <repo-url> pathfinder && cd pathfinder/hosts/kenobi
sudo ./install.sh --dry-run   # show what would change
sudo ./install.sh
```

Re-run after `git pull` to pick up changes (idempotent). `install.sh` runs as root, so keep the checkout root-owned or review it first.

## Scripts (run order)

| Script | Purpose |
|--------|---------|
| `20-disable-ipv6.sh` | Disables IPv6 (`/etc/sysctl.d/60-disable-ipv6.conf`, applied immediately; does nothing if the kernel was booted with `ipv6.disable=1`, as Kenobi's was). The APP VLAN has no working IPv6 route, and AAAA-preferring lookups of dual-stack CDNs stall image pulls. |
| `25-dns-resolver.sh` | Points `/etc/resolv.conf` at the DHCP nameserver (the UDM) if it currently uses a local stub (`127.0.0.53`); otherwise does nothing. Same script on all three cluster hosts; see "Host DNS" in `hosts/README.md`. |
| `30-k3s-config.sh` | Stages the join config: kubelet sysctls (`90-kubelet.conf`, required by `protect-kernel-defaults`), the audit policy and `/var/log/k3s`, and `/etc/rancher/k3s/config.yaml`. Does not install k3s or create the token. |
| `90-sshd.sh` | Installs `/etc/ssh/sshd_config` and `sshd_config.d/ssh-audit_hardening.conf` (same on all four hosts): key-only login, hardware-backed key types only (YubiKey FIDO2 or Secure Enclave). Checks the effective config with `sshd -T` (fails if another `sshd_config.d` drop-in, e.g. Ubuntu's `50-cloud-init.conf`, re-enables passwords or root login) and rolls back on any failure before reloading `ssh`. Keep a session open while running it. |

`config.yaml` differs from Kenobi's old standalone config: the audit log path is the cluster's (`/var/log/k3s/audit.log`, not `.../server/logs/audit.log`), the flannel backend is `wireguard-native`, and k3s is the pinned cluster version (v1.37.4+k3s1; Kenobi ran v1.36.2 standalone). Its cluster-wide flags equal Maul's (`hosts/maul/files/etc/rancher/k3s/config.yaml`) apart from `cluster-init`, `server`, `token-file`, `node-ip` and `tls-san`.`node-taint` is there for rebuilds; on the live node it is applied with `kubectl taint` (see "Taint"), only after every Kenobi-pinned workload tolerates it.

## Before the reset (nothing here changes Kenobi's cluster)

_Historical (done 2026-12-18): the `--context kenobi` commands below ran against Kenobi's old standalone cluster; that context no longer exists._

All of these are done from a machine with admin contexts for both clusters.

1. **Seal what only exists in Kenobi's cluster.** `mitm-ca` and `kids-sso-allowed-emails` are sealed in git (`sealed-secrets/clusters/kenobi/`, #357; the apps PR moves them under `clusters/maul/` once Kenobi has joined, so look in whichever exists). Confirm `kubectl --context kenobi get sealedsecret -A` shows every one `Synced=True` and that each Secret is owned by its SealedSecret. Record the public CA fingerprint to compare after the join (the certificate only, never the key):
   ```bash
   kubectl --context kenobi -n mitm-proxy get secret mitm-ca -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -fingerprint -sha256
   ```
2. **Copy Kenobi's sealed-secrets key to Maul**, so the sealed files that were made for Kenobi decrypt in the merged cluster. Keep the `active` label; never print the key:
   ```bash
   kubectl --context kenobi -n kube-system get secret sealed-secrets-keyhxdjw -o json \
     | jq 'del(.metadata.uid,.metadata.resourceVersion,.metadata.creationTimestamp,.metadata.ownerReferences,.metadata.managedFields)' \
     | kubectl --context maul -n kube-system apply -f -
   kubectl --context maul -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key --no-headers | awk '{print $1}'   # both extra keys listed
   ```
   Maul then seals new secrets with its newest key, so `sealed-secrets/certs/maul.pem` can lag behind `kubeseal --fetch-cert`; both keys decrypt.
3. **Backups.** On Maul `sudo k3s etcd-snapshot save --name pre-kenobi-join`. On Kenobi, as the first step of the join sitting (it stops k3s, so the outage starts here), take a last-resort copy of the standalone state. A copy of the live sqlite datastore can be torn, and secrets encryption is on, so the encryption key under `server/cred` is needed too: `sudo systemctl stop k3s && sudo install -d -m 0700 /root/kenobi-k3s-backup && sudo cp -a /var/lib/rancher/k3s/server /root/kenobi-k3s-backup/`. That copy contains the old cluster's secrets and keys: keep it root-only and delete it once the join is verified. Check free space first: `df -h /root /mnt /var`.
4. **Host state that must survive** (the uninstaller leaves `/mnt` alone): `/mnt/blocky`, `/mnt/proxylogs` (an NFS mount, confirm `findmnt /mnt/proxylogs` and its fstab line), `/mnt/prom` (old Prometheus data, optional).
5. **Argo, like Vader's step 2:** remove the finalizers from the generated Kenobi Applications (`blocky-kenobi`, `cert-manager-kenobi`, `coredns-custom-kenobi`, `sandbox-readonly-kenobi`, `sealed-secrets-kenobi`, `sealed-secrets-store-kenobi`) and delete the `kenobi` cluster Secret in `argocd` (`kubectl --context maul -n argocd get secrets -l argocd.argoproj.io/secret-type=cluster`), so nothing can prune resources on the rebuilt node. The ApplicationSet controller re-adds finalizers; deleting the cluster Secret is what removes those apps cleanly.
6. **Node-to-node ports.** The three hosts share the APP VLAN, and Vader's join already worked, so these should be open; if a host firewall was added to Kenobi, allow `6443`, `2379-2380`, `10250` (TCP) and `51820` (UDP, WireGuard) to and from Maul and Vader.
7. **Outage window.** Kenobi serves DNS (192.168.3.2 blocky), the mitm proxy (NodePort 30808), UDM syslog (otel NodePort 30514, lost while down), Loki/Tempo and kids SSO. Confirm devices have Maul's blocky (192.168.3.8/.9) as a working second resolver first. `20-disable-ipv6.sh` also turns IPv6 off on Kenobi: if any client reaches Kenobi's blocky over IPv6, it stops answering there (check `ss -ltn 'sport = :53'` and your DHCP/RA DNS settings first, or skip that script). The UDM egress allow-list must already cover every registry domain Kenobi re-pulls (its image cache is cleared by the reset): Docker Hub including `production.cloudfront.docker.com`, `quay.io`/`cdn01.quay.io`, `ghcr.io`, `registry.k8s.io`.
8. **Do not merge the apps-in-cluster PR yet.** It must be merged only after Kenobi has joined.

## Join (Kenobi becomes the third embedded-etcd server)

Prerequisites: Maul and Vader are Ready on etcd (v1.37.4+k3s1), and everything above is done.

```bash
# on maul: read the join token
sudo cat /var/lib/rancher/k3s/server/token

# on kenobi: uninstall FIRST. It deletes /etc/rancher/k3s and /var/lib/rancher/k3s, so anything
# staged earlier is lost, and k3s would then start as its own single-node cluster instead of joining.
sudo /usr/local/bin/k3s-uninstall.sh           # drops the old standalone state; /mnt data is untouched
sudo ./install.sh                              # stages config, sysctls, audit policy (fails loudly if a file did not land)
sudo install -m 0600 /dev/stdin /etc/rancher/k3s/join-token   # paste the token, Ctrl-D
sudo test -s /etc/rancher/k3s/config.yaml && sudo test -s /var/lib/rancher/k3s/server/audit.yaml && echo staged
curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION='v1.37.4+k3s1' INSTALL_K3S_EXEC=server sh -
```

The version must equal Maul's. `config.yaml` carries every flag; nothing extra goes on the command line. Kenobi is down between the uninstall and the join completing, so do it in one sitting. The standalone cluster state is discarded and every Kenobi workload is recreated from git by ArgoCD after the apps PR merges.

## After the join

1. `kubectl --context maul get nodes`: maul, vader and kenobi Ready, roles `control-plane,etcd` (kenobi has no `master` label), node name exactly `kenobi`, flannel `wireguard`. `kubectl --context maul get --raw '/livez?verbose'` reports `etcd ok`; three etcd voters.
2. Merge the apps-in-cluster PR (sync the AppProject by hand if the apps report "do not match any of the allowed destinations", as for Vader). Verify: all Applications Synced/Healthy, Kenobi's pods Running, the four sealed secrets Synced, `mitm-ca` fingerprint unchanged, certificates reissued by the shared cert-manager, blocky answering on 192.168.3.2 and DNS-log rows still growing, UDM syslog arriving in Loki, `proxy.echobase.network` inspecting again.
3. Your local `kenobi` kubectl context still carries the old standalone cluster's credentials and will stop working: remove it and use `maul` (any member serves the whole cluster). Delete `/root/kenobi-k3s-backup` once everything is verified.
4. Take a fresh snapshot (`sudo k3s etcd-snapshot save --name post-kenobi-join`). With three members a single node can now be restarted (one at a time).

## Taint

`config.yaml` carries `node-taint` for rebuilds. Every Kenobi-pinned workload (blocky, kids-sso, mitmproxy, loki, tempo, otel-collector, the log archiver) carries the matching toleration; apply the taint to the live node only after that change is merged and synced (as for vader, #355):

```bash
kubectl --context maul taint node kenobi node-role.kubernetes.io/control-plane:NoSchedule
```

Existing pods keep running (`NoSchedule` does not evict); unpinned workloads that later reschedule avoid Kenobi, as intended.

## If the join stalls

Kenobi appears as an etcd **learner** and never gets promoted, while Kenobi's journal shows `failed to find remote peer in cluster` and Maul's shows `tls: "192.168.3.9" does not match any of DNSNames`: Maul connected to Kenobi from its secondary address `192.168.3.9`, which is not in its etcd peer certificate. `hosts/maul/scripts/30-etcd-peer-routes.sh` pins the source address; apply it before joining. To retry after a failed attempt: stop k3s on Kenobi, remove the stale learner on Maul (`etcdctl member remove <id>`, a static `etcdctl` binary is enough), then redo the uninstall and join so Kenobi starts from empty etcd state.

## Rollback

```bash
sudo rm /etc/sysctl.d/60-disable-ipv6.conf
sudo sysctl -w net.ipv6.conf.all.disable_ipv6=0 net.ipv6.conf.default.disable_ipv6=0
```

The cluster join itself cannot be rolled back; the recovery path is the etcd snapshot on Maul plus the standalone-state copy from step 3.
