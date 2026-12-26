# Shared by the node policy and Ubuntu upgrade commands.
rke2_inventory() {
  [[ "$CLUSTER" =~ ^[a-z0-9][-a-z0-9]*$ ]] || die "invalid RKE2 cluster"
  STACK_DIR="$ROOT/stacks/03-rke2-clusters/clusters/$CLUSTER"
  export KUBECONFIG="$STACK_DIR/kubeconfig.yaml"
  [[ -s "$KUBECONFIG" ]] || die "missing cluster kubeconfig"
  [[ "$(kubectl config current-context)" == "$CLUSTER" ]] || die "wrong kubeconfig context"

  # Workers first, then control-plane members in descending order.
  NODE_LINES="$(tofu -chdir="$STACK_DIR" output -json nodes 2>/dev/null | jq -er --arg cluster "$CLUSTER" '
    to_entries | select(length > 0 and all(.[];
      (.value.name | startswith($cluster + "-") and test("^[a-z0-9-]+$")) and
      (.value.public_ip | test("^[0-9.]+$"))))
    | sort_by((.key | startswith("worker") | not), -(.key | split("-") | last | tonumber))
    | .[] | [.value.name, .value.public_ip] | @tsv
  ')" || die "cannot determine node inventory for $CLUSTER"
}

rke2_check_inventory() {
  local live
  live="$(kubectl get nodes --request-timeout=20s -o json | jq -er '.items[].metadata.name' | sort)" ||
    die "cannot read cluster nodes"
  [[ "$live" == "$(cut -f1 <<<"$NODE_LINES" | sort)" ]] || die "cluster and OpenTofu nodes differ"
}

rke2_ssh() {
  local host="$1"
  shift
  ssh -i "$SSH_KEY" -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes \
    -o ForwardAgent=no -o ClearAllForwardings=yes -o ConnectTimeout=10 -o LogLevel=ERROR \
    "root@$host" "$@"
}
