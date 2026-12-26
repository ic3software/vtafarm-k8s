#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/scripts/rke2-maintenance.sh"
die() { echo "ERROR: $*" >&2; exit 1; }

mode="${1:?expected check, apply or rollback}"
case "$mode" in
  check) NODE="${NODE:-all}" ;;
  apply) [[ -n "${NODE:-}" ]] || die "set NODE to the full node name or all" ;;
  rollback) [[ -n "${NODE:-}" && "$NODE" != all ]] || die "rollback requires one full node name" ;;
  *) die "unknown policy action" ;;
esac

rke2_inventory
rke2_check_inventory
SSH_KEY="${SSH_KEY:-$(tofu -chdir="$ROOT/stacks/01-infra" output -raw ssh_private_key_path)}"
SSH_KEY="${SSH_KEY/#\~/$HOME}"
[[ -f "$SSH_KEY" ]] || die "missing SSH key"
templates="$ROOT/modules/rke2-custom-cluster/templates"
apt_policy="$(base64 <"$templates/52longhorn-storage" | tr -d '\n')"
restart_policy="$(base64 <"$templates/longhorn.conf" | tr -d '\n')"

selected=0
compliant=0
failed=0
missing=0
different=0
matching=0
while IFS=$'\t' read -r name host; do
  [[ "$NODE" == all || "$NODE" == "$name" ]] || continue
  selected=$((selected + 1))
  echo "==> $name"
  # Only validated node names, fixed actions and base64-encoded public policies cross SSH.
  if ! output="$(rke2_ssh "$host" bash -s -- "$name" "$mode" "$apt_policy" "$restart_policy" \
    <"$ROOT/scripts/storage-policy-node.sh")"; then
    [[ -z "$output" ]] || printf '%s\n' "$output"
    [[ "$mode" == check ]] || die "$mode failed on $name; check this node before continuing"
    echo "ERROR: could not verify $name" >&2
    failed=$((failed + 1))
    continue
  fi
  printf '%s\n' "$output"
  [[ "$mode" == check ]] || continue

  # Count only complete reports. A failed SSH session can leave partial output.
  read -r ok absent changed < <(awk '
    /^OK /        { ok++ }
    /^MISSING /   { absent++ }
    /^DIFFERENT / { changed++ }
    END { print ok+0, absent+0, changed+0 }
  ' <<<"$output")
  if (( ok + absent + changed != 2 )) || [[ "$ok" == 2 && "$output" != *"PASS: both policies effective"* ]]; then
    echo "ERROR: incomplete report from $name" >&2
    failed=$((failed + 1))
    continue
  fi
  matching=$((matching + ok))
  missing=$((missing + absent))
  different=$((different + changed))
  if (( ok == 2 )); then compliant=$((compliant + 1)); fi
done <<<"$NODE_LINES"
[[ "$selected" -gt 0 ]] || die "unknown NODE for $CLUSTER"
if [[ "$mode" == check ]]; then
  checked=$((selected - failed))
  printf '\nStorage policy summary for %s (read-only)\n' "$CLUSTER"
  printf 'Nodes: %d/%d checked, %d compliant, %d need changes, %d failed\n' \
    "$checked" "$selected" "$compliant" "$((checked - compliant))" "$failed"
  printf 'Files on checked nodes: %d OK, %d MISSING, %d DIFFERENT\n' "$matching" "$missing" "$different"
  (( failed == 0 )) || exit 1
fi
