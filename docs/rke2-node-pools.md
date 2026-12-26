# RKE2 node pools

Named pools let different Hetzner server shapes coexist in one Rancher-provisioned RKE2
cluster. Every pool has an independent count and server type.
Server pools carry the `etcd` and `controlplane` roles; worker pools carry only `worker`.

The pool name is included in new node names and in the Hetzner `node_pool` label:

```text
rke2-vtafarm-staging-control-plane-green-1
rke2-vtafarm-staging-worker-batch-1
```

Add a pool or increase an existing pool's `count` to create nodes. Decrease `count` or remove a
pool to retire nodes through the guarded apply workflow.

## Node numbering and private addresses

Every pool has its own one-based node sequence, such as `control-plane-green-1` through
`control-plane-green-3`. Hetzner assigns private addresses and the bootstrap discovers them
before registering with Rancher; users do not allocate address slots in pool config. Dev server
pools use stable private addresses derived from their pool names so adding another pool does not
renumber an existing node.

## Move three CX33 servers to CX43

Take an etcd snapshot and confirm Longhorn backups before changing membership. The migration
uses two separate `make apply-rke2` runs.

### 1. Add the CX43 pool

Start with the `primary` pool, then add `green`. Only the three `green` nodes are new.

```hcl
server_pools = {
  primary = {
    count         = 3
    server_type   = "cx33"
    auto_location = false
  }

  green = {
    count         = 3
    server_type   = "cx43"
    auto_location = true
  }
}
```

`auto_location = false` pins a pool to the cluster `location`. With `true`, the location is
omitted and Hetzner chooses among the server type's locations in the same network zone. The
Hetzner API does not support a preferred location followed by ordered fallbacks, so automatic
placement may choose any of those locations rather than trying the configured location first.

Multiple server pools automatically permit the temporary even total needed for a migration.
Six etcd members require a quorum of four and tolerate only two failures, the same as five;
the even topology is for migration, not steady state. A single server pool must remain odd.

```bash
make plan-rke2  CLUSTER=rke2-vtafarm-staging
make apply-rke2 CLUSTER=rke2-vtafarm-staging
kubectl --kubeconfig=stacks/03-rke2-clusters/clusters/rke2-vtafarm-staging/kubeconfig.yaml get nodes -w
```

The plan must create three `control-plane-green-*` resources and must not delete or replace a
`control-plane-primary-*` resource. Wait until all six nodes are Ready and Rancher reports the
cluster Active.

### 2. Retire the CX33 pool

Remove `primary` and return to an odd steady-state membership:

```hcl
server_pools = {
  green = {
    count         = 3
    server_type   = "cx43"
    auto_location = true
  }
}
```

The plan must contain only deletion of the three primary-pool servers and their load-balancer
targets. Run the wrapper, not a direct `tofu apply`:

```bash
make apply-rke2 CLUSTER=rke2-vtafarm-staging
```

Before OpenTofu may delete a VM, the wrapper:

1. rejects combined node creation and deletion;
2. verifies every surviving node and etcd endpoint is healthy;
3. cordons every retiring node so data cannot move to the next node being removed;
4. disables Longhorn scheduling and waits for replicas and backing images to evacuate;
5. drains the node without bypassing PDBs or deleting `emptyDir` data;
6. verifies that no engine, volume or CSI attachment still uses the node;
7. asks Rancher to retire its Machine and remove the etcd member;
8. rechecks etcd after each member; and
9. applies the saved plan only after all retiring Kubernetes nodes are gone.

Any failed safety check stops the run while the Hetzner VMs are still present. Fix the reported
condition and run the same command again; partial retirement is resumable.

## Development clusters

A dev cluster normally has one control-plane node and no load balancer. For a shape migration,
define exactly two one-node pools: `primary` and one replacement pool. The primary node keeps
the stable public API Primary IP while the replacement joins over the private network. After
the replacement is Ready, remove `primary`; the apply wrapper permits the dev cluster to retire
down to its single healthy replacement etcd member.

Dev pools remain pinned to the configured `location`, even when `auto_location = true`, because
the stable Primary IP is location-bound. Normal HA clusters can use automatic placement within
their private-network zone.

## Worker pools

Workers use the same model but do not need the temporary-etcd flag:

```hcl
worker_pools = {
  primary = {
    count         = 3
    server_type   = "cx33"
    auto_location = false
  }

  batch = {
    count         = 3
    server_type   = "cpx32"
    auto_location = true
  }
}
```

Add the new worker pool in one apply and remove the old pool in a later apply. Longhorn uses the
same evacuation boundary for worker and server pools.

## Longhorn storage requirements

RKE2 servers and workers use single-path storage. Cloud-init masks
`multipathd.socket` and `multipathd.service` before RKE2 registration
to prevent multipathd from claiming Longhorn devices. It also enables
`iscsid` for Longhorn.

On first boot, cloud-init also installs two update policies. Existing nodes
ignore changes to cloud-init user data and need a separate rollout.

- `/etc/apt/apt.conf.d/52longhorn-storage` excludes `open-iscsi`, `libopeniscsiusr`
  and `multipath-tools` from unattended upgrades. Other security updates remain enabled.
- `/etc/needrestart/conf.d/longhorn.conf` defers automatic restarts of `iscsid`,
  `open-iscsi`, `multipathd` and `systemd-networkd` after library updates.

Schedule deferred security updates and service restarts during maintenance.
Manual APT upgrades bypass the unattended exclusions. Package scripts can restart
iSCSI directly. The [rolling update command](upgrade.md#routine-package-updates)
drains RKE2 nodes and checks for detached volumes before installing packages.
Plan downtime for a single-node cluster.

### Roll out the policies to existing nodes

Run these commands in the repository root with the selected cluster's kubeconfig, OpenTofu
state access and verified SSH host keys. Use `SSH_KEY` to override the stack 01 key. The
commands check the cluster inventory and remote hostname. They use the same two files as
cloud-init. They do not run APT upgrades, restart services or reboot nodes.

Start with the staging worker. The read-only check compares content, owner and permissions.
The summary counts compliant nodes, nodes needing changes and failed checks. `MISSING`
and `DIFFERENT` are normal findings and return success. Review local customizations before
replacing them. A nonzero exit means the check could not complete or validation failed.
Resolve those errors first. File totals include only successfully checked nodes.

```bash
cluster=rke2-vtafarm-staging
worker="$cluster-worker-primary-1"
make storage-policy-check CLUSTER="$cluster"
```

Install and verify the worker first. Confirm both files report `OK` and the effective
APT exclusions and needrestart overrides pass validation.

```bash
make storage-policy-apply CLUSTER="$cluster" NODE="$worker"
make storage-policy-check CLUSTER="$cluster" NODE="$worker"
```

After the worker passes, apply sequentially to the rest of the cluster. Matching files
are left alone. The first failure stops the rollout. Earlier nodes keep their changes.

```bash
make storage-policy-apply CLUSTER="$cluster" NODE=all
make storage-policy-check CLUSTER="$cluster"
```

Repeat for `rke2-vtafarm-production` with its own worker. For `rke2-vtafarm-dev`, check
the cluster first, then use `NODE=rke2-vtafarm-dev-control-plane-primary-1` for the apply.
Always finish with a cluster-wide check. Schedule deferred updates through the
[package and kernel runbook](kernel-update.md).

Each changed node saves its previous files under `/var/backups/vtafarm-storage-policy/`.
A validation failure restores the previous pair. To undo the last successful change on
one node, use the same checkout and the full node name. Rollback refuses later edits.
A file that was originally absent will be removed. Check the result against the earlier
inventory. Restoring the previous state may intentionally reintroduce drift.

```bash
make storage-policy-rollback CLUSTER="$cluster" NODE="$worker"
make storage-policy-check CLUSTER="$cluster" NODE="$worker"
```
