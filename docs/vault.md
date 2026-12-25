# Vault Runbook

Two Vaults run on every downstream RKE2 cluster, installed by stack 04.

| | farm Vault | transit Vault |
| --- | --- | --- |
| namespace | `vault` | `vault-transit` |
| release | `vault` | `vault-transit` |
| topology | Raft, 1 peer in Dev or 3 by default | Raft, 1 peer in Dev or 3 by default |
| holds | every VTA's master seed | one `autounseal` key, no tenant data |
| unseals | automatically, against transit | **by hand**, Shamir keys |
| reachable at | `https://vault.vault.svc:8200` | `https://vault-transit.vault-transit.svc:8200` |

Each Transit server needs manual unseal. With three healthy Raft voters, one can restart
without blocking farm auto-unseal after leader election. Use `transit_replicas`
to [scale Transit](#scaling-the-peers) independently of `vault_replicas`.
The first-install steps below apply only to empty clusters.

> An in-cluster transit Vault does **not** protect against a full compromise of a running
> cluster — the token that unwraps the farm's root key lives in that same cluster. It protects
> data at rest and removes the manual unseal on every pod restart. Switching to a cloud KMS requires
> a seal migration with access to both seals.

---

## Why init and unseal are not in OpenTofu

`vault operator init` returns the recovery keys and the initial root token. Anything OpenTofu
learns, OpenTofu writes to state — and state here is a local file that already holds enough.
Those two steps therefore stay manual, and everything downstream of them is a script.

That splits the work cleanly:

- **OpenTofu owns the declarative layer** — namespaces, cert-manager, trust-manager, Longhorn,
  the TLS certificate chain, both Vault releases, and the NetworkPolicy.
- **You own the keys** — `vault operator init` and `vault operator unseal`.
- **`scripts/vault-bootstrap.sh` owns the configuration** — mounts, auth methods, policies, and
  the credentials it writes straight into Kubernetes Secrets rather than printing.

---

## Vault storage

Both Vaults use `storage_class = "longhorn"`. Each Raft peer has its own PVC.
Adjusting copies per volume leaves the default class and `longhorn-retain` unchanged.

| Setting | Dev | Staging and production |
| --- | ---: | ---: |
| `longhorn_replica_count` | 1 | 1 |
| `vault_replicas` | 1 | 3 |
| `vault_longhorn_replica_count` | 1 | 2 |
| `transit_replicas` | 1 | 3 |
| `transit_longhorn_replica_count` | 1 | 2 |

The Raft counts control servers. Each optional per-Vault Longhorn count (1 through 5)
sets the desired copies of **each attached data volume**. Omit a count to leave those
volumes alone. Removing a count later stops management without reverting previous changes.
The shared class uses `Delete`. Never delete a PVC to change its replica count.

New PVCs use the [StorageClass defaults](https://longhorn.io/docs/1.12.1/references/storage-class-parameters/).
After attachment, Stack 04 [adjusts the selected volumes](#manage-longhorn-copies).
Allow one eligible Longhorn node per copy and enough space to rebuild.

---

## First install

Stack 04 must already be applied for the cluster (`make apply-vtafarm-platform CLUSTER=<name>`). Point
`kubectl` at that cluster first:

```bash
export KUBECONFIG=$PWD/stacks/03-rke2-clusters/clusters/<name>/kubeconfig.yaml
```

### 1. The pods are sealed, and that is correct

```bash
make vault-status CLUSTER=<name>
```

Transit pods are `Running` but `0/1` — sealed Vaults report not ready. The farm pods sit in
`CreateContainerConfigError`, waiting for a secret that step 3 creates. Neither is a failure.

### 2. Initialize and unseal the transit Vault

It has no auto-unseal — it is what provides auto-unseal — so this is real Shamir key handling:

```bash
kubectl exec -n vault-transit vault-transit-0 -- \
  vault operator init -key-shares=5 -key-threshold=3 -format=json > vault-init-transit.json
```

> ⚠️ That file holds five unseal keys and the root token. Move it into a password manager and
> delete the local copy. It is gitignored; that is not the same as safe. Without it you cannot
> unseal this Vault again, and without this Vault the farm cannot unseal either.

Unseal with three of the five keys:

```bash
kubectl exec -it -n vault-transit vault-transit-0 -- vault operator unseal   # ×3, one key each
```

After peer 0 becomes active, allow each remaining peer to join over TLS. Repeat only
the unseal step on each `vault-transit-N` with the same shares. Initialize only
peer 0. Check all voters with `vault operator raft list-peers` before bootstrapping.
Each restarted Transit pod requires the same manual unseal.

### 3. Bootstrap transit, then restart the farm

```bash
export VAULT_TOKEN=        # root token from vault-init-transit.json
make vault-bootstrap CLUSTER=<name> TARGET=transit
```

This enables the transit engine, creates the `autounseal` key, mints an orphan periodic token
and stores it as the `vault-transit-token` secret in the `vault` namespace. The farm pods were
waiting for exactly that:

```bash
kubectl -n vault rollout restart statefulset/vault
```

### 4. Initialize the farm Vault

With auto-unseal in place this returns **recovery** keys rather than unseal keys, and the peers
unseal themselves:

```bash
kubectl exec -n vault vault-0 -- vault operator init -format=json > vault-init-farm.json
```

> ⚠️ Same handling as before: password manager, then delete the local copy. Recovery keys are
> what let you regenerate a root token later.

Peers auto-join through the `retry_join` stanzas — no manual `vault operator raft join`. All
three pods should reach `1/1`:

```bash
kubectl -n vault get pods
kubectl exec -n vault vault-0 -- env VAULT_TOKEN=<root> vault operator raft list-peers
```

### 5. Bootstrap the farm Vault

```bash
export VAULT_TOKEN=        # root token from vault-init-farm.json
make vault-bootstrap CLUSTER=<name> TARGET=farm
```

This enables the audit device, KV v2 at `secret/`, the Kubernetes auth method, AppRole, and
writes the `vtafarm-api-admin` policy plus the API's role. The resulting credentials go into
the `vtafarm-api-vault` secret in the `default` namespace — `role_id` is printed, `secret_id`
is not. Point the API at `VAULT_ADDR=https://vault.vault.svc:8200`.

Set `API_SECRET_NS` if vtafarm-api runs somewhere other than `default`.

### The audit trail lives on stdout

Vault refuses every request once an audit device cannot write, so a PersistentVolume for the
audit log is a liability: it fills, and Vault stops. The device therefore writes to the pods'
stdout, and kubelet's container-log rotation bounds and prunes it — the default 10Mi across
5 files per container.

```bash
kubectl -n vault logs vault-0 | grep '"type":"request"'
```

Only the active peer serves requests, so that is where the trail accumulates. The window is
finite by design; ship the logs off-cluster if you ever need to retain them longer.

---

## The isolation model

One Vault serves every tenant. Separation is enforced by Vault, not by running one Vault per
user:

- **one policy and one Kubernetes-auth role per user namespace** — `vta-user-<userID>`
- **one seed path per session** — `secret/data/vta/user-<userID>/session-<sessionID>/master-seed`

```hcl
# policy vta-user-abc123, created at runtime by vtafarm-api
path "secret/data/vta/user-abc123/*"     { capabilities = ["read","create","update","delete"] }
path "secret/metadata/vta/user-abc123/*" { capabilities = ["read","delete"] }
```

Vault object count is therefore O(users), not O(sessions). Each tenant pod authenticates with
its ServiceAccount JWT; the role binds `bound_service_account_namespaces` to that tenant's
namespace alone.

`vault-bootstrap.sh farm` only grants vtafarm-api the *ability* to provision tenants. The API
creates the per-user policy and role at runtime, and `vta setup` writes the seed.

> The `vtafarm-api-admin` policy deliberately has **no read capability** on any seed path. The
> API provisions and tears down access; it never reads a tenant's secret. Every component's
> metadata prefix grants `list` as well as `delete`: Vault KV v2 metadata deletion is not
> recursive, so teardown lists the tree and deletes every exact leaf, including keys added by
> future component versions. When `EnsureUserAccess` grows a new KV prefix, both grants have to
> be added to the API policy in `scripts/vault-bootstrap.sh` as well — the components hold the
> per-user token while the API
> holds the AppRole, so a prefix added to one and not the other leaves secrets nobody can delete.

---

## Day-2

### Reaching the UI

Both Vaults serve their UI on the same HTTPS listener, and neither Service is exposed outside
the cluster. Use a port-forward:

```bash
kubectl port-forward -n vault svc/vault-ui 8200:8200
# https://127.0.0.1:8200/ui/
```

The certificate is signed by the internal CA, so the browser warns. Import the CA to silence it:

```bash
kubectl get secret -n vault vault-tls -o jsonpath='{.data.ca\.crt}' | base64 -d > vault-ca.crt
```

Log in with a token. Do not use the root token for routine work, and never publish a secrets
store's UI through an ingress or LoadBalancer.

### Vault CA distribution

Every cluster creates its own self-signed farm Vault CA. Dev, staging and production therefore
have different fingerprints. Each public certificate is kept as the git-ignored
`stacks/04-vtafarm-platform/clusters/<cluster>/vault-ca.crt`; private keys remain only in each
cluster's `Secret/vault-ca`. The local file is an input to stack 04, not a credential or a Git
artifact.

Stack 04 copies the pinned certificate to public `ConfigMap/vtafarm-vault-trust-source` in the
`cert-manager` namespace. The `vtafarm-vault-ca` Bundle writes it as
`ConfigMap/vtafarm-vault-ca`, key `ca.crt`, into every namespace labelled
`managed-by=vtafarm`. New tenant namespaces already carry that label, so distribution is
automatic. trust-manager has no permission to read the Vault CA Secret or its private key.
Mediator setup Jobs and Deployments mount this ConfigMap and set `VAULT_CACERT` to the mounted
`ca.crt`. Their persisted Vault URL contains neither `insecure=1` nor a version-specific
`ca_cert` query parameter, so the same configuration works with both the pre-hardening 0.52
image and 0.54 or later.

Inspect the public CA for one environment without reading its private key:

```bash
kubectl --context <cluster> -n vault get secret vault-ca \
  -o jsonpath='{.data.tls\.crt}' | base64 -d | \
  openssl x509 -noout -subject -issuer -dates -fingerprint -sha256
```

There is no routine download step after this local input exists. Export it once after the
cluster's CA is created, or again before a planned root-key rollover to verify that it still
matches:

```bash
kubectl --context <cluster> -n vault get secret vault-ca \
  -o jsonpath='{.data.tls\.crt}' | base64 -d > \
  stacks/04-vtafarm-platform/clusters/<cluster>/vault-ca.crt
```

For a new cluster, run stack 04 once to create the CA, export this file, then run stack 04 a
second time to create the source ConfigMap and Bundle.

Before changing the CA issuer, append the new public root to that cluster's local PEM file:

```text
-----BEGIN CERTIFICATE-----
OLD ROOT
-----END CERTIFICATE-----
-----BEGIN CERTIFICATE-----
NEW ROOT
-----END CERTIFICATE-----
```

Apply stack 04 and verify every target contains both roots before issuing the Vault server
certificate from the new CA. After Vault and all clients use the new root, remove OLD from the
local PEM, apply again, and verify the Bundle. Repeat this independently for each cluster;
never reuse one environment's CA bundle in another.

### Rotating the API credentials

Re-running the farm bootstrap issues a fresh `secret_id` and updates the secret in place:

```bash
make vault-bootstrap CLUSTER=<name> TARGET=farm
```

Use `SKIP_SECRET_ID=1` to update the policy or role without rotating the credential.

### Manage Longhorn copies

Stack 04 runs `scripts/vault-volume-replicas.sh` when you enable a
[volume override](#vault-storage) or change its targets, including scale-up.
It uses Bash, kubectl, jq and the downstream kubeconfig. The operator needs read
access to workloads, PVCs, PVs, Longhorn nodes, volumes and replicas, plus permission
to patch Longhorn volumes.

The script verifies ownership and CSI bindings, then updates `spec.numberOfReplicas`
on matching volumes one at a time. It skips retained claims outside the peer range
and waits for healthy copies on distinct nodes. Longhorn may [keep extra copies](https://longhorn.io/docs/1.12.1/concepts/)
after a reduction. If the apply stops, earlier changes remain. Fix the problem and
repeat the apply.

After a manual volume replacement or drift, [check placement](#check-volume-placement)
first. To rerun the helper with unchanged targets, replace its OpenTofu execution
record. Confirm the cluster and review the plan before applying.

```bash
export PLATFORM="$PWD/stacks/04-vtafarm-platform/clusters/${CLUSTER:?set CLUSTER}"
tofu -chdir="$PLATFORM" plan -replace='module.platform.terraform_data.vault_volume_replicas[0]'
tofu -chdir="$PLATFORM" apply -replace='module.platform.terraform_data.vault_volume_replicas[0]'
```

### Check volume placement

After installation, scaling or a rebuild, map each Transit pod to its data volume and
healthy Longhorn replica nodes. Repeat for the farm using `vault` as the namespace
and StatefulSet name. These commands assume the default namespaces and Longhorn PV names.

```bash
kubectl config current-context
kubectl -n vault-transit get pods -o wide
kubectl -n vault-transit get pvc -o custom-columns=CLAIM:.metadata.name,PV:.spec.volumeName,CLASS:.spec.storageClassName
kubectl -n longhorn-system get volumes.longhorn.io -o custom-columns=PV:.metadata.name,ENGINE:.status.currentNodeID,HEALTH:.status.robustness
kubectl -n longhorn-system get replicas.longhorn.io -o json | jq -r '
  .items[] | select(.metadata.deletionTimestamp == null and .spec.active != false and
    (.spec.healthyAt // "") != "" and (.spec.failedAt // "") == "" and
    .status.currentState == "running") | [.spec.volumeName, .spec.nodeID] | @tsv' | sort
```

Match each `vault-transit-N` to `data-vault-transit-N` and its PV. Check the copy
count and distinct hosts per volume. In a three-voter cluster, stop if one host failure
could disable two voters. For example, a host might run one peer and store another
peer’s only copy. Check pod and volume placement before a node failure drill.

### Backups

The etcd snapshots in stack 01 cover the **management** cluster. They do not contain this Vault
— it lives on a downstream cluster with its own etcd. Snapshot Raft separately:

```bash
kubectl exec -n vault vault-0 -- env VAULT_TOKEN=<root> \
  vault operator raft snapshot save /tmp/vault.snap
kubectl cp vault/vault-0:/tmp/vault.snap ./vault.snap
```

A snapshot is useless without the recovery keys, and the farm's snapshot is useless without a
transit Vault holding the same `autounseal` key. Keep both key sets outside the cluster.

### Upgrading the chart

Bump `vault_chart_version` in the cluster's `terraform.tfvars`, read the upstream changelog,
then `make apply-vtafarm-platform CLUSTER=<name>`. The apply only stages it: the chart defaults to
`updateStrategyType: OnDelete`, so nothing restarts until the pods are deleted by hand. Restart
and unseal one Transit peer at a time. Verify Transit health before restarting the farm.
Follow the [upgrade procedure](vault-upgrade.md).

### Scaling the peers

`vault_replicas` and `transit_replicas` control separate Raft clusters. Each supports
1, 3, 5 or 7 peers. Hard anti-affinity needs a host per peer within each cluster.

A single peer has no failover. To expand Transit from one peer to three, first
confirm three schedulable hosts. Set `transit_replicas = 3`
and run the normal Stack 04 plan and apply. Keep the existing StorageClass parameters.
Unseal each new peer with the original shares. Never run `vault operator init` again.
With an authenticated CLI pointed at Transit, check `vault operator raft list-peers`
for three voters and one leader. Verify [volume placement](#check-volume-placement).
The original peer keeps its old join list until its next
[planned restart](vault-upgrade.md#rolling-maintenance).

Scaling down requires [Raft peer removal](https://developer.hashicorp.com/vault/docs/concepts/integrated-storage)
and a coordinated StatefulSet reduction before applying a smaller count. Review retained
claims before reusing an ordinal. Reattaching stale Raft data can prevent a clean join.

---

## When something is stuck

| Symptom | Cause |
| --- | --- |
| farm pods in `CreateContainerConfigError` | the `vault-transit-token` secret does not exist yet — run the transit bootstrap, then `rollout restart statefulset/vault` |
| pods `Running` but `0/1` forever | the Vault is sealed. The transit one needs manual unsealing; the farm one means auto-unseal is failing — check the transit Vault is unsealed and reachable |
| pods stuck `ContainerCreating` | the `vault-tls` secret is missing. `kubectl -n vault get certificate` and check cert-manager is up |
| farm peers `Pending` | more `vault_replicas` than schedulable nodes; the anti-affinity rule is hard |
| PVCs `Pending` | Check Longhorn capacity, eligible nodes and [copies per volume](#vault-storage) |
| `tofu apply` hangs on a Vault release | `wait` was set to true somewhere — a sealed Vault never reports ready, so the apply cannot succeed |
