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

  check_transit
}

check_transit() {
  local sts servers uids
  if ! sts="$(kubectl -n "$TRANSIT_NS" get statefulsets -l app.kubernetes.io/instance=vault-transit --request-timeout=20s -o json |
    jq -ce 'select(.items | length == 1) | .items[0] |
      select(.metadata.name == "vault-transit" and
        .spec.template.metadata.labels["vtafarm.io/transit-storage"] == "raft" and
        (.spec.replicas | IN(1,3,5,7))) |
      select(.metadata.deletionTimestamp == null and .status.observedGeneration == .metadata.generation) |
      {uid:.metadata.uid, revision:.status.updateRevision, count:.spec.replicas} |
      select((.uid|length)>0 and (.revision|length)>0)')"; then
    fail "cannot confirm transit StatefulSet topology"
    return
  fi

  # A sealed Transit fails the local CLI probe. The farm's HTTP probe would
  # accept it. Check pod identity too, as EndpointSlices can lag replacement.
  if ! servers="$(kubectl -n "$TRANSIT_NS" get pods --request-timeout=20s -o json |
    jq -ce --argjson sts "$sts" '[.items[] |
      select(any(.metadata.ownerReferences[]?; .controller and .uid == $sts.uid)) |
      {name:.metadata.name, uid:.metadata.uid, node:.spec.nodeName,
       active:.metadata.labels["vault-active"],
       healthy:(.metadata.deletionTimestamp == null and .status.phase == "Running" and
         .metadata.labels["controller-revision-hash"] == $sts.revision and
         any(.spec.containers[]?; .name == "vault" and
           .readinessProbe.exec.command == ["/bin/sh", "-ec", "vault status -tls-skip-verify"]) and
         any(.status.conditions[]?; .type == "Ready" and .status == "True") and
         .metadata.labels["vault-sealed"] == "false" and
         (.metadata.labels["vault-active"] | IN("true","false")))}]')"; then
    fail "cannot confirm transit pod health"
    return
  fi
  jq -r '.[] | "Transit \(.name) healthy=\(.healthy) active=\(.active // "n/a")"' <<<"$servers"
  if ! jq -e --argjson sts "$sts" '
    length == $sts.count and all(.[]; .healthy and (.uid|length)>0 and (.node|length)>0) and
    (map(.node) | unique | length) == $sts.count and
    (map(select(.active=="true"))|length) == 1' <<<"$servers" >/dev/null; then
    fail "cannot confirm transit redundancy and unseal status; stop maintenance"
  fi

  uids="$(jq -c '[.[] | select(.healthy) | .uid] | sort' <<<"$servers")"
  if kubectl -n "$TRANSIT_NS" get endpointslices -l kubernetes.io/service-name=vault-transit --request-timeout=20s -o json |
    jq -e --argjson uids "$uids" '($uids|length)>0 and
      ([.items[] | select(any(.ports[]?; .port == 8200 and .protocol == "TCP")) |
        .endpoints[]? | select(.conditions.ready == true and .conditions.terminating != true) |
        .targetRef.uid] | unique) == $uids' >/dev/null; then
    echo "Transit: service endpoint ready for each healthy server"
  else
    fail "cannot confirm a ready vault-transit endpoint set on port 8200"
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
