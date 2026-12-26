#!/usr/bin/env bash
# Verify a Longhorn cluster before drain, before APT and after uncordon.
set -euo pipefail
phase="${1:?expected before, drained or recovered}"
node="${2:?missing node}"
baseline="${3:?missing inventory file}"

lh() { kubectl --request-timeout=30s -n longhorn-system "$@"; }
stop() { echo "Longhorn: $*" >&2; exit 1; }
pending() { echo "Longhorn: $*" >&2; exit 75; }

case "$phase" in
  before|recovered) ;;
  drained)
    kubectl get node "$node" -o json | jq -e '.spec.unschedulable == true' >/dev/null ||
      stop "$node is not cordoned"
    attachments="$(kubectl get volumeattachments.storage.k8s.io -o json)"
    jq -e --arg n "$node" 'all(.items[];
      .spec.attacher != "driver.longhorn.io" or .spec.nodeName != $n)' <<<"$attachments" >/dev/null ||
      pending "CSI attachment remains on $node"
    for kind in engines replicas; do
      instances="$(lh get "$kind.longhorn.io" -o json)"
      jq -e --arg n "$node" 'all(.items[]; .spec.nodeID != $n or
        (.spec.desireState == "stopped" and .status.currentState == "stopped"))' \
        <<<"$instances" >/dev/null || pending "$kind still active on $node"
    done
    ;;
  *) stop "unknown phase" ;;
esac

# Preserve volume identity and attachment state across the drain. Only the drained
# node may be missing a healthy copy, and only while it is out of service.
inventory="$(
  { lh get volumes.longhorn.io -o json && lh get replicas.longhorn.io -o json; } |
    jq -ces --arg n "$node" --arg phase "$phase" '
      select(length == 2) | .[1].items as $replicas | .[0].items |
      ($phase == "drained") as $drained |
      map(. as $v | (.status.state == "attached") as $attached |
        [.spec.nodeID, .status.currentNodeID, .status.pendingNodeID] as $nodes |
        [.spec.numberOfReplicas, .metadata.name, .metadata.uid] as $identity |
        [$replicas[] | select(.spec.volumeName == $v.metadata.name and
          .metadata.deletionTimestamp == null and .spec.active != false and
          (.spec.healthyAt // "") != "" and (.spec.failedAt // "") == "" and
          ($attached == false or .status.currentState == "running")) |
          .spec.nodeID | select(length > 0 and ($drained == false or . != $n))] | unique as $copies |
        $v | if (.metadata.deletionTimestamp == null and
          (.spec.numberOfReplicas | type == "number" and . >= 2) and
          ($copies | length) >= (.spec.numberOfReplicas - (if $drained then 1 else 0 end)) and
          ($drained == false or ($nodes | index($n)) == null) and
          ((.status.state == "detached" and (.status.robustness | IN("unknown","healthy"))) or
           ($attached and (.status.currentNodeID | length) > 0 and
            (.status.robustness == "healthy" or ($drained and .status.robustness == "degraded")))))
        then {key: [$identity,.status.state], node:.status.currentNodeID, volume:.metadata.name}
        else {pending:.metadata.name} end)
      | sort_by(.key)'
)" || stop "cannot verify volume health and replica placement"
waiting="$(jq -r '[.[] | select(has("pending"))] | length' <<<"$inventory")"
[[ "$waiting" == 0 ]] || pending "$waiting volume(s) have unsafe placement, state or replica health"
keys="$(jq -c 'map(.key)' <<<"$inventory")"
if [[ "$phase" == before ]]; then
  echo "$keys" >"$baseline"
else
  [[ "$(cat "$baseline")" == "$keys" ]] || stop "volume inventory changed"
fi

# Health alone misses a broken iSCSI frontend. Batch reads by manager and
# compare actual device coverage to the current volume placements.
expected="$(jq -r '.[] | select(.key[1]=="attached") | [.node,.volume] | @tsv' <<<"$inventory" | sort)"
[[ -n "$expected" ]] || exit 0
managers="$(lh get pods -l longhorn.io/component=instance-manager -o json |
  jq -er '.items[] | select(.metadata.deletionTimestamp == null and .status.phase == "Running") |
    [.spec.nodeName,.metadata.name] | @tsv')"
actual="$(
  while IFS=$'\t' read -r host pod; do
    lh exec "$pod" -c instance-manager -- sh -ec '
      for d in /dev/longhorn/*; do
        [ -b "$d" ] || continue
        result=$(timeout 10 dd if="$d" of=/dev/null bs=4096 count=1 iflag=direct 2>&1) ||
          { echo "direct read failed: ${d##*/}" >&2; exit 1; }
        case "$result" in *"1+0 records in"*) echo "${d##*/}" ;; *) exit 1 ;; esac
      done' | awk -v n="$host" '{print n "\t" $0}' || exit 1
  done <<<"$managers" | sort
)" || stop "I/O check failed"
[[ "$actual" == "$expected" ]] || stop "device reads do not match attached volumes"
echo "PASS: $phase Longhorn replicas and reads"
