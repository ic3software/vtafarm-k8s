# Ubuntu security and kernel updates on RKE2

Apply security fixes and the approved kernel in one maintenance window. **Decide whether
to reboot after both checks.** If the target is running and Ubuntu has no reboot request,
leave the node in service. An APT index refresh alone never calls for a reboot.

## Run with an AI assistant

Replace `<environment>` with `dev`, `staging` or `production` and send this line to your assistant.

```text
Follow docs/kernel-update.md to apply security and kernel updates in <environment> only.
```

**You decide when to update and when to reboot.** The assistant must ask before applying
updates, then ask separately for each node that needs a reboot. Approving updates never
authorizes a drain or reboot.

For a manual update, [start at step 1](#1-compare-running-kernels-in-one-cluster).

### Agent instructions

- Use the requested environment as `ENVIRONMENT` in step 1. If it is missing or ambiguous,
  ask which one to use. **Read and change only `rke2-vtafarm-$ENVIRONMENT`.** This includes
  kubeconfigs, state, SSH, backups and application checks. Never query another environment,
  even for read-only validation. Keep this scope when following linked instructions.
- Start read-only. Compare running kernels within the selected cluster, then report kernel
  options and security fixes separately for every node. Include the reboot flag and
  expected downtime.
- [Stop for update approval](#approve-the-update-plan) before making changes.
  Work one node at a time. Keep `TARGET` fixed in every SSH session.
  Never downgrade. Check security updates even when the kernel is current.
- If step 3 calls for a reboot, [stop for node approval](#approve-the-outage-for-one-node)
  before pausing traffic, stopping jobs, cordoning, draining or rebooting. Wait for the
  user's explicit reply in chat. A maintenance window alone grants no permission.
- Report packages applied or deferred, the final kernel, the reboot decision and health
  checks for each node.
- Stop if the context, hostname or boot image differs from the plan, a check fails or
  a drain stalls. Report the affected node and its cordon status. Never bypass disruption
  budgets. Get explicit approval before deleting `emptyDir` data.
- If transit seals, ask the operator to [unseal it](#unseal-transit) in their own terminal.
  Never request keys in chat. Resume only after `make vault-check CLUSTER="$CLUSTER"` passes.

## 1. Compare running kernels in one cluster

**On your laptop**, open Bash in the repository root. Use one cluster per shell.
For an assisted run, set `ENVIRONMENT` from the request and skip the prompt.

```bash
read -rp 'Environment (staging, dev or production): ' ENVIRONMENT
case "$ENVIRONMENT" in dev|staging|production) ;; *) echo 'Invalid environment'; exit 1 ;; esac
export CLUSTER="rke2-vtafarm-$ENVIRONMENT"
export KUBECONFIG="$PWD/stacks/03-rke2-clusters/clusters/$CLUSTER/kubeconfig.yaml"
[[ "$(kubectl config current-context)" == "$CLUSTER" ]] || { echo 'Check the context'; exit 1; }
make node-check CLUSTER="$CLUSTER" || exit 1
```

Report the **KERNEL** column for each node and whether all releases match. A single node
passes the comparison by itself. A `PASS` also requires Ready, schedulable nodes. If the
check fails, report the differences and stop. Matching kernels can still be out of date.
Use only this cluster's APT data in step 2. No other cluster or release report is required.

## 2. Preview changes without installing anything

Inspect every node before making changes. Dev has only `control-plane-primary-1`.
For staging and production, use this order.

| First | Second | Third | Last |
| --- | --- | --- | --- |
| `worker-primary-1` | `control-plane-primary-3` | `control-plane-primary-2` | `control-plane-primary-1` |

**On your laptop**, enter the node suffix from above. Find the matching `public_ip` in
the output. Keep this terminal open for Kubernetes commands.

```bash
read -rp 'Node suffix: ' SUFFIX
NODE="$CLUSTER-$SUFFIX"
kubectl get node "$NODE"
make outputs-rke2 CLUSTER="$CLUSTER"
```

**In a second terminal**, replace `<public_ip>` in `ssh root@<public_ip>` with that address.
If the node uses a non-default identity, use `ssh -i "$SSH_KEY" root@<public_ip>` with
the local key configured for this node. Verify the host key on first use. Stop if
`hostname -s` differs from the full node name on your laptop.

```bash
hostname -s
```

### Check kernel versions and upgrade options

After confirming the hostname, run these read-only checks on the node.

```bash
echo "Running:   $(uname -r)"
echo "Boot image: $(readlink -f /boot/vmlinuz)"
echo "Boot ID:    $(cat /proc/sys/kernel/random/boot_id)"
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

for package in apt.Cache():
    if not package.is_installed:
        continue
    for version in package.versions:
        if apt_pkg.version_compare(version.version, package.installed.version) <= 0:
            continue
        if any(o.origin.startswith("Ubuntu") and o.archive.endswith("-security")
               for o in version.origins):
            print(package.name, package.installed.version, "->", version.version)
            break
PY
```

Compare the security versions with the simulated upgrade. Report package names, installed
and security versions, holds and any fixes APT cannot apply. Count kernel images, modules
and metapackages only in the kernel plan. Exclude routine upgrades. Report zero pending
security fixes only when the check succeeds and none remain. If `python3-apt` is missing,
report the check as incomplete. Do not install tools during the preview.

### Approve the update plan

**Stop and wait for explicit approval.** Present the kernel and security findings separately.
Require a common target across all nodes and report service restart risks. Ask whether to
apply the listed updates to the named cluster, then end your turn. Do not refresh APT or
install anything until the user agrees.

## 3. Apply updates and decide whether to reboot

**After approval**, refresh the index over SSH on each node and rerun the preview commands
from step 2. Finish this comparison across the cluster before installing any packages.

```bash
apt-get -o APT::Update::Error-Mode=any update
```

Stop on a failed refresh, conflicting candidates across nodes, a different kernel family
or a newer running kernel. Get approval again if the target or planned changes differ.

### Once per cluster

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

1. [Apply the security fixes](#install-security-fixes) for this node. Skip the install if
   none are pending. A package may restart a service even when the host stays online.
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

Require a clean package audit and `/boot/vmlinuz-$TARGET` as the boot image. Stop on any
mismatch. Review services listed by `needrestart` separately. A service restart alone
does not require rebooting the host.

| Running kernel | `/run/reboot-required` | Action |
| --- | --- | --- |
| Approved target | Absent | **No reboot.** Skip drain, cordon and step 4. [Verify services](#verify-services). |
| Approved target | Present | Report Ubuntu's reboot request. Stop for approval in step 4. |
| Older than the approved boot target | Either | Report the pending kernel change. Stop for approval in step 4. |

If a reboot falls outside the approved window, report it as pending and stop before
draining. Never clear the marker manually.

## 4. Get approval before any disruption

**Read-only checks first.** On your laptop, identify the workloads on the selected node.
Draining can interrupt service before the host reboots.

```bash
kubectl get pods -A --field-selector "spec.nodeName=$NODE"
kubectl get pdb -A
```

### Approve the outage for one node

**Stop here.** Never combine package installation and drain or reboot in one command or
background job. Report the cluster, full node name, reason for reboot, affected workloads,
Vault and Longhorn impact, and expected downtime. State what is uncertain.

| Environment | What the user must approve |
| --- | --- |
| Dev | Pause traffic and jobs, then reboot the only node. The whole cluster will be offline. |
| Staging or production | Cordon, drain and reboot this node. Pods may be unavailable while they move. |

**Dev only:** With the reboot request, ask the user to run `make dev-tunnel` in the
parent workspace (`make -C .. dev-tunnel` from this repository) and keep the existing
`cloudflared` connector online through recovery. Wait for confirmation that both are
running before pausing traffic. Starting the tunnel does not authorize a reboot.

Ask the user to **proceed now** or **defer** for this node. **End your turn and wait for
an explicit reply in chat.**

Until the user approves those actions for this node, **leave traffic, jobs and scheduling
unchanged**. If the user defers, declines or gives an unclear answer, report the pending
reboot and stop the rollout. Do not move to the next node. Never treat silence, the update
plan or a shell prompt as approval.

Approval covers one reboot of this node only. Recheck health and the reboot reason before
proceeding. If the impact changes, ask again. If the reboot is no longer needed, skip to
[verify services](#verify-services).

### Dev

Dev has no in-cluster vtafarm API or frontend. Some tenants use a `vta-activate` init
container that waits for the external dev API on every pod start. `make dev` starts
localhost mode. These pods need the API reachable through the dev tunnel.

After approval, pause traffic and background jobs. **Skip the drain** and leave the node
schedulable. Go straight to [reboot the selected node](#reboot-the-selected-node).

### Production or staging

Confirm the other nodes have space for the pods and Longhorn replicas. If a farm Vault pod
will move, its budget must allow an eviction. If this node hosts `vault-transit-0`, be ready
to [unseal transit](#unseal-transit) after it moves. Drain only the approved node.

```bash
kubectl drain "$NODE" --ignore-daemonsets --timeout=30m
```

**Wait for the drain to succeed.** It also cordons the node. Single-replica Longhorn
volumes may take time to move. If the drain stalls, [check the cause](#if-the-drain-stalls).
Repeat the [health checks](#health-checks) before rebooting.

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

**On your laptop**, wait for the node. After a dev reboot or any transit restart,
[check and unseal transit](#unseal-transit) before waiting for farm Vault to recover.

```bash
kubectl wait --for=condition=Ready "node/$NODE" --timeout=15m
kubectl get node "$NODE" -o jsonpath='{.status.nodeInfo.kernelVersion}{"\n"}'
```

Confirm the approved kernel and repeat the [health checks](#health-checks).
**Only if you drained this node**, run `kubectl uncordon "$NODE"`.

In every environment, require HTTP 200 from an existing VTA tenant's `/readyz` through
its ingress. The tenant's root path can return an [empty 404](cluster-migration.md#9-common-problems).

- **Dev** uses tenant ingress and PostgreSQL. Skip the API `/health` check and do not ask
  for an API URL. Confirm PostgreSQL accepts connections with
  `kubectl -n default exec deploy/vtafarm-dev-postgres -- pg_isready -U postgres -d vtafarm`.
  Check that all previously Ready tenants recover, including those without ingress.
  If a pod stalls in `vta-activate`, check `make -C .. status` and the dev tunnel connection.
  Resume paused traffic and jobs once tenant readiness and PostgreSQL pass.
- **Staging and production** also require HTTP 200 from the selected environment's API
  `/health` through its ingress.

Review any services still using old libraries and report deferred fixes.
Continue with the next node using the same target.
Repeat the approval in step 4 for every node that needs a reboot.

**After the last node**, run `make maintenance-check CLUSTER="$CLUSTER"`. Look for
`PASS` and the target kernel on every row. Mixed versions are normal between reboots.

## Health checks

Run these **on your laptop** before and after each node.

```bash
kubectl get nodes -L node-role.kubernetes.io/etcd
kubectl get --raw='/readyz?verbose' | grep etcd
kubectl -n longhorn-system get volumes.longhorn.io
make vault-check CLUSTER="$CLUSTER"
```

Require all nodes Ready, `[+]etcd ok`, healthy attached volumes and a passing Vault check.
For detached volumes marked `unknown`, confirm all expected replicas are healthy in Longhorn.
Only the node you drained may show `SchedulingDisabled`.

## Unseal transit

**On your laptop**, wait for `vault-transit-0` to be Running, then check its status.

```bash
kubectl -n vault-transit get pod vault-transit-0 -o wide
kubectl -n vault-transit exec vault-transit-0 -- vault status
```

If `Sealed` is false, you are done. If initialized and sealed, run this command three times.
Enter a different share at each [hidden prompt](https://developer.hashicorp.com/vault/docs/commands/operator/unseal).

```bash
kubectl -n vault-transit exec -it vault-transit-0 -- vault operator unseal
```

Farm Vault unseals automatically. Wait for `make vault-check CLUSTER="$CLUSTER"` to pass.
If transit reports that it is uninitialized, stop. Do not initialize it again.

## Install security fixes

Plain `apt upgrade` and `make upgrade-packages` include routine updates. For this runbook,
install only reviewed Ubuntu security versions and their required dependencies.

**In SSH**, preview the node's [Ubuntu security policy](https://ubuntu.com/server/docs/how-to/software/automatic-updates/).
Check for held packages and confirm automatic reboots are disabled.

```bash
apt-mark showhold
apt-config dump | grep -E '^Unattended-Upgrade::(Allowed-Origins|Origins-Pattern|Automatic-Reboot)'
unattended-upgrade --dry-run --verbose
```

Ubuntu defaults to automatic reboot off when `Automatic-Reboot` is unset. Stop if enabled.
Wait for active APT jobs to finish. Cross-check the dry run with the refreshed preview in
step 2. Held packages and local exclusions can hide fixes from the dry run.

For each proposed fix, run `apt-cache policy <package>` and confirm the exact version
comes from an Ubuntu security archive such as `noble-security`. Leave kernel images,
modules and their metapackages for the kernel step. Report unresolved fixes.
**If no fixes remain, return to step 3 without running the next commands.**

Enter the approved [package versions](https://manpages.ubuntu.com/manpages/noble/man8/apt-get.8.html)
as space-separated `name=version` pairs. Simulate the exact transaction first.

```bash
read -ra FIXES -p 'Security packages (name=version): '
apt-get -s --no-remove install "${FIXES[@]}"
```

Stop if you see a kernel change, downgrade, removal or unrelated package. If the plan
matches, install the same versions. Review the prompt before confirming.

```bash
apt-get --no-remove install "${FIXES[@]}"
```

Repeat the dry run and report any remaining security fixes. Return to step 3.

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
release or unrelated changes. Keep the old kernel for recovery.

```bash
apt-get --no-remove install linux-image-virtual "linux-image-${TARGET:?}"
dpkg-query -W -f='${Status}\n' "linux-image-$TARGET"
```

Require `install ok installed` and return to step 3 to verify the boot image.

## If the drain stalls

Leave the node cordoned. Keep every other node online and **do not reboot yet**.

- **Vault** — If transit moved, [unseal it](#unseal-transit) in another terminal on the
  same cluster. Wait for the farm to recover. Never bypass a disruption budget.
- **Longhorn** — Check rebuild progress and free space on the remaining nodes. The
  [drain policy](https://longhorn.io/docs/latest/references/settings/#node-drain-policy)
  protects the last healthy replica.
- **Temporary files** — If `emptyDir` blocks eviction, retry the drain with
  `--delete-emptydir-data` only after confirming every affected pod can lose those files.

Retry the [drain](https://kubernetes.io/docs/tasks/administer-cluster/safely-drain-node/)
on the same node. Continue only after it succeeds and the health checks pass.
