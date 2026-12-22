# Upgrade Runbook

Three independent components. Recommended order: **k3s → Rancher → operating system**.

**Always snapshot first:**

```bash
make snapshot
```

---

## 0. Version compatibility — check this every single time

The Rancher chart declares a `kubeVersion` range and **helm refuses to install outside it** —
this fails hard, it does not degrade. Verify before every k3s bump:

```bash
curl -s https://releases.rancher.com/server-charts/stable/index.yaml \
  | yq '.entries.rancher[0] | {"version": .version, "kubeVersion": .kubeVersion}'
```

| Rancher chart | Enforced `kubeVersion` | Usable k3s minors |
| --- | --- | --- |
| 2.14.x | `< 1.36.0-0` | v1.33 / v1.34 / v1.35 |
| 2.15.x | `< 1.37.0-0` | v1.34 / v1.35 / v1.36 |

Current support matrix: <https://www.suse.com/suse-rancher/support-matrix/all-supported-versions/>

Current k3s channel heads:

```bash
curl -s https://update.k3s.io/v1-release/channels \
  | jq -r '.data[] | "\(.id)\t\(.latest)"'
```

> ⚠️ **Do not follow the k3s `stable` channel.** At the time of writing it points at v1.36,
> which Rancher 2.14.x rejects. This is exactly why the repo pins an explicit version instead of
> a channel — a channel would upgrade you out of the supported range unattended.

---

## 1. Upgrading k3s

### How it works

`system-upgrade-controller` — the
[approach documented by k3s](https://docs.k3s.io/upgrades/automated) — is installed in the
`system-upgrade` namespace with a `server-plan`:

- `concurrency: 1` — **one node at a time**, so etcd never loses quorum
- `cordon: true` — the node is marked unschedulable before the swap
- the version is **pinned**, so nothing happens until you change it

### Procedure

```hcl
# stacks/02-rancher/terraform.tfvars
k3s_target_version = "v1.35.8+k3s1"
```

```bash
make snapshot
make apply-rancher
```

### Watch it

```bash
# one job per node
kubectl -n system-upgrade get jobs -w

# nodes go SchedulingDisabled → Ready, in sequence
kubectl get nodes -w

# logs when something looks wrong
kubectl -n system-upgrade logs -l upgrade.cattle.io/plan=server-plan --tail=100
```

Budget 2–4 minutes per node, roughly 10 minutes for three.

### Verify

```bash
kubectl get nodes -o wide         # VERSION shows the new release on all three
make status
```

### When it gets stuck

```bash
# inspect the plan
kubectl -n system-upgrade get plan server-plan -o yaml

# a node left cordoned
kubectl uncordon <node-name>

# abandon the upgrade and handle it manually
kubectl -n system-upgrade delete plan server-plan
```

### Upgrading one node by hand

```bash
ssh root@<node-ip>
curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION="v1.35.8+k3s1" sh -s -
systemctl restart k3s
```

Configuration lives in `/etc/rancher/k3s/config.yaml` and is not touched by a reinstall.

---

## 2. Upgrading Rancher

### Rules

- **No skipping minors.** 2.12 → 2.14 is not supported; go 2.12 → 2.13 → 2.14.
- Take an etcd snapshot first — that snapshot *is* the rollback path.
- Confirm the target Rancher version accepts your current Kubernetes version, and bump
  `rancher_backup_chart_version` with it — that chart is pinned to a Rancher minor via
  `catalog.cattle.io/rancher-version`.

### Procedure

```hcl
# stacks/02-rancher/terraform.tfvars
rancher_chart_version = "2.14.4"
```

```bash
make snapshot
make apply-rancher
```

### Watch it

```bash
kubectl -n cattle-system rollout status deploy/rancher
kubectl -n cattle-system get pods -w
```

All three replicas roll; brief 502s from the UI during the rollout are normal.

### Verify

```bash
kubectl -n cattle-system get deploy rancher \
  -o jsonpath='{.spec.template.spec.containers[0].image}'
```

Then log into the UI and confirm every downstream cluster is still Active.

### Rollback

Rancher has no supported downgrade path. The only reliable rollback is restoring the etcd
snapshot taken before the upgrade — see
[backup-restore.md, Scenario C](backup-restore.md#7-scenario-c--full-restore-from-a-snapshot).

---

## 3. Upgrading cert-manager

```hcl
# stacks/02-rancher/terraform.tfvars
cert_manager_version = "v1.22.0"
```

```bash
make apply-rancher
```

CRDs are managed by the chart (`crds.enabled=true`) and upgrade with it. Afterwards:

```bash
kubectl get certificate -A
kubectl -n cattle-system describe certificate tls-rancher-ingress | tail -20
```

---

## 4. Operating system

For Ubuntu security fixes and kernel maintenance on a downstream cluster, follow the
[RKE2 security and kernel runbook](kernel-update.md). It checks whether each node needs
a reboot and covers single-node dev without a drain.

Two different jobs: patching the Ubuntu you are on, and moving to the next Ubuntu.

### Routine package updates

`make upgrade-packages` is `apt update && apt upgrade`, sequenced across the cluster so a kernel
update never reboots two etcd members at once. Per node:

1. report what is pending, and skip the node entirely when nothing is
2. install the packages **without draining** — apt cannot disturb the running kernel, and
   neither k3s nor RKE2 takes its container runtime from apt
3. only if `/var/run/reboot-required` now exists: drain, reboot, wait for `Ready`, re-check
   etcd health, uncordon

This target includes routine upgrades. Packages can restart services even if the host
stays online. Use the manual runbook above for security fixes or single-node dev.

#### Procedure

```bash
make upgrade-packages-check                             # refresh APT indexes and preview updates
make snapshot
make upgrade-packages                                   # stack 01, the k3s control plane
make upgrade-packages CLUSTER=rke2-vtafarm-production   # one downstream RKE2 cluster
make status
```

A downstream cluster needs its kubeconfig on disk first:

```bash
make kubeconfig-rke2 CLUSTER=rke2-vtafarm-production
```

#### What it deliberately does not do

- **It cannot move Kubernetes.** k3s, RKE2 and their bundled containerd are installed outside
  apt. Kubernetes versions move through §1 and through Rancher, never through here.
- **It never removes packages.** The upgrade is `apt-get --with-new-pkgs upgrade`, not
  `dist-upgrade`. `--with-new-pkgs` is required rather than cosmetic: a kernel security update
  arrives as a *new* `linux-image-*` package, and a plain `apt-get upgrade` holds it back
  silently.
- **It does not clear old kernels.** If `/boot` fills up, run `apt-get autoremove` on that node
  yourself.

#### When it gets stuck

A node that fails mid-run stays cordoned on purpose — the run aborts there instead of moving on
to the next etcd member.

```bash
kubectl get nodes            # look for SchedulingDisabled
kubectl uncordon <node-name>
```

Ubuntu rolls some updates out in phases, so `upgrade-packages-check` can still report pending
packages right after a clean run. Those land on a later pass.

Knobs, when a node is slow to return or the cluster needs longer to settle between nodes:

```bash
UPGRADE_PACKAGES_WAIT_TIMEOUT_SECONDS=1800 make upgrade-packages
UPGRADE_PACKAGES_BETWEEN_NODES_SECONDS=300 make upgrade-packages
SSH_KEY=~/.ssh/other_key make upgrade-packages CLUSTER=rke2-vtafarm-production
```

### Moving to the next Ubuntu LTS

```bash
make upgrade-os TARGET_IMAGE=ubuntu-26.04
```

It snapshots etcd, rejects bound `local-path` volumes, then replaces and verifies one node at a
time from the highest-numbered server to server-1. Any failed check stops the upgrade.

---

## 5. Upgrading a vtafarm release

Bump one number and apply. Each chart's `appVersion` is its image tag, so the chart version
pins the image too:

```hcl
# stacks/05-vtafarm-app/clusters/<name>/terraform.tfvars
vtafarm_version     = "0.2.0"
vtafarm_api_version = "0.2.0"
```

```bash
make apply-vtafarm-app CLUSTER=rke2-vtafarm-production
```

> Migrations run when the API starts, and rolling the image back does not roll the schema back
> with it. Take a database backup before a release that migrates.

Vault and its transit peer upgrade through their own runbook:
[vault-upgrade.md](vault-upgrade.md).

---

## 6. Upgrading OpenTofu providers

```bash
tofu -chdir=stacks/01-infra init -upgrade
tofu -chdir=stacks/02-rancher init -upgrade
```

`.terraform.lock.hcl` changes — **commit it**.

Always plan before applying, and look specifically for replacements:

```bash
make plan | grep -E "must be replaced|forces replacement"
```

If a provider release turns some attribute into a force-replacement, it will rebuild your
control plane. Stop and read the provider CHANGELOG before continuing.

---

## Post-maintenance checks

After Rancher upgrades or manual drains, run the read-only checks from the repository root.

```bash
make maintenance-check CLUSTER=rke2-vtafarm-production   # nodes and Vault
make node-check CLUSTER=rke2-vtafarm-production    # readiness, cordons and kernel versions
make vault-check CLUSTER=rke2-vtafarm-production   # farm and transit only
```

Use `VAULT_NS` and `TRANSIT_NS` for custom namespaces. A failed check exits nonzero.
Check the running kernel against the installed kernels and `/var/run/reboot-required`
on any outlier. Confirm the intended node image before scheduling a reboot. An intentional
difference between node pools also triggers the check. For stale Vault revisions see
[reconcile farm pods](vault-upgrade.md#reconcile-farm-pods-after-maintenance).

`make upgrade-packages` runs the node checks at the end and includes Vault for downstream
clusters with a local stack 04 root. `make upgrade-os` checks the management nodes only.
If a check fails, investigate and rerun the check separately. The checks never restart pods
or reboot nodes.

## Checklist

```text
[ ] target version is inside Rancher's support matrix
[ ] make snapshot, and make snapshots shows it in S3
[ ] make plan / make plan-rancher show no unexpected replacements
[ ] upgrade k3s; all three nodes report the new version
[ ] upgrade Rancher; rollout completes
[ ] make status is clean
[ ] Rancher UI reachable, downstream clusters Active
[ ] make upgrade-packages completes on every cluster
[ ] make upgrade-os completes successfully
[ ] all nodes Ready and schedulable, running kernels verified
[ ] make maintenance-check passes on each affected farm after temporary overrides are removed
```
