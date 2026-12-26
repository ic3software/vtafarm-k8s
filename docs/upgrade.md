# Upgrade Runbook

Schedule K3s, Rancher and Ubuntu maintenance separately. Check compatibility before
choosing the order. Upgrade Rancher first if the installed version excludes the target
K3s minor and the new Rancher version supports the current cluster.

Before each management upgrade, take a fresh etcd snapshot with `make snapshot` and
verify its S3 copy with `make snapshots`.

---

## 0. Version compatibility — check this every single time

From the repository root, select the management cluster. Confirm the context matches
stack 01's `cluster_name` before running the remaining commands. Check the **installed**
Rancher chart's `kubeVersion` range. Use the configured chart repository if it differs.

```bash
export KUBECONFIG="$PWD/stacks/01-infra/kubeconfig.yaml"
kubectl config current-context
```

```bash
kubectl get nodes -o wide
CHART=$(helm list -n cattle-system --filter '^rancher$' -o json | jq -er '.[0].chart') || exit 1
helm show chart rancher --repo https://releases.rancher.com/server-charts/stable \
  --version "${CHART#rancher-}" | grep -E '^(version|kubeVersion):'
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

Prefer a patch on the running minor. Check the [release notes](https://github.com/k3s-io/k3s/releases)
and the support matrix for the exact Rancher release. Pin a full version. The `stable`
channel can move beyond the supported range. Never skip a Kubernetes minor.

---

## 1. Upgrading k3s

### How it works

`system-upgrade-controller` — the
[approach documented by k3s](https://docs.k3s.io/upgrades/automated) — is installed in the
`system-upgrade` namespace with a `server-plan`:

- `concurrency: 1` — **one node at a time**. Start with all etcd servers healthy.
- `cordon: true` — the node is marked unschedulable before the swap
- the version is **pinned**, so nothing happens until you change it

### Procedure

Use the management kubeconfig from section 0. Confirm all servers are Ready and
schedulable, the API reports `[+]etcd ok` and Rancher is available. Stop if the running
versions differ, another Plan targets these servers or a rollout is in progress.

```bash
make status
kubectl get --raw='/readyz?verbose'
kubectl get plans.upgrade.cattle.io -A
kubectl -n system-upgrade get jobs
kubectl -n cattle-system rollout status deploy/rancher --timeout=5m
```

Set both local pins to the same verified release. Copy the full tag including its
build suffix (for example, `vX.Y.Z+k3s1`).

| File | Variable | Purpose |
| --- | --- | --- |
| `stacks/01-infra/terraform.tfvars` | `k3s_version` | Bootstrap future servers. Existing servers ignore cloud-init changes. |
| `stacks/02-rancher/terraform.tfvars` | `k3s_target_version` | Roll out the new binary on existing servers through `server-plan`. |

```bash
make plan-rancher
make snapshot
make snapshots
```

Expect replacement of `null_resource.k3s_upgrade_plan` and the target version output
change. Stop on unrelated changes, including Helm upgrades. Keep the exact snapshot
filename, verify its S3 copy and confirm access to the matching
[server token](https://docs.k3s.io/datastore/backup-restore) without displaying it.

Run only the stack 02 apply and review its plan again before confirming. No stack 01
`make apply` is needed. The apply submits the Plan. The controller runs asynchronously.

```bash
make apply-rancher
```

### Watch it

```bash
# Watch in separate terminals with the same management kubeconfig.
kubectl -n system-upgrade get jobs -w

# nodes go SchedulingDisabled → Ready, in sequence
kubectl get nodes -w

# logs when something looks wrong
kubectl -n system-upgrade logs -l upgrade.cattle.io/plan=server-plan --tail=100
```

Budget 2–4 minutes per node, roughly 10 minutes for three.

### Verify

```bash
kubectl get nodes -o wide
kubectl get --raw='/readyz?verbose'
kubectl -n cattle-system rollout status deploy/rancher --timeout=10m
make status
```

Require the target VERSION on every server, all Ready and schedulable, `[+]etcd ok`
and a healthy Rancher UI before starting any host maintenance.

### When it gets stuck

```bash
kubectl -n system-upgrade describe plan.upgrade.cattle.io server-plan
kubectl -n system-upgrade get jobs,pods -o wide
```

Inspect the failed job before intervening. Do not start a
[manual upgrade](https://docs.k3s.io/upgrades/manual) alongside the controller or
uncordon an unhealthy server. Lowering the pin cannot roll back K3s.
For a minor rollback, follow the [K3s rollback procedure](https://docs.k3s.io/upgrades/roll-back)
with the previous binary and [pre-upgrade snapshot](backup-restore.md#back-up).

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

For Ubuntu security fixes, routine upgrades and kernel maintenance, follow the
[package and kernel runbook](kernel-update.md). Choose `rancher` for the K3s management
hosts or one downstream environment. It asks before each required reboot and verifies
`All packages are up to date.` on every node.

Two different jobs: patching the Ubuntu you are on, and moving to the next Ubuntu.

### Routine package updates

`make upgrade-packages` runs an unattended rolling maintenance window. It installs all
eligible packages and can reboot without prompting. For agent-assisted updates, individual
approvals, exclusions or single-node dev, follow [kernel-update.md](kernel-update.md).
The separate [storage policy rollout](rke2-node-pools.md#roll-out-the-policies-to-existing-nodes)
does not install packages.

The K3s management cluster drains only for a reboot. Downstream RKE2 clusters with Longhorn
drain **before every installation**, including ordinary library updates that can restart
services. The RKE2 path requires verified SSH host keys, at least two nodes and healthy
replicas on distinct nodes. Confirm backups, available capacity and disruption budgets first.
Have a Vault operator available to unseal restarted Transit peers. Run one rollout at a time.

1. Refresh APT and preview changes. Skip a node with no changes or reboot pending.
2. Check node, etcd, Vault (when stack 04 exists), Longhorn and device health. Drain one node
   without forcing eviction or discarding `emptyDir`. Confirm CSI detach, idle storage
   processes on that node and surviving replicas elsewhere.
3. Repeat the simulation without refreshing indexes. Stop on changes or remaining iSCSI
   sessions. Install packages, then reboot only when Ubuntu requests it.
4. Verify etcd, `iscsid` and the multipath masks. Uncordon even if no reboot was required.
   Wait for the original volumes and replica counts, verify direct reads on the current
   attachment nodes and check Vault before moving on.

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

The first failure stops the rollout. Check whether the node is still cordoned. Failures
between drain and uncordon leave it cordoned. Failures during final recovery leave it
schedulable. Resolve the cause and verify storage and Vault before resuming. Follow the
[drain troubleshooting steps](kernel-update.md#if-the-drain-stalls) for blocked evictions.
Only uncordon a healthy node that was drained for this operation.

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
[ ] Ubuntu package maintenance and recovery checks pass on each selected cluster
[ ] make upgrade-os completes successfully
[ ] all nodes Ready and schedulable, running kernels verified
[ ] make maintenance-check passes on each affected farm after temporary overrides are removed
```
