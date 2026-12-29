# Backup and Restore

> **A backup you have never restored is not a backup.** Section 7 is how you find out.

Four layers preserve state independently. The first three use the backup bucket; Thanos uses an
isolated object prefix and separate lifecycle, either in that bucket or a dedicated metrics bucket.

| Layer | Holds | Restores |
| --- | --- | --- |
| **etcd** | the management cluster's whole datastore, Rancher included | the whole cluster, to a point in time |
| **Rancher** | Rancher's own state: users, roles, cluster registrations | Rancher, onto any cluster |
| **Longhorn** | the farm's data, one backup per volume | one volume at a time |
| **Thanos** | immutable Prometheus metric blocks | queryable metric history after a Prometheus Volume or cluster loss |

Schedules and retention are set in `terraform.tfvars` and summarised in
[operations.md](operations.md).

---

## 1. Keep these outside the cluster

The bucket holds the OpenTofu state as well as the backups, so it already holds the k3s token.
What it cannot hold is the way in:

| | Lives in |
| --- | --- |
| the S3 access key and secret key | `.env` and `terraform.tfvars` |
| the Hetzner API token and your SSH key | `stacks/01-infra/terraform.tfvars`, `~/.ssh` |
| `vault-init-transit.json`, `vault-init-farm.json` | this checkout only, gitignored |
| this repository | GitHub |

Put the first three in a password manager. Without the S3 keys there are no backups at all;
without the Vault keys the restored Vault volumes are unreadable, and every VTA's master seed
with them.

> **The k3s token needs no separate copy.** `random_password.k3s_token` is in the OpenTofu state,
> and the state is in the bucket. Pull the state before you apply and the rebuilt cluster keeps
> its original token. `make token` prints it.

---

## 2. etcd — the whole management cluster

### Back up

Take one before anything risky: an upgrade, a CRD change, a bulk delete.

```bash
make snapshot                          # or: ./scripts/etcd-snapshot.sh save before-upgrade
make snapshots                         # everything that exists, local and S3
```

`make snapshot` prints the filename it ended up with — k3s appends the node name and a
timestamp — together with the `make restore` line that uses it. **Keep that filename.**

> **Nothing in `s3://`?** The cluster records every attempt, failures included — faster than
> `journalctl`, and it names the node:
>
> ```bash
> kubectl get etcdsnapshotfile -o json | jq -r '.items[] | select(.spec.s3)
>   | [.status.creationTime, .spec.nodeName, (.status.error.message // "OK")] | @tsv'
> ```
>
> `InvalidAccessKeyId` on the upload, or a bare `Access Denied` from the bucket test, both mean the
> node is holding a key that has been rotated away — one dead key reads two ways because HEAD has
> no response body to carry the real code. `NoSuchBucket` → wrong bucket or region, try
> `etcd_s3_bucket_lookup_type = "path"`. `no such host` → bad endpoint (no `https://` prefix, no
> bucket name in it).
>
> **Editing tfvars fixes nothing by itself.** `user_data` is under `ignore_changes` and cloud-init
> runs only on first boot, so `/etc/rancher/k3s/config.yaml` on a running node keeps whatever it
> was born with. Put the new pair in `/etc/rancher/k3s/config.yaml.d/10-etcd-s3-creds.yaml` and
> restart k3s one node at a time, waiting for Ready in between so etcd keeps quorum.

### Restore

All of it, to the moment of the snapshot. There is no per-namespace restore: for that, Longhorn
is the per-volume tool and the Rancher backup is the Rancher-scoped one.

The farm keeps running throughout. It has its own etcd, and its kubeconfig points straight at
its own API server rather than through Rancher.

```bash
make snapshots                                        # find the filename
make restore SNAPSHOT=<snapshot-file>                 # from S3
make restore SNAPSHOT=<snapshot-file> LOCAL=1         # from server-1's disk instead
```

> **A `.zip` snapshot cannot be restored as it is.** When k3s decompresses, it joins the
> snapshot directory onto a path that is already absolute, and dies on the doubled result —
> from S3 and from disk alike. `etcd-snapshot-compress` is off for that reason, but every
> snapshot taken before it was turned off is compressed. To use one: download it, unzip it,
> put the uncompressed file back in the bucket under the same prefix, and restore *that* name.
> `make snapshot` warns you when the file it just wrote is one of these.
>
> Turning compression off in `locals.tf` only reaches new servers — `user_data` is under
> `ignore_changes`. Existing nodes need `etcd-snapshot-compress: false` in a
> `/etc/rancher/k3s/config.yaml.d/` drop-in and a restart, one at a time.

It reads the node addresses out of the state, asks you to type the cluster name, and then does
the whole sequence: stop k3s everywhere, reset and restore on server-1, wipe `db/` on the others
so they rejoin as fresh members, and wait for the API server to answer. Add `--yes` to
`scripts/etcd-restore.sh` to skip the prompt when scripting it.

Rancher lives in etcd, so it comes back with it. Give it five minutes before worrying; then
`kubectl -n cattle-system logs -l app=rancher --tail=100`.

> **Doing it by hand instead**, one server at a time:
> `systemctl stop k3s` everywhere, then on server-1
> `k3s server --cluster-reset --etcd-s3 --cluster-reset-restore-path=<file>` — the endpoint,
> bucket, credentials and token are already in `/etc/rancher/k3s/config.yaml`, so pass only the
> **filename**, never a path. Wait for `Managed etcd cluster membership has been reset...`,
> Ctrl-C, `systemctl start k3s`. Then on the others,
> `rm -rf /var/lib/rancher/k3s/server/db/ && systemctl --no-block start k3s` — k3s is
> `Type=notify` and a rejoin routinely outruns systemd's 90s start timeout, so a blocking
> start reports failure on a join that is in fact working.
>
> **Same procedure, no snapshot, when etcd has lost quorum** (two of three servers down): stop
> k3s everywhere, run `k3s server --cluster-reset` on the most up-to-date survivor, then wipe
> `db/` on the others and start them.

---

## 3. Rancher — users, roles, cluster registrations

```bash
export KUBECONFIG=$PWD/stacks/01-infra/kubeconfig.yaml
```

### Back up

```bash
kubectl apply -f - <<'EOF'
apiVersion: resources.cattle.io/v1
kind: Backup
metadata:
  name: manual-backup
spec:
  resourceSetName: rancher-resource-set-full
EOF

kubectl wait --for=condition=Ready backup/manual-backup --timeout=5m
kubectl get backup manual-backup -o jsonpath='{.status.filename}{"\n"}'
```

> The tarball carries Rancher's secrets and tokens and is **not encrypted**: the `Backup` sets no
> `encryptionConfigSecretName`. Whoever holds the S3 keys holds Rancher.

### Restore

Rancher's controllers reconcile the objects the operator is about to write, so stand them down
first.

```bash
kubectl -n cattle-system scale deploy rancher --replicas=0

kubectl apply -f - <<EOF
apiVersion: resources.cattle.io/v1
kind: Restore
metadata:
  name: manual-restore
spec:
  backupFilename: <the filename from above>
  prune: true
EOF

kubectl wait --for=condition=Ready restore/manual-restore --timeout=15m
kubectl -n cattle-system scale deploy rancher --replicas=3
```

> **`prune` is on by default, and it deletes.** Anything in the resource set that the backup does
> not contain goes away — a downstream cluster registered after the backup included. Restore a
> recent backup, never last month's.

---

## 4. Longhorn — the farm's volumes

The farm's QEMU disks expose no SMART data. Stack 04 disables Longhorn's node disk health
monitoring. Volume health and the daily backup schedule remain independent.

### Tenant backup cleanup

In staging and production, the stack 05 API chart runs `/app/backup-cleanup` from the API
image at 04:00 UTC in `longhorn-system` with a dedicated ServiceAccount. Select a published
`vtafarm_api_version` containing the worker. Dev runs locally alongside placement, with
`LONGHORN_BACKUP_CLEANUP_*` settings in the API's `.env`. It defaults to dry run.

The worker compares the default target's daily BackupVolumes with all Longhorn volumes,
including detached ones. The daily job's 30-backup count is separate from the cleanup grace
period of 30 days. Only VTA and Full Stack PVCs in numbered tenant namespaces qualify.
The worker skips unmatched metadata, reused PVC names, and system resources such as Vault.

**Dry run is the default.** Its Role can only read Longhorn resources. A `mark` line describes
a candidate. No clock starts and no backup changes in this mode. To inspect a run with the
cluster's kubeconfig selected, set `CLEANUP_JOB` to a name from the Jobs list.

```bash
kubectl -n longhorn-system get cronjob longhorn-backup-cleanup
kubectl -n longhorn-system get jobs --sort-by=.metadata.creationTimestamp
kubectl -n longhorn-system logs "job/$CLEANUP_JOB"
```

Before enabling writes, review candidates and set the `vtafarm.io/backup-protected` annotation
on any BackupVolume to keep. Confirm the backup target prefix is exclusive to this cluster.
Setting `longhorn_backup_cleanup_dry_run = false` grants permission to mark and delete
BackupVolumes, including **all remote backups for each deleted volume**. The first write
records `vtafarm.io/orphaned-at` and the latest backup name. A new backup restarts the clock.
A returning volume or a protected claim clears the mark on the next writable scan. Expired
candidates are checked again before deletion, up to 10 per run. Marks persist while paused.

Set `longhorn_backup_cleanup_suspend = true` to pause new runs or
`longhorn_backup_cleanup_enabled = false` to remove cleanup and its RBAC. Keep
`longhorn_backup_enabled` enabled in stack 04 for daily backups. For older stack 05 roots,
copy the cleanup inputs in `variables.tf` and `main.tf` from the template before overriding
defaults. Preserve the root's module source path.

### Identify the volume

```bash
export KUBECONFIG=$PWD/stacks/03-rke2-clusters/clusters/<cluster>/kubeconfig.yaml

HOST=$(pnm vta info | sed $'s/\033\\[[0-9;]*m//g' |
  sed -n 's|.*URL:[[:space:]]*https://\([^ ]*\).*|\1|p')
read -r NS DEPLOY <<<"$(kubectl get ingress -A -o json |
  jq -r --arg h "$HOST" '.items[] | select(.spec.rules[]?.host == $h)
    | [.metadata.namespace, .metadata.name] | @tsv')"
PVC=$(kubectl -n "$NS" get deploy "$DEPLOY" \
  -o jsonpath='{.spec.template.spec.volumes[?(@.persistentVolumeClaim)].persistentVolumeClaim.claimName}')
OLD_PV=$(kubectl -n "$NS" get pvc "$PVC" -o jsonpath='{.spec.volumeName}')
OLD_VOLUME=$(kubectl get pv "$OLD_PV" -o jsonpath='{.spec.csi.volumeHandle}')

printf 'ns=%s deploy=%s pvc=%s old-pv=%s old-volume=%s\n' \
  "$NS" "$DEPLOY" "$PVC" "$OLD_PV" "$OLD_VOLUME"
kubectl -n longhorn-system get backuptargets.longhorn.io
```

### Back up

```bash
BACKUP_NAME="manual-${OLD_VOLUME}-$(date -u +%Y%m%d-%H%M%S)"

kubectl apply -f - <<EOF
apiVersion: longhorn.io/v1beta2
kind: Snapshot
metadata:
  name: ${BACKUP_NAME}
  namespace: longhorn-system
spec:
  volume: ${OLD_VOLUME}
  createSnapshot: true
EOF
kubectl -n longhorn-system wait --for=jsonpath='{.status.readyToUse}'=true \
  snapshot.longhorn.io/${BACKUP_NAME} --timeout=5m

kubectl apply -f - <<EOF
apiVersion: longhorn.io/v1beta2
kind: Backup
metadata:
  name: ${BACKUP_NAME}
  namespace: longhorn-system
  labels:
    backup-target: default
    backup-volume: ${OLD_VOLUME}
spec:
  snapshotName: ${BACKUP_NAME}
EOF
kubectl -n longhorn-system wait --for=jsonpath='{.status.state}'=Completed \
  backup.longhorn.io/${BACKUP_NAME} --timeout=15m

kubectl -n longhorn-system get backup.longhorn.io ${BACKUP_NAME} -o jsonpath='{.status.url}{"\n"}'
```

That last URL is what a restore is addressed by. **Keep it.**

### Restore

**Longhorn never rolls a volume back in place.** A restore grows a *new* volume from the backup,
and you move the claim onto it. Nothing is finished until the workload runs on the new volume.

**1.** Keep the old Longhorn volume as the rollback copy until the restored workload has passed
verification. These PVs come from the default `longhorn` class, which is `Delete`, so temporarily
change its reclaim policy to `Retain`.

```bash
kubectl patch pv "$OLD_PV" -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'
```

**2.** Detach the volume, and grow the restored one beside it. The spec is the old volume's, plus
`fromBackup`:

```bash
kubectl -n "$NS" scale deploy "$DEPLOY" --replicas=0

BACKUP_URL=$(kubectl -n longhorn-system get backup.longhorn.io "$BACKUP_NAME" \
  -o jsonpath='{.status.url}')
# Longhorn volume names are limited to 40 characters.
RESTORED_VOLUME="restore-${DEPLOY:0:12}-$(date -u +%Y%m%d-%H%M%S)"

kubectl apply -f - <<EOF
apiVersion: longhorn.io/v1beta2
kind: Volume
metadata:
  name: ${RESTORED_VOLUME}
  namespace: longhorn-system
spec:
  fromBackup: "${BACKUP_URL}"
  size: "$(kubectl -n longhorn-system get volume.longhorn.io ${OLD_VOLUME} -o jsonpath='{.spec.size}')"
  numberOfReplicas: 1
  dataEngine: v1
  accessMode: rwo
  frontend: blockdev
  backupTargetName: default
EOF

# Resolve the actual name by backup URL. This also finds volumes created with the old long name,
# which Longhorn silently shortened.
RESTORED_VOLUME=$(kubectl -n longhorn-system get volume.longhorn.io -o json |
  jq -er --arg url "$BACKUP_URL" '
    [.items[] | select(.spec.fromBackup == $url)]
    | sort_by(.metadata.creationTimestamp)
    | last
    | .metadata.name')

# watch it fill: restoreRequired false and state detached means it is ready to mount
kubectl -n longhorn-system get volume.longhorn.io "$RESTORED_VOLUME" \
  -o custom-columns=STATE:.status.state,RESTORE:.status.restoreRequired,ROBUST:.status.robustness
```

**3.** Free the claim, then give it to the restored volume. Completed setup and provision Job
pods still count as PVC users, so remove only terminal pods that reference this claim first. Do
not remove the `kubernetes.io/pvc-protection` finalizer by hand.

```bash
while IFS= read -r pod; do
  kubectl -n "$NS" delete pod "$pod"
done < <(
  kubectl -n "$NS" get pods -o json |
    jq -r --arg pvc "$PVC" '
      .items[]
      | select(.status.phase == "Succeeded" or .status.phase == "Failed")
      | select(any(.spec.volumes[]?; .persistentVolumeClaim.claimName == $pvc))
      | .metadata.name'
)

kubectl -n "$NS" delete pvc "$PVC" --wait=false
kubectl -n "$NS" wait --for=delete pvc/"$PVC" --timeout=2m
kubectl delete pv "$OLD_PV" --ignore-not-found
```

**4.** UI → Volume → `$RESTORED_VOLUME` → **Create PV/PVC**, with namespace `$NS` and PVC name
`$PVC` from above. The PVC name is the only identity that matters — the Deployment mounts it by
`claimName`, and on the farm it is derived from the session id (`vta-data-<id>`), so it has to be
the old one. The Longhorn volume's own name is read by nothing.

**5.** The UI creates a bare PVC; put the platform's label back on it:

```bash
kubectl -n "$NS" label pvc "$PVC" managed-by=vtafarm --overwrite
```

**6.** Bring the Deployment back and wait for its rollout:

```bash
kubectl -n "$NS" scale deploy "$DEPLOY" --replicas=1
kubectl -n "$NS" rollout status deploy/"$DEPLOY"
```

**7.** Only after step 6 is correct, permanently remove the old Longhorn volume. Resolve the
current PVC through its PV and refuse deletion unless it points to the restored volume:

```bash
CURRENT_PV=$(kubectl -n "$NS" get pvc "$PVC" -o jsonpath='{.spec.volumeName}')
CURRENT_VOLUME=$(kubectl get pv "$CURRENT_PV" -o jsonpath='{.spec.csi.volumeHandle}')

printf 'old=%s restored=%s current=%s\n' \
  "$OLD_VOLUME" "$RESTORED_VOLUME" "$CURRENT_VOLUME"

if [[ -z "$OLD_VOLUME" || -z "$RESTORED_VOLUME" || \
      "$OLD_VOLUME" == "$CURRENT_VOLUME" || "$RESTORED_VOLUME" != "$CURRENT_VOLUME" ]]; then
  echo 'Refusing to delete: the current PVC is not proven to use the restored volume.' >&2
else
  kubectl -n longhorn-system delete volume.longhorn.io "$OLD_VOLUME"
fi
```

Before step 7, undo by repeating steps 3–4 with the original volume and then deleting the
restored one. After step 7, the S3 backup is the way back.

---

## 5. Thanos — queryable metric history

Prometheus retains 30 days on its retained Volume. Independently, its Thanos sidecar closes and
uploads a block about every two hours. Thanos Store Gateway reads those blocks directly from its
configured bucket prefix; it never copies them back into Prometheus.

After losing a Prometheus Volume or rebuilding the Kubernetes cluster, recreate stack 06 with the
same bucket, endpoint, region and S3 credentials. The new Prometheus starts collecting fresh data,
while Thanos Query immediately exposes the surviving bucket history through Store Gateway. Expect
up to the current open Prometheus block—normally less than two hours—not to be in object storage.

Verify the recovery path periodically:

```bash
make observability-status CLUSTER=rke2-vtafarm-production

export KUBECONFIG=$PWD/stacks/03-rke2-clusters/clusters/rke2-vtafarm-production/kubeconfig.yaml
kubectl -n monitoring port-forward svc/thanos-query 9090:9090
```

Open `http://localhost:9090/stores` and confirm both Store Gateway replicas are `UP`. Query a
range older than the newest local Prometheus block, then verify that the configured bucket contains
block directories with `meta.json`, `index` and chunk objects.

The Thanos prefix is durable primary storage for historical metrics, not an off-provider backup.
Deleting or losing that prefix loses its history; Prometheus's local copy only covers its own
retention window and does not automatically repopulate a deleted bucket. Enable Hetzner's bucket
deletion protection and copy the bucket to another failure domain if metrics require disaster
recovery beyond Hetzner Object Storage. Do not apply an object lock that prevents the singleton
Compactor from deleting blocks after `thanos_retention`.

---

## 6. If everything is gone

The Hetzner project is deleted. All you have is the bucket, the keys from section 1, and this
repository.

```bash
# 1. .env with the bucket and the S3 keys, then pull the site's real values
make tfvars-pull

# 2. state comes back from the bucket - with the original k3s token inside it
make init

# 3. three new servers, already holding that token in their config.yaml
make apply

# 4. restore the newest snapshot (section 2). Rancher and the cluster
#    registrations come back with it.

# 5. rebuild the farm cluster's machines - it comes up EMPTY
make apply-rke2 CLUSTER=<cluster>

# 6. Longhorn returns pointed at the same backup target and lists every volume backup
make apply-vtafarm-platform CLUSTER=<cluster>

# 7. restore each volume and give it its PV/PVC (section 4)

# 8. unseal the transit Vault with the old Shamir keys; the farm Vault auto-unseals against it

# 9. the app - domain and did_hosting_* must be identical to before
make apply-vtafarm-app CLUSTER=<cluster>

# 10. recreate the tenant workloads, then point DNS at the new load balancer
```

> **Three gaps stand between this and a real recovery. Close them before you need them.**
>
> - **The farm cluster's etcd is backed up nowhere.** `spec.rkeConfig.etcd` is unset, so Rancher
>   keeps snapshots on the nodes only. Tenant namespaces are created by the API at runtime, not
>   by OpenTofu, so their Deployments, Services and PVCs exist in that etcd and nowhere else.
>   Longhorn returns the volumes' contents and nothing that says what to attach them to — which
>   is what makes step 10 manual.
> - **`04-vtafarm-platform` and `05-vtafarm-app` have never been pushed to `tfvars/`.** Run
>   `make tfvars-push`. One of those values, `did_hosting_private_key`, cannot be regenerated:
>   see [cluster-migration.md](cluster-migration.md) §2.
> - **`vault-init-*.json` exists only in your checkout.** Losing it makes step 8 impossible.

---

## 7. Drills

Back up → change something → restore → prove. Run each one once before you rely on the cluster.

Every drill is **two-sided**: something that existed *before* the backup must survive, and
something created *after* it must disappear. Prove only one half and you cannot tell a working
restore from one that wiped everything.

Let the cluster as it stands be the surviving half wherever it can. Then the only thing a drill
creates is the marker the restore itself deletes, and finishing leaves nothing to tidy up — no
drill users, no drill namespaces, nothing for the next person to wonder about.

| Drill | Proves | Down for | Way back |
| --- | --- | --- | --- |
| A — etcd | the whole management cluster | the UI and k3s `kubectl`, ~10 min | a newer snapshot |
| B — Rancher | Rancher's own state | the Rancher UI, ~5 min | the backup you just took |
| C — Longhorn | one volume's data | one workload | the original volume, kept |

Run them in that order. A proves the net that B and C fall back on, and an etcd snapshot nobody
has ever restored is a poor thing to be holding when a later drill goes wrong. Take a fresh
snapshot before B and C as well. Do not run `tofu apply` between a backup and the end of its
restore: state is in the bucket, not in the cluster, so rolling the cluster back would leave
OpenTofu believing in objects that no longer exist.

### Drill A — etcd

This is the one drill that has to create its surviving half. A timestamp written before the
snapshot proves the restore landed on that *moment*; objects that were already there only prove
they were not deleted. Step 6 removes it again.

**1.** The marker that must **survive**:

```bash
export KUBECONFIG=$PWD/stacks/01-infra/kubeconfig.yaml
kubectl create namespace restore-drill
kubectl -n restore-drill create configmap marker --from-literal=created="$(date -u +%FT%TZ)"
```

**2.** The snapshot under test — note the filename it prints:

```bash
make snapshot
```

**3.** The change that must **disappear**: Rancher UI → Cluster Management → Import Existing →
Generic, named `drill-cluster`. **Never run the registration command it prints** — the cluster
stays Pending and no machine is created. Do not use `make apply-rke2` for this: it builds real
servers and records them in the state, which a restore does not roll back.

**4.** Restore it:

```bash
make restore SNAPSHOT=<the filename step 2 printed>
```

**5.** Prove it:

```bash
kubectl -n restore-drill get configmap marker -o yaml   # back, original timestamp
kubectl get clusters.management.cattle.io               # drill-cluster gone
kubectl get nodes                                       # three Ready
```

**6.** Take the marker back out, and the cluster is as you found it:

```bash
kubectl delete namespace restore-drill
```

The farm cluster returns to Active in the Rancher UI a few minutes later, once its agent
reconnects. **Write down how long steps 4–5 took: that is your real Recovery Time Objective.**

### Drill B — Rancher

The users already in the cluster are the half that must survive, so this drill creates nothing for
that side. The one thing it does add, the restore takes away again.

**1.** Record who is there now. Every one of them must come back:

```bash
export KUBECONFIG=$PWD/stacks/01-infra/kubeconfig.yaml
kubectl get users.management.cattle.io -o custom-columns=NAME:.metadata.name,USER:.username
```

**2.** Take a Rancher backup (section 3) and note the filename.

**3.** Rancher UI → Users & Authentication → create user `drill-extra`. **Must disappear.**

**4.** Restore that backup (section 3).

**5.** Prove it — step 1's list, unchanged, without `drill-extra`:

```bash
kubectl get users.management.cattle.io -o custom-columns=NAME:.metadata.name,USER:.username
```

**6.** The restore removed the only thing the drill created, so all that is left is the pair of
CRs. The tarball stays in the bucket; delete it there if you want it gone.

```bash
kubectl delete restore/manual-restore backup/manual-backup
```

> **Expect to be signed out.** `prune` deletes what the backup does not contain, and that includes
> the token behind any Rancher session opened after step 2 — the one you are using included.

### Drill C — Longhorn

The VTA's ACL lives on its own 200Mi RWO PVC, and `pnm` reads and writes it against the running
service — so only the restore costs downtime. The entries already there are the surviving half:
`pnm acl list` authenticates as one of them, so the command answering at all proves that side.

**1.** Run the discovery block at the start of section 4 to set `HOST`, `NS`, `DEPLOY`, `PVC`,
`OLD_PV` and `OLD_VOLUME`. Prefer a `vta_only` tenant — one Deployment, one PVC. A full stack
shares the window with its VTC.

```bash
printf 'ns=%s deploy=%s pvc=%s old-pv=%s old-volume=%s\n' \
  "$NS" "$DEPLOY" "$PVC" "$OLD_PV" "$OLD_VOLUME"
```

**2.** Record the ACL. Every entry has to come back:

```bash
pnm acl list
```

**3.** Back that volume up — the two objects from section 4.

**4.** The entry that must **disappear**. `reader` with no `--contexts` grants nothing, and the DID
is hash-derived — nobody holds the key:

```bash
pnm acl create --role reader --label drill-extra \
  --did did:key:z6MkvVbgFfLtpVz6XqcB83ytE7TXcSueQ4YHPA6wUGvFfxo6

pnm acl list        # one more than step 2
```

**5.** Restore that backup onto the workload (section 4). The Deployment goes to 0 and back —
Longhorn will not move a RWO claim out from under a running pod.

**6.** Prove it:

```bash
kubectl -n "$NS" rollout status deploy/"$DEPLOY"
# step 2's list, without drill-extra
pnm acl list
```

**7.** The restored volume *is* the state the tenant should be on; swapping the original back
would carry `drill-extra` in with it. Run section 4 step 7 to delete the old Longhorn volume.
