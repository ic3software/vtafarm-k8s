# Vault / Transit Upgrade

Upgrade order: **first transit, then vault**.
Transit comes back **sealed** after a restart and must be **unsealed manually**;
the farm Vault then **auto-unseals** from it (no manual step).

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

- **Have the transit unseal keys ready** — 3 of 5, from `transit-init.json`. You
  WILL need them in Step 2.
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

## Step 1 — Upgrade transit (restarts the transit pod)

Bump `vault_chart_version` in the cluster's `terraform.tfvars`, then:

```bash
make apply-vtafarm-platform CLUSTER="$CLUSTER"

# The chart's StatefulSet defaults to updateStrategyType: OnDelete, so the apply
# only stages the change — it does NOT restart the pod. Delete it to apply; the
# StatefulSet recreates it on the new spec:
kubectl delete pod vault-transit-0 -n vault-transit
kubectl get   pod vault-transit-0 -n vault-transit -w   # wait until Running
```

The pod restarts and comes back **sealed**:

```bash
kubectl exec -n vault-transit vault-transit-0 -- vault status   # Sealed=true
```

---

## Step 2 — Manually unseal transit

Run `vault operator unseal` three times, once per key:

```bash
kubectl exec -n vault-transit vault-transit-0 -- vault operator unseal <key-1>
kubectl exec -n vault-transit vault-transit-0 -- vault operator unseal <key-2>
kubectl exec -n vault-transit vault-transit-0 -- vault operator unseal <key-3>
kubectl exec -n vault-transit vault-transit-0 -- vault status   # Sealed=false
```

Do not continue until transit shows `Sealed=false` — the farm can only auto-unseal
while transit is up and unsealed.

---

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

Transit accepts connections from the farm namespace only. The check reads the transit
pod and lists EndpointSlices. It verifies that the pod uses the chart's local
`vault status` readiness probe and that the same pod is a ready service endpoint on
port 8200. A changed probe requires review. These checks do not test the network path
from a farm pod or perform an unseal operation.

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
outage plan. If transit restarts, unseal it as in step 2 before expecting farm auto-unseal.

After restoring the scheduling settings, run `make maintenance-check CLUSTER="$CLUSTER"`.
With `OnDelete`, removing a temporary pin only updates the template. Existing pods can
still carry the old revision. Follow the reconciliation procedure above for the farm.

### Optional — keep transit on an upgraded node

Moving transit requires a manual unseal. Schedule this separately from farm pod
replacement so that every farm restart has an available unseal source.

Start the Rancher upgrade (concurrency 1) and wait for the **first** node to finish —
that Rancher-upgraded node is your **anchor**. (It must be Rancher-upgraded: Rancher
tracks "done" by a node label, not the version, so a hand-upgraded node gets
re-drained.) Pin transit to the anchor and unseal it once:

```bash
kubectl -n vault-transit patch statefulset vault-transit --type=merge \
  -p '{"spec":{"template":{"spec":{"nodeSelector":{"kubernetes.io/hostname":"<anchor>"}}}}}'
kubectl delete pod vault-transit-0 -n vault-transit
kubectl exec -n vault-transit vault-transit-0 -- vault operator unseal <key-1>
kubectl exec -n vault-transit vault-transit-0 -- vault operator unseal <key-2>
kubectl exec -n vault-transit vault-transit-0 -- vault operator unseal <key-3>
```

Let Rancher finish one node at a time, checking farm health between drains. When the
whole upgrade is done, remove the transit pin and repeat the maintenance check. The
transit pod retains its previous revision until its next planned restart.

```bash
kubectl -n vault-transit patch statefulset vault-transit --type=json \
  -p '[{"op":"remove","path":"/spec/template/spec/nodeSelector"}]'
```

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
