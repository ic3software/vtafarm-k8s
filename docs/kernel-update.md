# Ubuntu package and kernel updates on RKE2 and Rancher hosts

Choose one downstream RKE2 cluster or the K3s servers hosting Rancher. This procedure
only updates Ubuntu packages. Schedule [K3s and Rancher upgrades](upgrade.md) separately.

Plan security fixes, routine package upgrades and kernel changes together. The update
is complete only when **every node** passes the [final APT check](#verify-all-packages)
with `All packages are up to date.` and the cluster passes its health checks.

Finish the approved updates on each node before deciding whether it needs one reboot.
If the target is running and Ubuntu has no reboot request, leave the node in service.

## Run with an AI assistant

Replace `<environment>` with `dev`, `staging` or `production` for one downstream cluster.

```text
Follow docs/kernel-update.md to update all Ubuntu packages and the kernel in <environment> only.
```

For the Rancher management hosts, send this instead.

```text
Follow docs/kernel-update.md to update all Ubuntu packages and the kernel in rancher only.
```

**You decide when to update, interrupt workloads and reboot.** Approve the package plan
first. On RKE2, [storage updates](#identify-longhorn-dependencies) require separate
approval to take each node out of service **before installation**, even without a reboot.
Ask separately for each required reboot.

For a manual update, [start at step 1](#1-compare-running-kernels-in-one-cluster).

### Agent instructions

- Set `ENVIRONMENT` to the requested target. Ask if missing or ambiguous. For `dev`,
  `staging` or `production`, use only `rke2-vtafarm-$ENVIRONMENT`. For `rancher`, use only
  the stack 01 management cluster and skip all downstream commands, including Vault,
  Longhorn and tenant checks. Never query another target, even for read-only checks. This applies
  to kubeconfigs, state, SSH, backups and linked instructions.
- Never run OpenTofu apply or change version pins during OS maintenance. Avoid
  `make upgrade-packages-check` during preview because it refreshes APT. Do not use
  `make upgrade-packages` here. It can drain and reboot without per-node approval.
- Start read-only. Compare running kernels within the selected cluster. For each node,
  list kernel options, security fixes and routine upgrades separately. Include the current
  reboot flag, expected downtime and restart risks. Propose all eligible upgrades by default,
  listing RKE2 storage changes separately for explicit selection.
- [Stop for update approval](#approve-the-update-plan) before making changes.
  Work one node at a time. Keep `TARGET` fixed in every SSH session.
  Never downgrade. Check security updates even when the kernel is current.
- Never pause traffic, stop jobs, cordon or drain without explicit approval for that node.
  On RKE2, follow [storage maintenance](#prepare-one-rke2-node-for-storage-updates) before
  changing the storage stack. Follow [step 4](#approve-the-outage-for-one-node) before a reboot.
  A maintenance window alone grants no permission.
- Report each node's final APT result, remaining packages, running kernel, reboot decision
  and health checks. Mark the rollout incomplete if any node has pending or unverified updates.
- Stop if the context, hostname or boot image differs from the plan, a check fails or
  a drain stalls. Report the affected node and its cordon status. Never bypass disruption
  budgets. Get explicit approval before deleting `emptyDir` data.
- **RKE2 only** — If transit seals, ask the operator to [unseal it](#unseal-transit) locally.
  Never request keys in chat. Resume only after `make vault-check CLUSTER="$CLUSTER"` passes.

## 1. Compare running kernels in one cluster

**On your laptop**, open Bash in the repository root. Use one cluster per shell.
For an assisted run, set `ENVIRONMENT` from the request and skip the prompt. Run only
the matching subsection.

```bash
read -rp 'Environment (dev, staging, production or rancher): ' ENVIRONMENT
```

### Rancher management hosts

The management context comes from stack 01's `cluster_name`. Verify it and the API
endpoint against stack 01 before contacting Kubernetes. Use the trusted repository
`.env` in a subshell so only OpenTofu receives the state credentials.

```bash
[[ "$ENVIRONMENT" == rancher ]] || exit 1
unset CLUSTER
export KUBECONFIG="$PWD/stacks/01-infra/kubeconfig.yaml"
management_output() (
  set +x
  set -a
  source ./.env || exit 1
  tofu -chdir=stacks/01-infra output "$@"
)
SERVERS=$(management_output -json server_nodes) || exit 1
FIRST=$(jq -er '.[0].name' <<<"$SERVERS") || exit 1
API=$(management_output -raw kube_api_endpoint) || exit 1
CONTEXT=$(kubectl config current-context) || exit 1
[[ -n "$API" && -n "$CONTEXT" && "$CONTEXT-server-1" == "$FIRST" &&
   "$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')" == "$API" ]] || exit 1
bash scripts/maintenance-check.sh nodes || exit 1
```

Run the [Rancher health checks](#rancher-health-checks) before starting. Stop if a K3s
upgrade or Rancher rollout is in progress. Skip the RKE2 setup below.

### Downstream RKE2

```bash
case "$ENVIRONMENT" in dev|staging|production) ;; *) echo 'Invalid environment'; exit 1 ;; esac
export CLUSTER="rke2-vtafarm-$ENVIRONMENT"
export KUBECONFIG="$PWD/stacks/03-rke2-clusters/clusters/$CLUSTER/kubeconfig.yaml"
[[ "$(kubectl config current-context)" == "$CLUSTER" ]] || { echo 'Check the context'; exit 1; }
make node-check CLUSTER="$CLUSTER" || exit 1
```

### Review the result

Report the **KERNEL** column for each node and whether all releases match. A single node
passes the comparison by itself. A `PASS` also requires Ready, schedulable nodes. If the
check fails, report the differences and stop. Matching kernels can still be out of date.
Use only this cluster's APT data in step 2. No other cluster or release report is required.

## 2. Preview changes without installing anything

Inspect every node before making changes. Keep the laptop terminal open for Kubernetes
commands. Use only the node selection below for your target.

### Select a Rancher server

Work from the highest server number down to `server-1`. Use the matching `public_ip`
for SSH. Keep addresses local.

```bash
jq -r 'reverse[] | [.name, .public_ip] | @tsv' <<<"$SERVERS"
read -rp 'Full management server name: ' NODE
jq -e --arg node "$NODE" 'any(.[]; .name == $node)' <<<"$SERVERS" >/dev/null || exit 1
kubectl get node "$NODE"
```

### Select an RKE2 node

Dev has only `control-plane-primary-1`.
For staging and production, use this order.

| First | Second | Third | Last |
| --- | --- | --- | --- |
| `worker-primary-1` | `control-plane-primary-3` | `control-plane-primary-2` | `control-plane-primary-1` |

**On your laptop**, enter the node suffix from above. Find the matching `public_ip`.

```bash
read -rp 'Node suffix: ' SUFFIX
NODE="$CLUSTER-$SUFFIX"
kubectl get node "$NODE"
make outputs-rke2 CLUSTER="$CLUSTER"
```

### Connect to the selected host

**In a second terminal**, replace `<public_ip>` in `ssh root@<public_ip>` with that address.
If the node uses a non-default identity, use `ssh -i "$SSH_KEY" root@<public_ip>` with
the local key configured for this node. Verify the host key on first use. Stop if
`hostname -s` differs from the full node name on your laptop.

```bash
hostname -s
```

### Check kernel versions and upgrade options

After confirming the hostname, run these read-only checks on the node. Confirm the
installed kernel metapackage is `linux-image-virtual`. Stop if the host uses a different
kernel family.

```bash
echo "Running:   $(uname -r)"
echo "Boot image: $(readlink -f /boot/vmlinuz)"
echo "Boot ID:    $(cat /proc/sys/kernel/random/boot_id)"
dpkg-query -W -f='${Status}\n' linux-image-virtual
dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 'linux-image-*' | grep '^ii'
apt-cache policy linux-image-virtual
apt-cache depends linux-image-virtual
apt-cache show linux-image-virtual | awk '
  /^Version: / {version = $2}
  /^Depends: linux-image-[0-9]/ {sub(/^linux-image-/, "", $2); sub(/,$/, "", $2); print version, $2}'
if test -f /run/reboot-required; then
  echo 'Reboot already pending'
  test ! -f /run/reboot-required.pkgs || cat /run/reboot-required.pkgs
else
  echo 'No Ubuntu reboot request'
fi
```

Save the boot ID for step 5. Report the running kernel, installed images (`ii`), boot image
and reboot request. List the available `linux-image-virtual` package versions alongside
their full kernel releases. The APT `Candidate` is a package version. Its `Depends` line
identifies the proposed kernel release after removing the `linux-image-` prefix.

Compare the releases with the running kernel using `dpkg --compare-versions`. List newer
releases in the same kernel family and mark the APT candidate. Older versions in the
cache are recovery options only. If the candidate is newer and missing, simulate its
installation to check availability and dependencies.

```bash
read -rp 'Candidate kernel release (including suffix): ' CANDIDATE
apt-get -s --no-remove install linux-image-virtual "linux-image-${CANDIDATE:?}"
```

Report the result per node. Flag any removal, downgrade, unrelated package or release
mismatch as a blocker. **Do not install anything.**

| Kernel state | Proposed action |
| --- | --- |
| Running the candidate | Skip kernel installation. |
| Newer candidate installed and selected for boot | Skip installation. A reboot is pending. |
| Newer candidate absent and simulation succeeds | List the exact release and packages to install. |
| No usable candidate or inconsistent boot files | Report the blocker and stop before changes. |

### Check security updates separately

Run this check on every node even when no kernel upgrade is available. Both previews use
the [cached APT index](https://manpages.ubuntu.com/manpages/noble/man8/apt-cache.8.html)
and can change after a refresh. A security version may also appear in `-updates`.

```bash
apt-mark showhold
apt-get -s --with-new-pkgs upgrade
/usr/bin/python3 - <<'PY'
import apt
import apt_pkg

def is_security(version):
    return any(o.origin.startswith("Ubuntu") and o.archive.endswith("-security")
               for o in version.origins)

for package in apt.Cache():
    if not package.is_installed:
        continue
    installed = package.installed.version
    for version in package.versions:
        if apt_pkg.version_compare(version.version, installed) <= 0:
            continue
        if is_security(version):
            print("security", package.name, installed, "->", version.version)
            break
    candidate = package.candidate
    if candidate and apt_pkg.version_compare(candidate.version, installed) > 0:
        if not is_security(candidate):
            print("routine", package.name, installed, "->", candidate.version)
PY
```

Compare the security versions with the simulated upgrade. Report package names, installed
and security versions, holds and any fixes APT cannot apply. Count kernel images, modules
and metapackages only in the kernel plan. Report zero pending security fixes only when
the check succeeds and none remain. If `python3-apt` is missing, report the check as
incomplete. Do not install tools during the preview.

### List routine upgrades and assess restart risks

List each routine upgrade by name, installed version and candidate version, even if there
are no security fixes. Count a version from both archives only once. If a newer routine
candidate exists for the same package, show it as an alternative to the security version.
Flag held or kept-back packages and leave them out of the proposed transaction.

For each proposed package or group that must upgrade together, report **host reboot**
as **expected**, **not expected** or **uncertain**. Explain why and list possible **service
restarts** separately. Review the exact versions, release notes and simulated dependencies.
A new kernel needs a reboot to take effect. Treat insufficient evidence as uncertain.
An [APT simulation](https://manpages.ubuntu.com/manpages/noble/man8/apt-get.8.html)
cannot guarantee the outcome because installation scripts can
[request a reboot](https://www.debian.org/doc/debian-policy/ch-opersys.html#signaling-that-a-reboot-is-required)
during configuration. Report any reboot already pending separately.

### Identify Longhorn dependencies

**RKE2 only.** Flag `open-iscsi`, `libopeniscsiusr` and `multipath-tools` in every APT
simulation, including new dependencies and architecture-qualified names such as
`open-iscsi:amd64`. Treat any other change known to restart the iSCSI path the same way.
Check the [node update policies](rke2-node-pools.md#longhorn-storage-requirements) in SSH.

```bash
apt-config dump | awk '/^Unattended-Upgrade::Package-Blacklist/'
if test -f /etc/needrestart/conf.d/longhorn.conf; then
  cat /etc/needrestart/conf.d/longhorn.conf
fi
```

Report missing or different policies. Apply the same precautions on older nodes.
If a library update could restart an unprotected `iscsid`, include it in the storage group.
The blacklist only affects unattended upgrades. Manual APT installs bypass it and the
`open-iscsi` package can restart `iscsid` directly, independently of `needrestart`.

### Approve the update plan

**Stop and wait for explicit approval.** Name the cluster and propose the full plan
with all eligible security fixes, routine upgrades and the common kernel target. Include
dependencies and restart risks. Ask the user to approve the full plan or specify exclusions.
For RKE2, offer to defer the storage group or include it with per-node maintenance.
If unspecified, defer that group and anything that requires it. For a kernel-only request,
propose only the kernel and required dependencies. Never add a storage change implicitly.

Respect a narrower request. If the user wants to avoid a reboot, defer new kernels and
changes with expected or uncertain reboot needs, including dependencies. Keep the existing
boot image as the common `TARGET` when deferring a kernel upgrade. Flag any pre-existing
reboot request. List every deferred package and explain that pending updates leave the
rollout incomplete.

Require a common target across all nodes. End your turn and wait for the user's selection
before refreshing APT or installing anything.

## 3. Apply updates and decide whether to reboot

**After approval**, refresh the index over SSH on each node and rerun the preview commands
from step 2. Finish this comparison across the cluster before installing any packages.

```bash
apt-get -o APT::Update::Error-Mode=any update
```

Stop on a failed refresh, conflicting candidates across nodes, a different kernel family
or a newer running kernel. Include newly available packages in the revised plan and
repeat the RKE2 storage classification.
Get approval again if the target, selected versions, dependencies or restart risks change.

### Once per cluster

**Rancher only** — On your laptop, take a management etcd snapshot before installing
packages or rebooting. It includes Rancher state.

```bash
make snapshot
make snapshots
```

Record the exact filename. Stop unless the new snapshot appears in S3 and the matching
[K3s server token](https://docs.k3s.io/datastore/backup-restore) is recoverable from
secure storage. Never print the token. See [backup and restore](backup-restore.md#back-up).

**RKE2 only** — Back up the selected downstream cluster.

- Confirm recent Longhorn and application backups.
- Take a [Vault snapshot](vault-upgrade.md#before-you-start) of the selected farm. Keep the
  current context and skip the example cluster selection. Have three transit shares ready.
- On a **control-plane server**, run `rke2 etcd-snapshot save`, then `rke2 etcd-snapshot ls`.
  Verify an off-node copy and access to the matching [server token](https://docs.rke2.io/datastore/backup_restore).
  `make snapshot` only backs up the management cluster.

### Update one node

Run the [health checks](#health-checks) on your laptop. In the node's Bash SSH session,
enter the approved release from step 2. Keep this shell open for step 4.

```bash
read -rp 'Approved kernel release: ' TARGET
```

1. [Simulate and install the approved packages](#install-security-fixes-and-routine-upgrades).
   On RKE2, complete the storage checks there before installation.
2. Check `dpkg-query -W -f='${Status}\n' "linux-image-$TARGET"`. If it reports
   `install ok installed`, skip the kernel install. [Install the kernel](#install-a-missing-kernel)
   only if absent. Stop on a partial install or any APT error.
3. Run the following checks **even if nothing was installed**.

```bash
dpkg --audit
needrestart -r l
echo "Running: $(uname -r)"
echo "Boot image: $(readlink -f /boot/vmlinuz)"
if test -f /run/reboot-required; then
  echo 'Ubuntu requests a reboot'
  test ! -f /run/reboot-required.pkgs || cat /run/reboot-required.pkgs
else
  echo 'No Ubuntu reboot request'
fi
```

Compare the reboot request and package list with step 2. Report unexpected requests
and follow the same approval process below. Never reboot between package groups.

Require a clean package audit and `/boot/vmlinuz-$TARGET` as the boot image. Stop on any
mismatch. Review services listed by `needrestart` separately. A service restart alone
does not require rebooting the host.

| Running kernel | `/run/reboot-required` | Action |
| --- | --- | --- |
| Approved target | Absent | **No reboot.** Go to [verify services](#verify-services), including recovery from any storage maintenance. |
| Approved target | Present | Report Ubuntu's reboot request. Stop for approval in step 4. |
| Older than the approved boot target | Either | Report the pending kernel change. Stop for approval in step 4. |

If a reboot falls outside the approved window, report it as pending. If already in storage
maintenance, [restore service](#verify-services) on the running kernel when safe, then stop.
Otherwise stop before draining. Never clear the marker manually.

### Prepare one RKE2 node for storage updates

Enter here from the [exact APT simulation](#install-security-fixes-and-routine-upgrades)
only for an approved storage change. On your laptop, record the affected pods, controllers,
attached volume names and their current nodes for recovery. Check disruption budgets.

```bash
kubectl get pods -A --field-selector "spec.nodeName=$NODE"
kubectl get pdb -A
kubectl -n longhorn-system get volumes.longhorn.io \
  -o custom-columns='VOLUME:.metadata.name,NODE:.status.currentNodeID,STATE:.status.state,HEALTH:.status.robustness'
```

**Stop for explicit approval in chat.** Name the cluster, node, packages, affected workloads,
expected interruption and recovery steps. Ask to take this node out of service for storage
maintenance only. End the turn and wait. If declined, leave workloads running and return to
step 2 with the storage group and its dependents deferred. This approval excludes reboot.

- **Staging or production** — Follow the [drain procedure](#rancher-production-or-staging)
  for this node, then confirm storage is idle. Follow the
  [Longhorn maintenance guide](https://longhorn.io/docs/1.12.2/maintenance/maintenance/).
  Never force a drain or detach. Stopped replicas may remain on disk.
- **Dev** — The single node has nowhere to migrate workloads. Agree on full downtime, the
  [dev tunnel prerequisites](#approve-the-outage-for-one-node) and a reversible shutdown
  and recovery plan for all volume consumers, including Vault and PostgreSQL. Defer the
  storage group if any consumer cannot safely stop or may immediately restart. Confirm
  the tunnels are running, pause traffic and jobs, stop consumers using the approved plan
  and wait for normal CSI detach. Skip drain.

#### Confirm storage is idle

On your laptop, require no Longhorn CSI attachments, no volumes attached or attaching to
this node and no running or starting engines or replicas on it. Stop on any query failure.

```bash
(
  set -eo pipefail
  kubectl get node "${NODE:?}" -o name
  kubectl get volumeattachments.storage.k8s.io -o json |
    jq -e --arg node "$NODE" 'all(.items[];
      .spec.attacher != "driver.longhorn.io" or .spec.nodeName != $node)'
  kubectl -n longhorn-system get volumes.longhorn.io -o json |
    jq -e --arg node "$NODE" 'all(.items[];
      .status.currentNodeID != $node and .spec.nodeID != $node)'
  for resource in engines.longhorn.io replicas.longhorn.io; do
    kubectl -n longhorn-system get "$resource" -o json |
      jq -e --arg node "$NODE" 'all(.items[];
        .spec.nodeID != $node or
        (.status.currentState == "stopped" and .spec.desireState == "stopped"))'
  done
)
```

In SSH, recheck the hostname and require zero iSCSI sessions immediately before installing.
Stop if the check fails or a session remains. Never log out sessions manually.

```bash
hostname -s
sessions=$(ls -A /sys/class/iscsi_session) && test -z "$sessions" && echo 'No iSCSI sessions'
```

Keep the node out of service until the reboot decision. On failure, report the node's
scheduling state, paused workloads and recovery needs. Never move to the next node while
recovery is pending.

## 4. Get approval before any disruption

**Read-only checks first.** On your laptop, identify the workloads on the selected node.
Draining can interrupt service before the host reboots.

```bash
kubectl get pods -A --field-selector "spec.nodeName=$NODE"
kubectl get pdb -A
```

For an RKE2 reboot without prior storage maintenance, record the attached volumes and their
current nodes from `kubectl -n longhorn-system get volumes.longhorn.io` for step 5.

### Approve the outage for one node

**Stop here.** Never combine package installation and drain or reboot in one command or
background job. Report the cluster, full node name, reason for reboot, affected workloads
and expected downtime. Cover Rancher availability and etcd quorum on management hosts,
or Vault and Longhorn impact on RKE2. State what is uncertain.

| Environment | What the user must approve |
| --- | --- |
| Dev | Pause traffic and jobs, then reboot the only node. The whole cluster will be offline. |
| Staging or production | Cordon, drain and reboot this node. Pods may be unavailable while they move. |
| Rancher | Cordon, drain and reboot one K3s server. Rancher UI and API connections may briefly drop. |

**Dev only:** Before the first interruption, ask the user to run `make dev-tunnel` in the
parent workspace (`make -C .. dev-tunnel` from this repository) and keep the existing
`cloudflared` connector online through recovery. Wait for confirmation that both are
running before pausing traffic. Starting the tunnel does not authorize a reboot.

If storage maintenance already paused workloads or drained the node, report its current
state and request only the reboot. Otherwise leave traffic, jobs and scheduling unchanged
until approval. Ask the user to **proceed now** or **defer** for this node.
**End your turn and wait for an explicit reply in chat.**

If the user defers, declines or gives an unclear answer, report the pending
reboot, [restore service](#verify-services) if already interrupted and safe, and stop the
rollout. Never treat silence, the update plan or a shell prompt as approval.

Approval covers one reboot of this node only. Recheck health and the reboot reason before
proceeding. If the impact changes, ask again. If the reboot is no longer needed, skip to
[verify services](#verify-services). If the node is already prepared for storage maintenance,
recheck that [storage is idle](#confirm-storage-is-idle) and go to
[reboot](#reboot-the-selected-node) without repeating the shutdown or drain.

### Dev

Dev has no in-cluster vtafarm API or frontend. Some tenants use a `vta-activate` init
container that waits for the external dev API on every pod start. `make dev` starts
localhost mode. These pods need the API reachable through the dev tunnel.

After approval, pause traffic and background jobs. **Skip the drain** and leave the node
schedulable. Go straight to [reboot the selected node](#reboot-the-selected-node).

### Rancher, production or staging

- **Rancher** — Require all other servers healthy and enough capacity for evicted pods.
  Keep an etcd majority online throughout (at least two of three). Check for node-local
  volumes and stop if a workload cannot move safely. Leave the other servers untouched.
- **Staging or production** — Confirm space for pods and Longhorn replicas. If a farm
  Vault pod will move, its budget must allow an eviction. For `vault-transit-*`, check
  [volume placement](vault.md#check-volume-placement) before draining.
  [Unseal each restarted peer](#unseal-transit) before moving to another node.

Drain only the approved node.

```bash
kubectl drain "$NODE" --ignore-daemonsets --timeout=30m
```

**Wait for the drain to succeed.** It also cordons the node. Single-replica Longhorn
volumes may take time to move. If the drain stalls, [check the cause](#if-the-drain-stalls).
Recheck etcd quorum and the workloads that moved. If draining for a storage update,
return to [the attachment checks](#confirm-storage-is-idle) before installing.
For a reboot, repeat the [health checks](#health-checks) before rebooting.

### Reboot the selected node

**Back in SSH**, confirm the hostname again, especially if you switched servers for the
snapshot. Check that the kernel and its startup files are present.

```bash
hostname -s
: "${TARGET:?Set the approved release in step 3}"
test -s "/boot/vmlinuz-$TARGET" && test -s "/boot/initrd.img-$TARGET" &&
  test -d "/lib/modules/$TARGET" && echo 'Boot files present'
grep -h '^GRUB_DEFAULT=' /etc/default/grub /etc/default/grub.d/*.cfg
grub-editenv list | awk '/^(next_entry|saved_entry)=/'
grep -m1 -E '^[[:space:]]*linux[[:space:]]' /boot/grub/grub.cfg | awk '{print $2}'
```

Expect `Boot files present`, `GRUB_DEFAULT=0` and the path `/boot/vmlinuz-$TARGET`
with the approved release. Stop if anything differs or a saved boot override appears.

Check that the user approved this exact node in step 4. Enter its full name from your
laptop to guard against rebooting the wrong host.

```bash
read -rp 'Full node name to reboot: ' CONFIRM_NODE
RUNNING=$(uname -r)
if [[ -n "$TARGET" && -n "$RUNNING" && -n "$CONFIRM_NODE" &&
      "$CONFIRM_NODE" == "$(hostname -s)" &&
      "$(readlink -f /boot/vmlinuz)" == "/boot/vmlinuz-$TARGET" &&
      ( -f /run/reboot-required || "$RUNNING" != "$TARGET" ) ]] &&
   dpkg --compare-versions "$RUNNING" le "$TARGET"; then
  systemctl reboot
else
  echo 'Stopped. Recheck the host, boot image and reboot requirement.'
fi
```

## 5. Verify before moving on

**If you rebooted**, reconnect to the same node and run these commands. Otherwise
go straight to [verify services](#verify-services).

```bash
uname -r
cat /proc/sys/kernel/random/boot_id
test ! -f /run/reboot-required && echo 'No reboot pending'
```

Expect the approved release, a **different boot ID** and `No reboot pending`.
If the server fails to boot, use the Hetzner console to select the previous kernel in
GRUB's advanced options. Stop the rollout.

### Verify services

**On your laptop**, wait for the node. If a reboot was deferred, verify the previously
running release during recovery and report the approved target as pending.

```bash
kubectl wait --for=condition=Ready "node/$NODE" --timeout=15m
kubectl get node "$NODE" -o jsonpath='{.status.nodeInfo.kernelVersion}{"\n"}'
```

After an RKE2 storage update or reboot, check in SSH that `systemctl is-active iscsid`
returns `active` and both `multipathd.socket` and `multipathd.service` remain masked
and inactive. Check for new iSCSI timeouts or filesystem errors in the kernel journal.
Stop on failure. If dev consumers were stopped, restore them in the agreed order.
After a dev reboot or any transit restart, [check and unseal transit](#unseal-transit)
before waiting for farm Vault to recover.

Confirm the expected kernel and repeat the [health checks](#health-checks).
**Only if you drained this node**, run `kubectl uncordon "$NODE"`.

**Rancher only** — Confirm `systemctl is-active k3s` reports `active` over SSH. After
uncordoning, repeat the [Rancher checks](#rancher-health-checks). Wait for full recovery
before selecting the next server. Skip the tenant checks.

**RKE2 only** — Wait for full replica recovery and repeat the health checks.
Require HTTP 200 from an existing VTA tenant's `/readyz` through
its ingress. The tenant's root path can return an [empty 404](cluster-migration.md#9-common-problems).

- **Dev** uses tenant ingress and PostgreSQL. Skip the API `/health` check and do not ask
  for an API URL. Confirm PostgreSQL accepts connections with
  `kubectl -n default exec deploy/vtafarm-dev-postgres -- pg_isready -U postgres -d vtafarm`.
  Check that all previously Ready tenants recover, including those without ingress.
  If a pod stalls in `vta-activate`, check `make -C .. status` and the dev tunnel connection.
- **Staging and production** also require HTTP 200 from the selected environment's API
  `/health` through its ingress.

After RKE2 storage maintenance or reboot, [verify volume reads](#verify-longhorn-reads).
Resume paused dev traffic and jobs only after all recovery checks pass.
Review services still using old libraries. Run the package check below even if the node
needed no installation or reboot.

### Verify Longhorn reads

On your laptop, compare current attachments with the pre-maintenance inventory. Check
every previously attached volume and its workload, even if it moved to a different node.
Longhorn can report healthy while reads fail. For each attached V1 volume, select the
running instance manager on its **current** node and read one block without writing data.

```bash
kubectl -n longhorn-system get volumes.longhorn.io \
  -o custom-columns='VOLUME:.metadata.name,NODE:.status.currentNodeID,STATE:.status.state'
kubectl -n longhorn-system get pods -l longhorn.io/component=instance-manager -o wide
kubectl -n longhorn-system exec "${MANAGER:?Set the current instance manager pod}" \
  -c instance-manager -- timeout 10 dd "if=/dev/longhorn/${VOLUME:?Set the volume name}" \
  of=/dev/null bs=4096 count=1 iflag=direct
```

Require one full 4096-byte read per volume, recovered workloads and no new I/O errors.
Stop on a timeout, missing device or incomplete coverage. Never attach an intentionally
detached volume just to test it.

### Verify all packages

**In SSH on each node**, confirm the hostname against step 1. Refresh the indexes and
check the result after the node is back in service. Run this block in Bash.

```bash
(
  set -eo pipefail
  export LC_ALL=C
  hostname -s
  result=$(apt -o APT::Update::Error-Mode=any update)
  printf '%s\n' "$result"
  upgrades=$(apt list --upgradable)
  printf '%s\n' "$upgrades"
  grep -Fxq 'All packages are up to date.' <<<"$result"
  [[ "$upgrades" != */* ]]
  apt-get -s --with-new-pkgs upgrade |
    grep -Fx '0 upgraded, 0 newly installed, 0 to remove and 0 not upgraded.'
)
```

Require a successful refresh, the exact message `All packages are up to date.`, an empty
upgrade list and a zero-change simulation. Record the hostname and result. A failed check
or missing output leaves the node unverified. If packages remain, report their names,
versions and reasons, including holds, phased rollouts or explicit exclusions. Report
deferred storage updates separately as `DEFERRED` and the overall rollout as `INCOMPLETE`
even when the kernel and approved changes passed. Never override holds, phasing or exclusions
to clear the list. Return to step 2 for approval of any changes.

Continue with the next node using the same target. Repeat step 4 for each required reboot.

**After the last node**, run `bash scripts/maintenance-check.sh nodes` with the stack 01
kubeconfig for Rancher, or `make maintenance-check CLUSTER="$CLUSTER"` for RKE2. Look
for `PASS` and the target kernel on every row. These checks do not inspect APT. Match
the node list from step 1 against the recorded APT results before reporting completion.

## Health checks

Run only the matching checks **on your laptop** before and after each node. Only the
node you drained may show `SchedulingDisabled`.

### Rancher health checks

```bash
jq -r '.[].name' <<<"$SERVERS"
kubectl get nodes -L node-role.kubernetes.io/etcd
kubectl get --raw='/readyz?verbose'
kubectl -n system-upgrade get plans.upgrade.cattle.io,jobs
kubectl -n cattle-system get deploy,pods -o wide
kubectl -n kube-system get daemonset/traefik
RANCHER_HOST=$(kubectl -n cattle-system get ingress rancher -o jsonpath='{.spec.rules[0].host}')
curl -fsS --max-time 15 "https://${RANCHER_HOST:?}/ping"
```

Match the full server list from step 1. Require every server Ready with the etcd role,
`[+]etcd ok`, no active upgrade jobs and a `pong` from the expected Rancher hostname.
While drained, verify other servers still serve Rancher and Traefik. Skip the rollout
checks below until the node is schedulable again.

Before starting and after returning each node to service, require all desired replicas
Ready and review `make status` for unexpected failures.

```bash
kubectl -n cattle-system rollout status deployment/rancher --timeout=10m
kubectl -n kube-system rollout status daemonset/traefik --timeout=10m
make status
```

### RKE2 health checks

```bash
kubectl get nodes -L node-role.kubernetes.io/etcd
kubectl get --raw='/readyz?verbose' | grep etcd
kubectl -n longhorn-system get volumes.longhorn.io
make vault-check CLUSTER="$CLUSTER"
```

Require all nodes Ready, `[+]etcd ok` and a passing Vault check. Before maintenance
and after uncordoning, require healthy attached volumes. For detached volumes marked
`unknown`, confirm all expected replicas are healthy in Longhorn.

While a node is drained, a volume may temporarily lose redundancy. For each affected
volume, confirm a healthy replica on another node and account for every missing replica
on the drained node. Stop on any unexplained degradation or loss of access.

## Unseal transit

[Recover each restarted peer](vault-upgrade.md#rolling-maintenance) before continuing.
Select the affected pod and wait until it is Running.

```bash
kubectl -n vault-transit get pods -o wide
kubectl -n vault-transit exec "${PEER:?set PEER to the restarted pod name}" -- vault status
```

If Transit is uninitialized, stop. Do not initialize it again. If initialized and sealed,
run this command three times. Enter a different share at each
[hidden prompt](https://developer.hashicorp.com/vault/docs/commands/operator/unseal).

```bash
kubectl -n vault-transit exec -it "$PEER" -- vault operator unseal
```

Farm Vault unseals automatically. Wait for `make vault-check CLUSTER="$CLUSTER"` to pass.

## Install security fixes and routine upgrades

Keep security fixes and any approved routine upgrades in one version-pinned transaction.
Avoid blanket `apt upgrade` or `make upgrade-packages` runs that could include deferred changes.

**In SSH**, preview the node's [Ubuntu security policy](https://ubuntu.com/server/docs/how-to/software/automatic-updates/).
Check for held packages and confirm automatic reboots are disabled.

```bash
apt-mark showhold
apt-config dump | grep -E '^Unattended-Upgrade::(Allowed-Origins|Origins-Pattern|Automatic-Reboot|Package-Blacklist)'
unattended-upgrade --dry-run --verbose
```

Ubuntu defaults to automatic reboot off when `Automatic-Reboot` is unset. Stop if enabled.
Wait for active APT jobs to finish. Cross-check the dry run with the refreshed preview in
step 2. Held packages and local exclusions can hide fixes from the dry run.

For each proposed fix, run `apt-cache policy <package>` and confirm the exact version
comes from an Ubuntu security archive such as `noble-security`. Leave kernel images,
modules and their metapackages for the kernel step. Check each selected routine version
with `apt-cache policy` too. Report unresolved fixes. **Skip the install only if neither
security fixes nor routine upgrades were selected.**

Enter the approved [package versions](https://manpages.ubuntu.com/manpages/noble/man8/apt-get.8.html)
as space-separated `name=version` pairs. Simulate the exact transaction first.

```bash
read -ra PACKAGES -p 'Approved security and routine packages (name=version): '
apt-get -s --no-remove install "${PACKAGES[@]}"
```

Stop on a kernel change, downgrade, removal or unapproved package. If a dependency pulls
in a deferred update, leave the dependent package out and simulate again. Get approval
for any revised plan.

**RKE2 only.** Check every `Inst` and `Conf` line, including dependencies, against the
[storage list](#identify-longhorn-dependencies). If any match, require explicit selection
of those packages and [prepare this node](#prepare-one-rke2-node-for-storage-updates)
before continuing. Repeat the exact simulation after preparation. Stop if the versions,
dependencies or risks changed. If the plan changed during maintenance, restore service
when safe before seeking a revised plan. Recheck that [storage is idle](#confirm-storage-is-idle)
immediately before the storage transaction.

For every environment, review the install prompt before confirming. Abort on any difference
from the approved simulation.

```bash
apt-get --no-remove install "${PACKAGES[@]}"
```

Repeat the dry run and the step 2 package check. Report remaining security fixes and
deferred routine upgrades separately. Return to step 3.

## Install a missing kernel

**Only use this section if step 2 shows an older kernel and the target is absent.**
These Ubuntu hosts use `linux-image-virtual`. In SSH, preview the change first.

```bash
df -h / /boot
apt-cache depends linux-image-virtual
apt-get -s --no-remove install linux-image-virtual "linux-image-${TARGET:?}"
```

Check free space and require the dependency to match `linux-image-$TARGET` exactly.
Stop if the refresh fails, the target is unavailable or the simulation proposes a different
release or unrelated changes. On RKE2, stop if the simulation includes a storage package.
Return to step 2 and handle it separately before retrying the kernel transaction.
Keep the old kernel for recovery.

```bash
apt-get --no-remove install linux-image-virtual "linux-image-${TARGET:?}"
dpkg-query -W -f='${Status}\n' "linux-image-$TARGET"
```

Require `install ok installed` and return to step 3 to verify the boot image.

## If the drain stalls

Leave the node cordoned. Keep every other node online and **do not reboot yet**.

- **Rancher** — Check the blocking pod's disruption budget, placement and local storage.
  Keep the remaining management servers online. Never force eviction.
- **RKE2 Vault** — If transit moved, [unseal it](#unseal-transit) in another terminal on the
  same cluster. Wait for the farm to recover. Never bypass a disruption budget.
- **RKE2 Longhorn** — Check rebuild progress and free space on the remaining nodes. The
  [drain policy](https://longhorn.io/docs/latest/references/settings/#node-drain-policy)
  protects the last healthy replica.
- **Temporary files** — If `emptyDir` blocks eviction, retry the drain with
  `--delete-emptydir-data` only after confirming every affected pod can lose those files.

Retry the [drain](https://kubernetes.io/docs/tasks/administer-cluster/safely-drain-node/)
on the same node. Continue only after it succeeds and the health checks pass.
