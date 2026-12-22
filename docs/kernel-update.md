# How to update the kernel on RKE2

## Run with Claude or Codex

Open the repository in Claude or Codex and paste this prompt. Edit the cluster and target
first. For a manual update, [start at step 1](#1-check-the-cluster).

```text
Read docs/kernel-update.md and follow steps 1–5 for rke2-vtafarm-dev only.
Use 6.8.0-155-generic as the target kernel.
First inspect every node without making changes. Show me the running kernel,
the boot image, the proposed action and expected downtime for each node.
Wait for my approval of the plan, then carry it out one node at a time.
After each reboot, verify recovery before continuing. Report the final results.
```

### Agent instructions

- Use live checks. The table below is a dated example. Use the requested cluster and
  kernel throughout, including in shell commands. Never move on to another cluster.
- Skip nodes already running the target. After backups, install only if the target is
  missing. If it is installed but the boot image points elsewhere, stop and explain why.
- Stop if the context, hostname or boot image differs from the plan, a check fails or
  a drain stalls. Report the affected node and its cordon status. Never bypass disruption
  budgets. Get explicit approval before deleting `emptyDir` data.
- If transit seals, ask the operator to [unseal it](#unseal-transit) in their own terminal.
  Never request keys in chat. Resume only after `make vault-check CLUSTER="$CLUSTER"` passes.

## Example rollout on 2026-12-22

**Skip the install for this rollout.** All nine nodes had `6.8.0-155-generic` installed
when checked. Dev and production still needed a reboot to start using it.

| Cluster | Running kernel | What to do |
| --- | --- | --- |
| Staging | `6.8.0-155-generic` | Done. Leave all four nodes running. |
| Dev | `6.8.0-149-generic` | Schedule downtime and reboot the only node. |
| Production | `6.8.0-138-generic` | Once dev passes, reboot one node at a time. |

## 1. Check the cluster

**On your laptop**, open Bash in the repository root. Start with dev. For production,
open a fresh shell and change the first line to `export CLUSTER=rke2-vtafarm-production`.

```bash
export CLUSTER=rke2-vtafarm-dev
export KUBECONFIG="$PWD/stacks/03-rke2-clusters/clusters/$CLUSTER/kubeconfig.yaml"
kubectl config current-context
make node-check CLUSTER="$CLUSTER"
```

Check that the context matches `$CLUSTER`. Read the **KERNEL** column even if you see
`PASS`. All four production nodes can agree on the same old kernel.

## 2. Check what will boot next

Pick one node. Use `control-plane-primary-1` for dev. In production, follow this order.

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
```

The lines marked `ii` list installed kernels. Save the boot ID for step 5.

| What you see | Next step |
| --- | --- |
| Running `6.8.0-155-generic` | Done. Skip this node. |
| Running an older kernel and the path ends in `vmlinuz-6.8.0-155-generic` | Continue to step 3. |
| Older kernel and no `ii linux-image-6.8.0-155-generic` | [Install it](#install-a-missing-kernel), then repeat this check. |
| A newer or unexpected version | Stop and confirm the target. Never downgrade to match this example. |

## 3. Prepare for downtime

### Once per cluster

- Confirm recent Longhorn and application backups.
- Take a [Vault snapshot](vault-upgrade.md#before-you-start). Have three transit shares ready.
- On a **control-plane server**, run `rke2 etcd-snapshot save`, then `rke2 etcd-snapshot ls`.
  Verify an off-node copy and access to the matching [server token](https://docs.rke2.io/datastore/backup_restore).
  `make snapshot` only backs up the management cluster.

**Before each reboot**, run the [health checks](#health-checks) on your laptop.
Then follow the instructions for your environment.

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
TARGET=6.8.0-155-generic
test -s "/boot/vmlinuz-$TARGET" && test -s "/boot/initrd.img-$TARGET" &&
  test -d "/lib/modules/$TARGET" && echo 'Boot files present'
grep -h '^GRUB_DEFAULT=' /etc/default/grub /etc/default/grub.d/*.cfg
grub-editenv list | awk '/^(next_entry|saved_entry)=/'
grep -m1 -E '^[[:space:]]*linux[[:space:]]' /boot/grub/grub.cfg | awk '{print $2}'
```

After the hostname, expect exactly these three lines. Stop if they differ.

```text
Boot files present
GRUB_DEFAULT=0
/boot/vmlinuz-6.8.0-155-generic
```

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

Expect `6.8.0-155-generic`, a **different boot ID** and `No reboot pending`.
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
traffic and jobs once both work. For production, return to step 2 for the next node.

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
apt-get -s --no-remove install linux-image-virtual
```

Check free space and confirm the dependency is exactly `linux-image-6.8.0-155-generic`
for this rollout. Stop if the simulation proposes another release or unrelated changes.
If the plan matches, install the kernel and return to step 2. Keep the old kernel for recovery.

```bash
apt-get --no-remove install linux-image-virtual
```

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
