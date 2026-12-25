# Vault / Transit Upgrade

Upgrade order: **first transit, then vault**.
Each restarted Transit peer requires manual unseal. Two healthy voters in a three-peer
cluster can still serve farm auto-unseal after a leader election.

---

For stale revisions after node maintenance, go directly to
[reconcile farm pods](#reconcile-farm-pods-after-maintenance). Leave transit running.

## Before you start

From the repository root, select the downstream cluster in a dedicated shell. Replace
the example name and verify the context before making changes.

```bash
export CLUSTER=rke2-vtafarm-production
export KUBECONFIG="$PWD/stacks/03-rke2-clusters/clusters/$CLUSTER/kubeconfig.yaml"
kubectl config current-context
make maintenance-check CLUSTER="$CLUSTER"
```

- **Register the HashiCorp helm repo** (one-time per machine) — `helm dependency
  build` resolves the subchart through it, or it fails with `no repository
  definition`:

  ```bash
  helm repo add hashicorp https://helm.releases.hashicorp.com
  helm repo update
  ```

- **Have the original Transit unseal shares ready** for each restarted peer.
  Save and verify a separate Transit Raft snapshot using a CLI pointed at Transit.
- **Take a farm Raft snapshot** before upgrading or replacing pods. Use an authenticated
  Vault CLI pointed at the intended farm. Store the snapshot outside Git in protected storage.
  Verify it with `vault operator raft snapshot inspect` and keep the recovery keys available.

  ```bash
  vault operator raft list-peers
  vault operator raft autopilot state
  vault operator raft snapshot save "${BACKUP_DIR:?set a private backup directory}/pre.snap"
  vault operator raft snapshot inspect "$BACKUP_DIR/pre.snap"
  ```

---

## Step 1 — Stage the chart upgrade

Update `vault_chart_version` in the cluster configuration and review the plan. The
chart uses `OnDelete`, so the apply stages both releases without restarting the pods.

```bash
make plan-vtafarm-platform CLUSTER="$CLUSTER"
make apply-vtafarm-platform CLUSTER="$CLUSTER"
```

## Step 2 — Restart and unseal Transit peers

### Rolling maintenance

**One peer.** Schedule Transit downtime and keep the farm running. The zero disruption
budget blocks voluntary eviction. After the planned restart, unseal the peer and verify
leadership and decryption before restarting any farm pod.

**Multiple peers.** Check [volume placement](vault.md#check-volume-placement), healthy
voters and disruption budgets before draining. Restart one standby at a time. Allow time
for reattachment and rebuilding. Step down the leader and confirm a new leader before
restarting the former leader last. Never force a blocked drain.

For each replacement, set `PEER` to the restarted pod name. Run the interactive unseal
command with a different original share each time until the threshold is met.

```bash
kubectl -n vault-transit get pods -o wide
kubectl -n vault-transit exec -it "${PEER:?select the restarted Transit pod}" -- vault operator unseal
kubectl -n vault-transit exec "$PEER" -- vault status
```

Verify the peer is unsealed and on the target revision. With an authenticated Transit CLI,
check `vault operator raft list-peers` and `vault operator raft autopilot state` for healthy
voters and one leader before moving on. Pending revisions can fail `make vault-check`
during the rollout. Require it to pass in step 4.

## Step 3 — Upgrade the farm

The same apply staged both releases. Keep `OnDelete` so the operator can choose the order.
For an HA version upgrade follow the
[Vault upgrade procedure](https://developer.hashicorp.com/vault/docs/deploy/kubernetes/helm/run#upgrading-vault)
for the installed version and storage backend. Upgrade one standby at a time. Check unseal
and Raft health after each change. Handle the active server last. With a single replica,
schedule downtime for the restart.

## Step 4 — Verify

```bash
make vault-check CLUSTER="$CLUSTER"
```

The check reads the farm StatefulSet, its pods and Vault health endpoints through the
Kubernetes API. It needs `get` on `pods/proxy` in the farm namespace. It fails on missing
data, an incomplete rollout, an unhealthy standby connection, a sealed or uninitialized
server, or an active count other than one. A Ready pod can still be sealed because the
farm readiness probe accepts HTTP 204 for sealed and uninitialized servers.

The check reads the Transit StatefulSet, pods and EndpointSlices. It requires the chart's
local `vault status` readiness probe, the target revision and a matching ready endpoint per
server on port 8200. Raft requires one host per voter and one active server. Use
`vault operator raft list-peers` to verify voting membership separately. These checks
do not perform an unseal operation.

## Reconcile farm pods after maintenance

Use this procedure for a three-voter farm when only temporary scheduling overrides
differ. No chart change or transit restart is needed. Select the cluster and take the
[pre-maintenance snapshot](#before-you-start). Check the Vault CLI target separately
from the Kubernetes context. Stop if transit is sealed, the snapshot cannot be verified,
or Raft lacks three healthy voters and one leader.

1. Run `make vault-check CLUSTER="$CLUSTER"`. Proceed only for revision differences.
   Inspect the target and each stale ControllerRevision. Confirm the desired template has
   no temporary hostname pin or maintenance toleration. Investigate any other difference.
2. Confirm the PVCs are bound, the Longhorn volumes are healthy, and the disruption
   budget allows one eviction. Pause other maintenance. Choose **one stale standby**.
   Verify the role again just before eviction. Leave an up-to-date active server alone.
3. Request a normal eviction for that pod, keeping its PVC and Raft membership. The UID
   precondition protects a replacement with the same name. If the budget blocks eviction,
   stop and investigate. Never bypass it with a forced deletion.

   ```bash
   kubectl -n vault get pdb,pvc
   pod='REPLACE_WITH_VERIFIED_STALE_STANDBY'
   target=$(kubectl -n vault get sts vault -o jsonpath='{.status.updateRevision}')
   pod_uid=$(kubectl -n vault get pod "$pod" -o json |
     jq -er --arg target "${target:?missing target revision}" '
       select(.metadata.deletionTimestamp == null and
         .metadata.labels["vault-active"] == "false" and
         .metadata.labels["vault-sealed"] == "false" and
         .metadata.labels["controller-revision-hash"] != null and
         .metadata.labels["controller-revision-hash"] != $target) | .metadata.uid')
   jq -n --arg name "$pod" --arg uid "${pod_uid:?missing pod UID}" \
     '{apiVersion:"policy/v1",kind:"Eviction",metadata:{name:$name,namespace:"vault"},
       deleteOptions:{preconditions:{uid:$uid}}}' |
     kubectl create --raw "/api/v1/namespaces/vault/pods/$pod/eviction" -f -
   ```

4. Wait for a **new UID** on the same pod name. Run `make vault-check CLUSTER="$CLUSTER"`
   again. Require the replacement to be Ready, unsealed and on the target revision.
   Check `vault operator raft list-peers` and `vault operator raft autopilot state` for
   three healthy voters and replication catch-up. A remaining stale standby can still
   cause the revision check to fail. Stop on any other failure or unexpected role change.
5. Repeat from step 2 for the next stale standby. Finish only when `make maintenance-check
   CLUSTER="$CLUSTER"` passes and `KubeStatefulSetUpdateNotRolledOut` clears in Prometheus.

## Node drain / full-cluster RKE2 upgrade

Take the snapshot and check transit recovery access before starting the upgrade in
Rancher. Drain one node at a time. Inspect the live `kubectl -n vault get pdb` budget
and wait for the farm to recover before moving on. A single-replica farm needs a separate
outage plan. If Transit restarts, [unseal the affected peer](#rolling-maintenance)
and verify quorum before draining another node.

After restoring the scheduling settings, run `make maintenance-check CLUSTER="$CLUSTER"`.
With `OnDelete`, removing a temporary pin only updates the template. Existing pods can
still carry the old revision. Follow the reconciliation procedure above for the farm.

---

## Restore from snapshot

Roll the farm's **data** back to the `pre.snap`. The
snapshot holds Vault's logical data (KV seeds, policies, auth) — **not** the binary
or cluster state. It **overwrites everything**, so anything written after the
snapshot is lost. Restore into a **running, unsealed** farm Vault with a root token:

```bash
kubectl cp "${BACKUP_DIR:?set the backup directory}/pre.snap" vault/vault-0:/tmp/pre.snap
kubectl exec -n vault vault-0 -- sh -c \
  'VAULT_TOKEN=<root-token> vault operator raft snapshot restore /tmp/pre.snap'
```
