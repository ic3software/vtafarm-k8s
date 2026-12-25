#!/usr/bin/env bash
# Run by Stack 04 after Helm. CSI retains ownership of the data volumes.
set -euo pipefail
: "${KUBECONFIG:?missing downstream kubeconfig}" "${TARGETS:?missing Raft targets}"
: "${STORAGE_CLASS?missing shared StorageClass}"

stop() { echo "STOP: $*" >&2; exit 1; }
k() { kubectl --kubeconfig "$KUBECONFIG" --request-timeout=30s "$@"; }

# Helm returns while pods are still sealed. Wait for storage, not Vault readiness.
wait_for_object() {
  local object deadline=$((SECONDS + 600))
  while (( SECONDS < deadline )); do
    object="$(k -n "$ns" get "$1" "$2" --ignore-not-found -o json)" || return 1
    if [[ -n "$object" ]] && jq -e "$3" <<<"$object" >/dev/null; then
      printf '%s\n' "$object"
      return
    fi
    sleep 5 || return 1
  done
  stop "timed out waiting for $ns/$2"
}

resolve_volume() {
  local pod="$server-$1" pod_json pvc uid pv
  claim="data-$pod"
  pod_json="$(wait_for_object pod "$pod" '.spec.nodeName != null')"
  node="$(jq -er --arg uid "$owner" --arg claim "$claim" '
    select(.metadata.deletionTimestamp == null and
      any(.metadata.ownerReferences[]?; .controller and .uid == $uid) and
      any(.spec.volumes[]?; .name == "data" and .persistentVolumeClaim.claimName == $claim))
    | .spec.nodeName | select(length > 0)' <<<"$pod_json")" || stop "unexpected owner or data mount for $ns/$pod"
  pvc="$(wait_for_object pvc "$claim" '.status.phase == "Bound"')"
  uid="$(jq -er --arg class "$STORAGE_CLASS" '
    select(.metadata.deletionTimestamp == null and ($class == "" or .spec.storageClassName == $class))
    | .metadata.uid | select(length > 0)' <<<"$pvc")" || stop "unexpected claim or class for $ns/$claim"
  pv="$(jq -er '.spec.volumeName | select(length > 0)' <<<"$pvc")"
  volume="$(k get pv "$pv" -o json | jq -er --arg ns "$ns" --arg claim "$claim" --arg uid "$uid" '
    select(.metadata.deletionTimestamp == null and .status.phase == "Bound" and
      .spec.claimRef.namespace == $ns and .spec.claimRef.name == $claim and
      .spec.claimRef.uid == $uid and .spec.csi.driver == "driver.longhorn.io")
    | .spec.csi.volumeHandle | select(length > 0)')" || stop "unverified Longhorn PV for $ns/$claim"
  pv_name="$pv"
}

wait_for_volume() {
  local deadline=$((SECONDS + 900)) state replicas
  while (( SECONDS < deadline )); do
    state="$(k -n longhorn-system get volumes.longhorn.io "$volume" -o json)" || return 1
    jq -e --arg uid "${volume_uid:-}" --arg pv "$pv_name" --arg ns "$ns" --arg claim "$claim" '
      .metadata.deletionTimestamp == null and ($uid == "" or .metadata.uid == $uid) and
      (.spec.migrationNodeID // "") == "" and
      (.status.kubernetesStatus | .pvName == $pv and .namespace == $ns and .pvcName == $claim)
    ' <<<"$state" >/dev/null || stop "Longhorn identity changed or migration in progress for $ns/$claim"
    if jq -e --arg node "$node" '
      .status.state == "attached" and .status.currentNodeID == $node and .spec.nodeID == $node and
      .status.robustness == "healthy" and .status.currentImage == .spec.image
    ' <<<"$state" >/dev/null; then
      if [[ "$1" == before ]]; then
        printf '%s\n' "$state"
        return
      fi
      replicas="$(k -n longhorn-system get replicas.longhorn.io -l "longhornvolume=$volume" -o json)"
      if jq -e --arg volume "$volume" --argjson copies "$copies" '
        [.items[] | select(.spec.volumeName == $volume and .metadata.deletionTimestamp == null and
          .spec.active != false and (.spec.healthyAt // "") != "" and (.spec.failedAt // "") == "" and
          .status.currentState == "running") | .spec.nodeID | select(length > 0)] |
        (unique | length) >= $copies' <<<"$replicas" >/dev/null &&
        jq -e --argjson copies "$copies" '.spec.numberOfReplicas == $copies' <<<"$state" >/dev/null; then
        return
      fi
    fi
    sleep 5 || return 1
  done
  stop "timed out waiting for healthy storage on $ns/$claim"
}

adjust_volume() {
  local state current patch volume_uid=""
  state="$(wait_for_volume before)"
  volume_uid="$(jq -er '.metadata.uid | select(length > 0)' <<<"$state")"
  current="$(jq -er '.spec.numberOfReplicas | select(. > 0)' <<<"$state")"
  echo "$ns/$claim Longhorn replicas $current -> $copies"
  if (( current < copies )); then
    k -n longhorn-system get nodes.longhorn.io -o json | jq -e --argjson copies "$copies" '
      [.items[] | select(.metadata.deletionTimestamp == null and .spec.allowScheduling and
        any(.status.conditions[]?; .type == "Ready" and .status == "True") and
        any(.spec.disks[]?; .allowScheduling))] | length >= $copies
    ' >/dev/null || stop "not enough eligible Longhorn nodes for $copies copies"
  fi
  if (( current != copies )); then
    # A changed resource version invalidates the checks above. Never force a retry.
    patch="$(jq -ce --argjson copies "$copies" '[
      {op:"test",path:"/metadata/uid",value:.metadata.uid},
      {op:"test",path:"/metadata/resourceVersion",value:.metadata.resourceVersion},
      {op:"replace",path:"/spec/numberOfReplicas",value:$copies}
    ]' <<<"$state")"
    k -n longhorn-system patch volumes.longhorn.io "$volume" --type=json -p "$patch"
  fi
  wait_for_volume after
}

targets="$(jq -er '
  to_entries | select(length > 0 and all(.[];
    (.key | IN("vault","vault-transit")) and
    (.value.namespace | test("^[a-z0-9][-a-z0-9]*$")) and
    (.value.peers | IN(1,3,5,7)) and (.value.copies | IN(1,2,3,4,5))))
  | .[] | [.key,.value.namespace,.value.peers,.value.copies] | @tsv
' <<<"$TARGETS")" || stop "invalid Vault volume targets"

while IFS=$'\t' read -r server ns peers copies; do
  owner="$(k -n "$ns" get statefulset "$server" -o json | jq -er --argjson peers "$peers" '
    select(.metadata.deletionTimestamp == null and .spec.replicas == $peers)
    | .metadata.uid | select(length > 0)')" || stop "unexpected StatefulSet size for $ns/$server"
  for (( i=0; i<peers; i++ )); do
    resolve_volume "$i"
    adjust_volume
  done
done <<<"$targets"
