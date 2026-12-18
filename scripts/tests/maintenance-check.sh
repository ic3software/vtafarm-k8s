#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export PATH="$tmp:$PATH" KUBECONFIG="$tmp/unused" VAULT_NS=farm TRANSIT_NS=transit

cat > "$tmp/kubectl" <<'MOCK'
#!/usr/bin/env bash
set -eu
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
  "-n transit get pod vault-transit-0 "*)
    if [[ "$SCENARIO" == transit-denied ]]; then exit 1; fi
    jq -n '{metadata:{uid:"transit-uid"},
      spec:{containers:[{name:"vault",readinessProbe:{exec:{command:
        (if env.SCENARIO=="wrong-probe" then ["true"]
         else ["/bin/sh","-ec","vault status -tls-skip-verify"] end)}}}]},
      status:{phase:"Running",conditions:[{type:"Ready",
        status:(if env.SCENARIO=="transit" then "False" else "True" end)}]}}'
    ;;
  "-n transit get endpointslices -l kubernetes.io/service-name=vault-transit "*)
    jq -n '{items:[{ports:[{port:8200,protocol:"TCP"}],endpoints:[{
      targetRef:{uid:(if env.SCENARIO=="old-endpoint" then "old" else "transit-uid" end)},
      conditions:{ready:(env.SCENARIO!="no-endpoint")}}]}]}'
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
check kernel nodes 1 "running kernels differ"
check healthy nodes 0 "PASS"
echo "PASS: maintenance checks detect stale revisions, Vault failures and kernel skew"
