#!/usr/bin/env bash
# Read-only checks against the kubeconfig selected by the calling Make target.
set -euo pipefail
: "${KUBECONFIG:?set KUBECONFIG to the cluster being checked}"
VAULT_NS="${VAULT_NS:-vault}"
TRANSIT_NS="${TRANSIT_NS:-vault-transit}"
failed=0

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  failed=1
}

check_nodes() {
  local nodes
  nodes="$(kubectl get nodes --request-timeout=20s -o json | jq -ce '
    [.items[] | {name:.metadata.name, kernel:.status.nodeInfo.kernelVersion,
      ready:any(.status.conditions[]; .type == "Ready" and .status == "True"),
      cordoned:(.spec.unschedulable // false)}]')"
  printf 'NODE\tKERNEL\tREADY\tCORDONED\n'
  jq -r '.[] | [.name,.kernel,.ready,.cordoned] | @tsv' <<<"$nodes"
  jq -e 'length > 0 and all(.[]; .ready and (.cordoned | not))' <<<"$nodes" >/dev/null ||
    fail "expected Ready, schedulable nodes"
  jq -e 'all(.[]; .kernel | length > 0) and (map(.kernel) | unique | length) == 1' <<<"$nodes" >/dev/null ||
    fail "running kernels differ or are unknown; check installed kernels and pending reboots"
}

check_vault() {
  local sts pods uid target desired pod ready revision health role sealed active=0
  sts="$(kubectl -n "$VAULT_NS" get statefulset vault --request-timeout=20s -o json)"
  uid="$(jq -er '.metadata.uid | select(length > 0)' <<<"$sts")"
  target="$(jq -er '.status.updateRevision | select(length > 0)' <<<"$sts")"
  desired="$(jq -er '.spec.replicas | select(. > 0)' <<<"$sts")"
  jq -r '"Vault target=\(.status.updateRevision) desired=\(.spec.replicas) ready=\(.status.readyReplicas // 0) updated=\(.status.updatedReplicas // 0)"' <<<"$sts"
  jq -e '.status.observedGeneration == .metadata.generation and
    .status.readyReplicas == .spec.replicas and .status.updatedReplicas == .spec.replicas' <<<"$sts" >/dev/null ||
    fail "Vault StatefulSet has not converged"

  pods="$(kubectl -n "$VAULT_NS" get pods --request-timeout=20s -o json | jq -ce --arg uid "$uid" '
    [.items[] | select(any(.metadata.ownerReferences[]?; .controller and .uid == $uid)) |
      [.metadata.name, (.metadata.deletionTimestamp == null and
        any(.status.conditions[]?; .type == "Ready" and .status == "True")),
       (.metadata.labels["controller-revision-hash"] // "unknown")]]')"
  [[ "$(jq length <<<"$pods")" == "$desired" ]] || fail "expected $desired Vault pods"

  # The farm readiness probe accepts sealed and uninitialized servers (HTTP 204).
  printf 'POD\tREADY\tREVISION\tROLE\tSEALED\n'
  while IFS=$'\t' read -r pod ready revision; do
    [[ -n "$pod" ]] || continue
    [[ "$ready" == true ]] || fail "$pod is terminating or not Ready"
    [[ "$revision" == "$target" ]] || fail "$pod revision $revision differs from $target"
    role=unknown
    sealed=unknown
    if health="$(kubectl get --request-timeout=20s --raw \
      "/api/v1/namespaces/$VAULT_NS/pods/https:$pod:8200/proxy/v1/sys/health?standbyok=true&sealedcode=200&uninitcode=200" |
      jq -ce 'select(. | type == "object")')"; then
      sealed="$(jq -r '.sealed' <<<"$health")"
      role="$(jq -r 'if .standby == false then "active" elif .standby == true then "standby" else "unknown" end' <<<"$health")"
      if [[ "$role" == active ]]; then active=$((active + 1)); fi
      jq -e '.initialized == true and .sealed == false and
        (.standby == false or (.standby == true and .ha_connection_healthy == true))' <<<"$health" >/dev/null ||
        fail "$pod is uninitialized, sealed or has unhealthy HA status"
    else
      fail "cannot verify $pod health"
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$pod" "$ready" "$revision" "$role" "$sealed"
  done <<<"$(jq -r '.[] | @tsv' <<<"$pods")"
  [[ "$active" == 1 ]] || fail "expected one active Vault server, found $active"

  # Transit allows ingress from the farm namespace only. Its local vault status
  # probe succeeds only when unsealed, unlike the farm's HTTP readiness probe.
  local transit_uid
  if ! transit_uid="$(kubectl -n "$TRANSIT_NS" get pod vault-transit-0 --request-timeout=20s -o json |
    jq -er 'select(.metadata.deletionTimestamp == null and .status.phase == "Running" and
      any(.spec.containers[]?; .name == "vault" and
        .readinessProbe.exec.command == ["/bin/sh", "-ec", "vault status -tls-skip-verify"]) and
      any(.status.conditions[]?; .type == "Ready" and .status == "True"))
      | .metadata.uid | select(length > 0)')"; then
    fail "cannot confirm transit is unsealed via its vault status readiness probe"
    return
  fi
  if kubectl -n "$TRANSIT_NS" get endpointslices -l kubernetes.io/service-name=vault-transit --request-timeout=20s -o json |
    jq -e --arg uid "$transit_uid" 'any(.items[];
      any(.ports[]?; .port == 8200 and .protocol == "TCP") and
      any(.endpoints[]?; .targetRef.uid == $uid and .conditions.ready == true and
        .conditions.terminating != true))' >/dev/null; then
    echo "Transit: vault status probe passed, service endpoint ready"
  else
    fail "cannot confirm a ready vault-transit service endpoint on port 8200"
  fi
}

case "${1:-all}" in
  nodes) check_nodes ;;
  vault) check_vault ;;
  all) check_nodes; check_vault ;;
  *) echo "usage: $0 [nodes|vault|all]" >&2; exit 2 ;;
esac
if (( failed )); then
  echo "See docs/upgrade.md and docs/vault-upgrade.md before continuing." >&2
  exit 1
fi
echo "PASS: ${1:-all} maintenance checks"
