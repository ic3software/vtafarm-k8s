# Testing the cluster

## Quick health check

```bash
make status
```

Shows nodes, etcd members, any non-Running pods, the Rancher deployment and certificates.

---

## Detailed verification

```bash
kubectl config use-context k3s-rancher

# 1. Three Ready nodes, all of them actual etcd members
kubectl get nodes -L node-role.kubernetes.io/etcd

# 2. etcd is healthy (run against any server)
ssh root@<server-1-public-ip> 'k3s kubectl get --raw "/healthz?verbose"' | grep etcd

# 3. The Hetzner CCM is up and nodes carry a providerID
kubectl -n kube-system get pods -l app.kubernetes.io/name=hcloud-cloud-controller-manager
kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.providerID}{"\n"}{end}'
# expect hcloud://<server-id>

# 4. Traefik runs as a DaemonSet, one pod per node
kubectl -n kube-system get ds traefik -o wide

# 5. Every load balancer service reports healthy targets
#    (Hetzner Console → Load Balancers → Targets)

# 6. Rancher has three replicas spread across nodes
kubectl -n cattle-system get pods -o wide -l app=rancher
```

---

## HA failover test — run this once, before you rely on the cluster

This test is the only way to find out whether the cluster is really highly available.

```bash
# choose a node that you are NOT connected to, and power it off
hcloud server poweroff k3s-rancher-server-3     # or use the Console
```

In another terminal:

```bash
watch kubectl get nodes
```

Expected behaviour:

| When | What happens |
| --- | --- |
| immediately | `kubectl` keeps working. The load balancer sends traffic to the other two servers |
| ~40s | the node goes `NotReady` |
| ~5 min | Kubernetes evicts its pods and schedules them on the other nodes |
| throughout | `https://rancher.yourdomain.com` stays available |

```bash
hcloud server poweron k3s-rancher-server-3
kubectl get nodes          # back to Ready within a minute or two
```

> **What happens if you stop a second node?** etcd loses its quorum, because 1 of 3 nodes is
> less than the required `(3/2)+1 = 2`. **The API server then stops answering.** This is
> correct etcd behaviour, not a bug. To survive two failures at the same time, you need five
> servers.

Restoring from a backup is a separate drill. See [backup-restore.md](backup-restore.md).

---

## Transit failover drill in Staging

Use the downstream Staging cluster with three healthy voters in each Vault. Verify the
[backups and unseal shares](vault-upgrade.md#before-you-start) and
[volume placement](vault.md#check-volume-placement) first. Pause other maintenance.

```bash
export CLUSTER=rke2-vtafarm-staging
export KUBECONFIG="$PWD/stacks/03-rke2-clusters/clusters/$CLUSTER/kubeconfig.yaml"
kubectl config current-context
make vault-check CLUSTER="$CLUSTER"
```

1. Identify the active Transit peer and record its UID. Request a normal eviction in
   `vault-transit` with that UID as a precondition. Respect the disruption budget.
   Leave the replacement sealed for this drill.
2. Confirm the two remaining peers have one leader, can decrypt a test ciphertext
   and are the only ready endpoints for the `vault-transit` Service. Expect
   `make vault-check` to fail while the third peer is sealed.
3. Only if all three farm voters are healthy, evict **one farm standby** using its UID.
   Verify a new UID, automatic unseal with `vault status` and a healthy standby
   connection. Farm pod readiness alone cannot confirm unseal.
4. [Unseal the replacement Transit peer](vault-upgrade.md#rolling-maintenance) with the
   original shares. Verify three healthy Transit voters and one leader, then require
   `make vault-check CLUSTER="$CLUSTER"` to pass.

On any unexpected fault, stop evictions and restore Transit health. This drill tests
a single pod failure. A host or Longhorn instance manager failure can affect several
volumes at once.

---

## Observability verification

After enabling stack 06:

```bash
make observability-status CLUSTER=rke2-vtafarm-production

export KUBECONFIG=$PWD/stacks/03-rke2-clusters/clusters/rke2-vtafarm-production/kubeconfig.yaml
kubectl -n monitoring port-forward svc/thanos-query 9090:9090
```

Open `http://localhost:9090/stores`; the Prometheus sidecar and Store Gateway endpoints should
be `UP`. In the expression browser, these VTA Farm recording rules should return one series per
labelled Pod after two scrape intervals:

```promql
vtafarm:pod_cpu_usage_cores:rate5m
vtafarm:pod_memory_working_set_bytes
vtafarm:pod_network_receive_bytes_per_second:rate5m
vtafarm:pod_network_transmit_bytes_per_second:rate5m
vtafarm:pod_persistent_volume_used_bytes
vtafarm:pod_persistent_volume_capacity_bytes
```

Each series must include `namespace`, `pod`, `label_session_id` and `label_app`. An empty result
is expected when no VTA Farm workload Pod with `session-id` exists yet.

To inspect scrape targets directly, stop the first port-forward and run:

```bash
kubectl -n monitoring port-forward svc/monitoring-prometheus 9090:9090
```

Open `http://localhost:9090/targets`; kubelet, cAdvisor, node-exporter and kube-state-metrics
should be `UP`. After the first two-hour Prometheus block closes, confirm the sidecar has uploaded
objects to the configured Thanos bucket and that the Store Gateway remains `UP` in Thanos Query.
