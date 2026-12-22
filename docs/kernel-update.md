# How to update the kernel on RKE2

## Run with an AI assistant

Replace `<environment>` with `dev`, `staging` or `production` and send this line to your assistant.

```text
Follow docs/kernel-update.md to update the kernel in <environment> only.
```

For a manual update, [start at step 1](#1-choose-the-target).

### Agent instructions

- Use the requested environment as `ENVIRONMENT` in step 1. If it is missing or ambiguous,
  ask which one to use. Change only `rke2-vtafarm-$ENVIRONMENT`.
- Start with read-only checks in steps 1 and 2. Explain the target choice. For each node,
  report the running and installed kernels, boot image, APT candidate, proposed target,
  action and expected downtime. Use other clusters only for read-only validation.
- Wait for plan approval. Follow steps 3–5 one node at a time, verifying recovery after
  each reboot. Report the final results.
  Set `TARGET` from the approved plan in each SSH session. Never downgrade or change
  the target midway through a rollout.
- Skip nodes already running the target. After backups, install only if the target is
  missing. If it is installed but the boot image points elsewhere, stop and explain why.
- Stop if the context, hostname or boot image differs from the plan, a check fails or
  a drain stalls. Report the affected node and its cordon status. Never bypass disruption
  budgets. Get explicit approval before deleting `emptyDir` data.
- If transit seals, ask the operator to [unseal it](#unseal-transit) in their own terminal.
  Never request keys in chat. Resume only after `make vault-check CLUSTER="$CLUSTER"` passes.

## 1. Choose the target

| Updating | Which kernel should run? |
| --- | --- |
| Staging | The kernel offered by Ubuntu's `linux-image-virtual` package in step 2. |
| Dev | The kernel running on every staging node after staging passes verification. |
| Production | The same staging kernel, after dev also passes verification on that release. |

**On your laptop**, open Bash in the repository root. Choose one cluster per shell.

```bash
read -rp 'Environment (staging, dev or production): ' ENVIRONMENT
export CLUSTER="rke2-vtafarm-$ENVIRONMENT"
export KUBECONFIG="$PWD/stacks/03-rke2-clusters/clusters/$CLUSTER/kubeconfig.yaml"
kubectl config current-context
make node-check CLUSTER="$CLUSTER"
```

Check that the context matches `$CLUSTER`. A `PASS` means the nodes agree on a version.
They could all be running an older kernel.

**For dev or production**, verify the clusters that already run the proposed kernel.
Skip this block when updating staging.

```bash
make maintenance-check CLUSTER=rke2-vtafarm-staging
if [[ "$ENVIRONMENT" == production ]]; then
  make maintenance-check CLUSTER=rke2-vtafarm-dev
fi
```

Use the full release from staging's **KERNEL** column. For production, dev must show
that same release. Stop if either required check fails or the application checks in
step 5 have not passed on those clusters. Ignore newer APT candidates in dev or production.

## 2. Check what will boot next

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
Check that `hostname -s` matches the full node name on your laptop.

```bash
hostname -s
echo "Running:   $(uname -r)"
echo "Boot image: $(readlink -f /boot/vmlinuz)"
echo "Boot ID:    $(cat /proc/sys/kernel/random/boot_id)"
dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 'linux-image-*' | grep '^ii'
apt-cache policy linux-image-virtual
apt-cache depends linux-image-virtual
```

The `ii` lines show installed kernels. Save the boot ID for step 5.

**For staging**, find `Depends: linux-image-<release>` and drop the `linux-image-` prefix.
Use the remaining release, including the suffix, as the proposed target. The `Candidate`
field shows the package version, which can differ from the kernel release.

The first check uses [cached APT metadata](https://manpages.ubuntu.com/manpages/noble/man8/apt-cache.8.html).
After approval, run `apt-get update` on each staging node and repeat both `apt-cache`
commands. Stop if a refresh fails or the nodes disagree. If the target changes, get the
revised plan approved before installing or rebooting.

| What you see | Next step |
| --- | --- |
| Running the target | Skip this node. |
| Running an older release, boot image points to the installed target | Reboot only. Continue to step 3. |
| Running an older release, target missing | Back up in step 3, then install before draining. |
| Newer kernel, different kernel family or unexpected boot image | Stop and investigate. Never downgrade. |

## 3. Prepare for downtime

### Once per cluster

- Confirm recent Longhorn and application backups.
- Take a [Vault snapshot](vault-upgrade.md#before-you-start). Have three transit shares ready.
- On a **control-plane server**, run `rke2 etcd-snapshot save`, then `rke2 etcd-snapshot ls`.
  Verify an off-node copy and access to the matching [server token](https://docs.rke2.io/datastore/backup_restore).
  `make snapshot` only backs up the management cluster.

### Before each node

Run the [health checks](#health-checks) on your laptop. In the node's SSH session, enter
the full approved release from staging. Keep this shell open for step 4.

```bash
read -rp 'Approved kernel release: ' TARGET
```

If the target is missing, [install it](#install-a-missing-kernel) now. Otherwise skip APT.
Confirm `readlink -f /boot/vmlinuz` points to `/boot/vmlinuz-$TARGET` before continuing.

### Dev

Pause traffic and background jobs. The whole cluster will be offline. **Skip the drain**
and leave the node schedulable. There is nowhere else to move the pods. Go to step 4.

### Production or staging

**On your laptop**, check which pods will move. If this node hosts `vault-transit-0`,
be ready to [unseal transit](#unseal-transit) as soon as it restarts on another node.

```bash
kubectl get pods -A --field-selector "spec.nodeName=$NODE"
kubectl get pdb -A
```

Confirm the other nodes have space for the pods and Longhorn replicas. If a farm Vault pod
will move, its budget must allow an eviction. Then drain just this node.

```bash
kubectl drain "$NODE" --ignore-daemonsets --timeout=30m
```

**Wait for the drain to succeed.** It also cordons the node. Single-replica Longhorn
volumes may take time to move. If the drain stalls, [check the cause](#if-the-drain-stalls).
Repeat the [health checks](#health-checks) before rebooting.

## 4. Reboot the selected node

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

Enter the full node name from your laptop to confirm the reboot.

```bash
read -rp 'Full node name to reboot: ' CONFIRM_NODE
if [[ -n "$CONFIRM_NODE" && "$CONFIRM_NODE" == "$(hostname -s)" &&
      "$(readlink -f /boot/vmlinuz)" == "/boot/vmlinuz-$TARGET" ]]; then
  systemctl reboot
else
  echo 'Stopped. Check the hostname and kernel again.'
fi
```

## 5. Verify before moving on

SSH will disconnect. Reconnect to the same node and run these commands.

```bash
uname -r
cat /proc/sys/kernel/random/boot_id
test ! -f /run/reboot-required && echo 'No reboot pending'
```

Expect the approved release, a **different boot ID** and `No reboot pending`.
If the server fails to boot, use the Hetzner console to select the previous kernel in
GRUB's advanced options. Stop the rollout.

**On your laptop**, wait for the node. After a dev reboot or any transit restart,
[check and unseal transit](#unseal-transit) before waiting for farm Vault to recover.

```bash
kubectl wait --for=condition=Ready "node/$NODE" --timeout=15m
kubectl get node "$NODE" -o jsonpath='{.status.nodeInfo.kernelVersion}{"\n"}'
```

Confirm the same kernel and repeat the [health checks](#health-checks).
**Only if you drained this node**, run `kubectl uncordon "$NODE"`.

Check the API's `/health` endpoint for HTTP 200 and open an existing tenant. Resume dev
traffic and jobs once both work. For staging or production, repeat steps 2–5 for the next
node using the same approved release.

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

## Install a missing kernel

**Only use this section if step 2 shows an older kernel and the target is absent.**
These Ubuntu hosts use `linux-image-virtual`. In SSH, preview the change first.

```bash
df -h / /boot
apt-get update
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
