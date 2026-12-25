#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
chart="$repo_root/modules/vtafarm-platform/charts/vault-pki"

farm="$(helm template vault-pki "$chart" --namespace vault --set trustBundle.enabled=true)"
transit="$(helm template vault-transit-pki "$chart" --namespace vault-transit --set name=vault-transit)"

grep -Fq "kind: Bundle" <<<"$farm"
grep -Fq "name: vtafarm-vault-trust-source" <<<"$farm"
grep -Fq "key: ca.crt" <<<"$farm"
grep -Fq "managed-by: vtafarm" <<<"$farm"
[[ "$(grep -c "rotationPolicy: Never" <<<"$farm")" -eq 1 ]]
[[ "$(grep -c "rotationPolicy: Always" <<<"$farm")" -eq 1 ]]

if grep -Fq "kind: Bundle" <<<"$transit"; then
  echo "transit PKI unexpectedly rendered a tenant trust bundle" >&2
  exit 1
fi

echo "PASS: farm Vault publishes its stable CA; transit Vault does not"

render_policy() {
  helm template vault-transit-pki "$chart" --namespace vault-transit \
    --set name=vault-transit --set networkPolicy.enabled=true \
    --set networkPolicy.allowFromNamespace=farm --set networkPolicy.allowRaftPeers="$1" \
    --show-only templates/networkpolicy.yaml
}
without_peers="$(render_policy false)"
raft="$(render_policy true)"
[[ "$without_peers" != *8201* && "$without_peers" != *"vtafarm.io/transit-storage"* ]]
grep -Fq 'kubernetes.io/metadata.name: farm' <<<"$raft"
grep -Fq 'vtafarm.io/transit-storage: raft' <<<"$raft"
[[ "$(grep -c 'port: 8200' <<<"$raft")" == 2 && "$(grep -c 'port: 8201' <<<"$raft")" == 1 ]]
echo "PASS: only same-namespace Transit Raft servers gain peer ingress"
