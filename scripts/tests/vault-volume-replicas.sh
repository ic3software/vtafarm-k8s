#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export PATH="$tmp:$PATH" KUBECONFIG="$tmp/downstream" STORAGE_CLASS=longhorn
export TARGETS='{"vault":{"namespace":"farm","peers":1,"copies":2},"vault-transit":{"namespace":"seal","peers":1,"copies":3}}'
cat > "$tmp/sleep" <<'MOCK'
#!/usr/bin/env bash
[[ "$CASE" == rebuild && ! -e "$WORK/waited" ]] || exit 1
touch "$WORK/waited"
MOCK
cat > "$tmp/kubectl" <<'MOCK'
#!/usr/bin/env bash
set -eu
[[ "$1" == --kubeconfig && "$2" == "$KUBECONFIG" && "$3" == --request-timeout=30s ]]
shift 3
ns=""
if [[ "$1" == -n ]]; then ns="$2"; shift 2; fi
case "$ns $*" in
  "farm "*|*"vol-farm"*|*"pv-farm"*) target=farm; server=vault ;;
  "seal "*|*"vol-seal"*|*"pv-seal"*) target=seal; server=vault-transit ;;
  "longhorn-system get nodes.longhorn.io -o json")
    jq -n '{items:[range(if env.CASE=="capacity" then 1 else 3 end) |
      {spec:{allowScheduling:true,disks:{d:{allowScheduling:true}}},status:{conditions:[{type:"Ready",status:"True"}]}}]}'
    exit ;;
  *) echo "unexpected scope $ns $*" >>"$WORK/bad"; exit 2 ;;
esac
claim=data-$server-0
case "$ns $*" in
  "$target get statefulset $server -o json")
    echo '{"metadata":{"uid":"owner"},"spec":{"replicas":1}}' ;;
  "$target get pod $server-0 --ignore-not-found -o json")
    jq -n --arg name "$claim" '{metadata:{ownerReferences:[{controller:true,uid:(if env.CASE=="owner" then "other" else "owner" end)}]},
      spec:{nodeName:"node",volumes:[{name:"data",persistentVolumeClaim:{claimName:$name}}]}}' ;;
  "$target get pvc $claim --ignore-not-found -o json")
    jq -n --arg pv "pv-$target" '{metadata:{uid:"claim"},spec:{volumeName:$pv,
      storageClassName:(if env.CASE=="class" then "other" else "longhorn" end)},status:{phase:"Bound"}}' ;;
  " get pv pv-$target -o json")
    jq -n --arg ns "$target" --arg name "$claim" '{spec:{claimRef:{uid:(if env.CASE=="uid" then "old" else "claim" end),
      namespace:$ns,name:$name},csi:{driver:(if env.CASE=="driver" then "other" else "driver.longhorn.io" end),
      volumeHandle:("vol-"+$ns)}},status:{phase:"Bound"}}' ;;
  "longhorn-system get volumes.longhorn.io vol-$target -o json")
    count=1
    if [[ -e "$WORK/$target" ]]; then count="$(cat "$WORK/$target")"; fi
    jq -n --arg ns "$target" --arg claim "$claim" --argjson n "$count" '
      {metadata:{uid:"volume",resourceVersion:"7"},spec:{nodeID:"node",numberOfReplicas:$n,image:"v1"},
       status:{state:"attached",currentImage:"v1",currentNodeID:"node",robustness:"healthy",
        kubernetesStatus:{namespace:$ns,pvName:("pv-"+$ns),pvcName:(if env.CASE=="wrong" then "tenant" else $claim end)}}}' ;;
  "longhorn-system patch volumes.longhorn.io vol-$target --type=json -p "*)
    [[ "$CASE" != conflict ]] || exit 1
    jq -er 'select(length==3 and
      .[0]=={op:"test",path:"/metadata/uid",value:"volume"} and
      .[1]=={op:"test",path:"/metadata/resourceVersion",value:"7"} and
      .[2].op=="replace" and .[2].path=="/spec/numberOfReplicas") | .[2].value' <<<"$6" >"$WORK/$target"
    echo "$target" >>"$WORK/patched" ;;
  "longhorn-system get replicas.longhorn.io -l longhornvolume=vol-$target -o json")
    n="$(cat "$WORK/$target")"
    if [[ "$CASE" == rebuild && ! -e "$WORK/waited" ]]; then n=1; fi
    jq -n --arg ns "$target" --argjson n "$n" '{items:[range($n) |
      {spec:{volumeName:("vol-"+$ns),nodeID:(if env.CASE=="colocated" then "same" else tostring end),
        healthyAt:"ok",active:true},status:{currentState:"running"}}]}' ;;
  *) echo "unexpected call $ns $*" >>"$WORK/bad"; exit 2 ;;
esac
MOCK
chmod +x "$tmp/kubectl" "$tmp/sleep"
for scenario in uid class driver owner wrong capacity conflict colocated rebuild; do
  export CASE="$scenario" WORK="$tmp/$scenario"
  mkdir "$WORK"
  rc=0
  bash "$root/scripts/vault-volume-replicas.sh" >"$WORK/log" 2>&1 || rc=$?
  if [[ -s "$WORK/bad" ]]; then cat "$WORK/bad"; exit 1; fi
  case "$scenario" in
    rebuild)
      if (( rc )); then cat "$WORK/log"; exit 1; fi
      [[ -e "$WORK/waited" && "$(cat "$WORK/farm")" == 2 && "$(cat "$WORK/seal")" == 3 ]]
      bash "$root/scripts/vault-volume-replicas.sh" >>"$WORK/log" 2>&1
      [[ "$(cat "$WORK/patched")" == $'farm\nseal' ]] ;;
    colocated) [[ "$rc" != 0 && "$(cat "$WORK/patched")" == farm ]] ;;
    *) [[ "$rc" != 0 && ! -e "$WORK/patched" ]] ;;
  esac
done
echo "PASS: only verified Vault volumes change, one at a time, and rerunning is a no-op"
