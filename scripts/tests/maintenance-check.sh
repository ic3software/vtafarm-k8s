#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export PATH="$tmp:$PATH" KUBECONFIG="$tmp/unused" VAULT_NS=farm TRANSIT_NS=transit

cat > "$tmp/kubectl" <<'MOCK'
#!/usr/bin/env bash
set -eu
count=3
name=vault-transit
case "$SCENARIO" in
  ha-single*) count=1 ;;
  ha-even) count=2 ;;
  ha-five) count=5 ;;
esac
export count name
case "$*" in
  "get nodes "*)
    jq -n '{items:[range(2) | {metadata:{name:"node-\(.)"},spec:{},
      status:{conditions:[{type:"Ready",status:"True"}],
      nodeInfo:{kernelVersion:(if env.SCENARIO=="kernel" and .==1 then "old" else "new" end)}}}]}'
    ;;
  "-n farm get statefulset vault "*)
    jq -n '{metadata:{uid:"owner",generation:3},spec:{replicas:3},
      status:{observedGeneration:3,updateRevision:"vault-new",readyReplicas:3,
        updatedReplicas:(if env.SCENARIO=="partial" then 1 else 3 end)}}'
    ;;
  "-n farm get pods "*)
    jq -n '{items:[range(4) | select(env.SCENARIO!="missing" or .!=2) |
      {metadata:{name:"vault-\(.)",
        ownerReferences:[{controller:true,uid:(if .==3 then "other" else "owner" end)}],
        labels:{"controller-revision-hash":
          (if env.SCENARIO=="mixed" and .!=1 then "vault-old" else "vault-new" end)}},
       status:{conditions:[{type:"Ready",status:"True"}]}}]}'
    ;;
  "get "*" --raw /api/v1/namespaces/farm/pods/https:vault-"[012]":8200/proxy/v1/sys/health?"*)
    if [[ "$SCENARIO" == denied ]]; then exit 1; fi
    standby=true
    if [[ "$*" == *vault-1:* && "$SCENARIO" != no-active ]]; then standby=false; fi
    jq -n --argjson standby "$standby" '{initialized:true,sealed:(env.SCENARIO=="sealed"),
      standby:$standby,ha_connection_healthy:(env.SCENARIO!="disconnected")}'
    ;;
  "-n transit get statefulsets "*)
    jq -n '{items:[{metadata:{uid:"transit-owner",name:env.name,generation:4},
      spec:{replicas:(env.count|tonumber),template:{metadata:{labels:{"vtafarm.io/transit-storage":"raft"}}}},status:{observedGeneration:4,updateRevision:"rev"}}]}'
    ;;
  "-n transit get pods "*)
    if [[ "$SCENARIO" == transit-denied ]]; then exit 1; fi
    jq -n '{items:[range(env.count|tonumber) | select(env.SCENARIO!="ha-missing" or .!=2) |
      {metadata:{name:"\(env.name)-\(.)",uid:"uid-\(.)",
        ownerReferences:[{controller:true,uid:"transit-owner"}],
        labels:{"controller-revision-hash":"rev","vault-sealed":((env.SCENARIO=="ha-sealed" and .==0)|tostring),
                "vault-active":((.==1 or env.SCENARIO=="ha-split" or env.SCENARIO=="ha-single")|tostring)}},
      spec:{nodeName:(if env.SCENARIO=="ha-shared" then "same" else "node-\(.)" end),
        containers:[{name:"vault",readinessProbe:{exec:{command:
        (if env.SCENARIO=="wrong-probe" then ["true"]
         else ["/bin/sh","-ec","vault status -tls-skip-verify"] end)}}}]},
      status:{phase:"Running",conditions:[{type:"Ready",
        status:(if env.SCENARIO=="transit" then "False" else "True" end)}]}}]}'
    ;;
  "-n transit get endpointslices -l kubernetes.io/service-name=vault-transit "*)
    jq -n '{items:[{ports:[{port:8200,protocol:"TCP"}],
      endpoints:[range(env.count|tonumber) | {
        targetRef:{uid:(if env.SCENARIO=="old-endpoint" then "old" else "uid-\(.)" end)},
        conditions:{ready:(env.SCENARIO!="no-endpoint" and (env.SCENARIO!="ha-stale" or .!=1))}}]}]}'
    ;;
  *) echo "unexpected kubectl call: $*" >&2; exit 2 ;;
esac
MOCK
chmod +x "$tmp/kubectl"

check() {
  local scenario="$1" mode="$2" expected="$3" output rc=0
  output="$(SCENARIO="$scenario" bash "$root/scripts/maintenance-check.sh" "$mode" 2>&1)" || rc=$?
  if [[ "$rc" != "$expected" || "$output" == *"unexpected kubectl"* ]]; then
    echo "Unexpected result for $scenario ($rc): $output" >&2
    exit 1
  fi
  shift 3
  for message in "$@"; do
    [[ "$output" == *"$message"* ]] || { echo "Missing '$message' in $output" >&2; exit 1; }
  done
}

check healthy all 0 "PASS" vault-1 "service endpoint ready"
check partial vault 1 "updated=1" "has not converged"
check mixed vault 1 "vault-0 revision vault-old" "vault-2 revision vault-old"
check missing vault 1 "expected 3 Vault pods"
check sealed vault 1 "sealed or has unhealthy HA status"
check no-active vault 1 "expected one active"
check disconnected vault 1 "unhealthy HA"
check denied vault 1 "cannot verify vault-0"
check transit vault 1 "cannot confirm transit"
check transit-denied vault 1 "cannot confirm transit"
check wrong-probe vault 1 "cannot confirm transit"
check no-endpoint vault 1 "cannot confirm a ready vault-transit"
check old-endpoint vault 1 "cannot confirm a ready vault-transit"
check ha-healthy vault 0 "PASS" "vault-transit-2 healthy=true"
check ha-single vault 0 "PASS" "vault-transit-0 healthy=true active=true"
check ha-single-no-leader vault 1 "stop maintenance"
check ha-five vault 0 "PASS" "vault-transit-4 healthy=true"
check ha-even vault 1 "cannot confirm transit StatefulSet topology"
check ha-missing vault 1 "stop maintenance"
check ha-shared vault 1 "stop maintenance"
check ha-sealed vault 1 "vault-transit-0 healthy=false" "stop maintenance"
check ha-split vault 1 "stop maintenance"
check ha-stale vault 1 "cannot confirm a ready vault-transit"
check kernel nodes 1 "running kernels differ"
check healthy nodes 0 "PASS"
echo "PASS: maintenance checks detect stale revisions, Vault failures and kernel skew"
