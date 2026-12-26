#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export tmp CLUSTER=rke2-test SSH_KEY="$tmp/key" PATH="$tmp/bin:$PATH"
export UPGRADE_PACKAGES_WAIT_TIMEOUT_SECONDS=0 UPGRADE_PACKAGES_BETWEEN_NODES_SECONDS=0
export NODE="$CLUSTER-worker-1"
mkdir -p "$tmp/bin" "$tmp/scripts" "$tmp/stacks/03-rke2-clusters/clusters/$CLUSTER"
echo fixture >"$tmp/stacks/03-rke2-clusters/clusters/$CLUSTER/kubeconfig.yaml"
touch "$SSH_KEY"
cp "$root/Makefile" "$tmp/"
cp "$root"/scripts/{rke2-maintenance,upgrade-packages,longhorn-maintenance,storage-policy}.sh "$tmp/scripts"
ln -s "$root/modules" "$tmp/modules"
echo 'echo verified' >"$tmp/scripts/maintenance-check.sh"
cd "$tmp"
mkdir -p etc/apt/apt.conf.d etc/needrestart/conf.d var/backups var/lib/dpkg sessions
echo 'our %nrconf; for (glob("etc/needrestart/conf.d/*.conf")) { do "./$_"; die $@ if $@; } 1;' >etc/needrestart/needrestart.conf
# Exercise the Bash payload on a disposable filesystem as the test user.
sed -e 's|/etc/|./etc/|g;s|/var/backups/|./var/backups/|g;s/"$EUID" == 0/true/' \
  "$root/scripts/storage-policy-node.sh" >scripts/storage-policy-node.sh
printf '#!/usr/bin/env bash\nexit 0\n' >bin/flock
cat >bin/lslocks <<'MOCK'
#!/usr/bin/env bash
if [[ "$scenario" == locked ]]; then echo /var/lib/dpkg/lock-frontend; fi
MOCK
cat >bin/stat <<'MOCK'
#!/usr/bin/env bash
if [[ "$2" == %a ]]; then echo 644; else echo 0:0; fi
MOCK
cat >bin/tofu <<'MOCK'
#!/usr/bin/env bash
if [[ "$*" == *server_nodes ]]; then
  echo '[{"name":"rke2-test-worker-1","public_ip":"192.0.2.1"}]'
  exit
fi
if [[ "$scenario" == single ]]; then
  echo '{"worker-1":{"name":"rke2-test-worker-1","public_ip":"192.0.2.1"}}'
  exit
fi
echo '{"worker-1":{"name":"rke2-test-worker-1","public_ip":"192.0.2.1"},
       "server-1":{"name":"rke2-test-server-1","public_ip":"192.0.2.2"}}'
MOCK
cat >bin/ssh <<'MOCK'
#!/usr/bin/env bash
set -eu
while [[ "$1" != root@* ]]; do shift; done
export host="$1"
shift

export machine=rke2-test-worker-1
if [[ "$host" == root@192.0.2.2 ]]; then machine=rke2-test-server-1; fi
if [[ "$host" == root@192.0.2.1 && "$scenario" == offline ]]; then exit 255; fi
if [[ "$scenario" == incomplete ]]; then echo 'OK /one-file'; exit 0; fi
if [[ "$1" == bash ]]; then exec "$@"; fi
case "$*" in
  *systemd-run*) echo reboot >>events; touch rebooted; exit ;;
  *boot_id*) if [[ -f rebooted ]]; then echo after; else echo before; fi; exit ;;
  *'if test -f /var/run/reboot-required'*) if [[ "$scenario" == reboot ]]; then echo yes; else echo no; fi; exit ;;
esac
sed 's|/sys/class/iscsi_session|sessions|g;s|/var/run/reboot-required|reboot-required|g' |
  bash -c "${*//\/sys\/class\/iscsi_session/sessions}"
MOCK
cat >bin/hostname <<'MOCK'
#!/usr/bin/env bash
echo "$machine"
MOCK
cat >bin/apt-config <<'MOCK'
#!/usr/bin/env bash
[[ "$scenario" != invalid ]] || exit 1
sed -n 's/^    /Unattended-Upgrade::Package-Blacklist:: /p' etc/apt/apt.conf.d/52longhorn-storage
MOCK
cat >bin/systemctl <<'MOCK'
#!/usr/bin/env bash
case "$*" in
  is-active*) exit 0 ;;
  *UnitFileState*) echo masked ;;
  *ActiveState*) echo inactive ;;
  *) exit 2 ;;
esac
MOCK
cat >bin/apt-get <<'MOCK'
#!/usr/bin/env bash
case "$*" in
  *update) echo refresh >>events ;;
  -s*)
    if [[ "$machine" == rke2-test-worker-1 ]]; then
      echo 'Inst open-iscsi:amd64 [old] (new Ubuntu:noble-security)'
      if [[ "$scenario" == changed && -f drained ]]; then echo 'Inst changed'; fi
    fi ;;
  -y*) echo "install $machine" >>events ;;
  *) exit 2 ;;
esac
MOCK
cat >bin/kubectl <<'MOCK'
#!/usr/bin/env bash
set -eu
case "$*" in
  'config current-context') echo rke2-test ;;
  version*) ;;
  'get --raw'*) echo '[+]etcd ok' ;;
  'get nodes'*)
    jq -n '{items:["rke2-test-worker-1","rke2-test-server-1"] | map({metadata:{name:.},
      status:{conditions:[{type:"Ready",status:"True"}]}})}' ;;
  'get node '*jsonpath*) echo True ;;
  'get node '*) echo '{"spec":{"unschedulable":true}}' ;;
  drain*)
    [[ "$*" != *delete-emptydir-data* ]] || exit 2
    echo drain >>events
    [[ "$scenario" != blocked ]] || exit 3
    touch drained ;;
  uncordon*) echo uncordon >>events; rm drained; touch recovered ;;
  *'get volumeattachments.'*)
    if [[ "$scenario" == attached ]]; then
      echo '{"items":[{"spec":{"attacher":"driver.longhorn.io","nodeName":"rke2-test-worker-1"}}]}'
    else echo '{"items":[]}'; fi ;;
  *'get engines.'*) echo '{"items":[]}' ;;
  *'get volumes.'*)
    echo '{"items":[{"metadata":{"name":"vol","uid":"uid"},"spec":{"numberOfReplicas":2},
          "status":{"currentNodeID":"rke2-test-server-1","state":"attached","robustness":"healthy"}}]}' ;;
  *'get replicas.'*)
    state=running
    if [[ -f drained && "$scenario" != busy ]]; then state=stopped; fi
    jq -n --arg state "$state" '{items:["worker","server"]|map(
      (if .=="worker" then $state else "running" end) as $s |
      {spec:{volumeName:"vol",healthyAt:"yes",nodeID:("rke2-test-"+.+"-1"),desireState:$s},
       status:{currentState:$s}})}' ;;
  *'get pods '*)
    echo '{"items":[{"metadata":{"name":"im"},"spec":{"nodeName":"rke2-test-server-1"},
      "status":{"phase":"Running"}}]}' ;;
  *'exec im '*)
    [[ "$*" == *of=/dev/null* && "$*" == *iflag=direct* ]] || exit 4
    if [[ "$scenario" == io && -f recovered ]]; then exit 5; fi
    echo vol ;;
  *) echo "unexpected kubectl: $*" >&2; exit 2 ;;
esac
MOCK
chmod +x bin/*
fail() { echo "FAIL: $*" >&2; cat output >&2; exit 1; }
reject() { if "$@" >output 2>&1; then fail "unexpected success: $*"; fi; }

export scenario=ok
policy() { bash scripts/storage-policy.sh "$@"; }
NODE=all policy check >output || fail "missing files should be reported without an error"
grep -q '2/2 checked, 0 compliant, 2 need changes, 0 failed' output || fail "missing node counts"
grep -q '0 OK, 4 MISSING, 0 DIFFERENT' output || fail "missing file counts"
scenario=offline NODE=all reject policy check
grep -q '1/2 checked, 0 compliant, 1 need changes, 1 failed' output || fail "SSH failure summary"
grep -q '0 OK, 2 MISSING, 0 DIFFERENT' output || fail "did not check the remaining node"
scenario=incomplete reject policy check
grep -q '0/1 checked, 0 compliant, 0 need changes, 1 failed' output || fail "partial report accepted"
[[ ! -e var/backups/vtafarm-storage-policy ]] || fail "check mutated files"
NODE=unknown reject policy apply
NODE=all reject policy rollback
scenario=locked reject policy apply
grep -q 'package transaction' output || fail "ignored dpkg lock"
echo '// local' >etc/apt/apt.conf.d/52longhorn-storage
policy check >output || fail "drift should return success"
grep -q '0 OK, 1 MISSING, 1 DIFFERENT' output || fail "mixed file counts"
scenario=invalid reject policy apply
grep -q local etc/apt/apt.conf.d/52longhorn-storage || fail "validation rollback"
[[ ! -e etc/needrestart/conf.d/longhorn.conf ]] || fail "validation left file"
policy apply
make storage-policy-check CLUSTER="$CLUSTER" NODE="$NODE" >output || fail "compliant check"
grep -q '1/1 checked, 1 compliant, 0 need changes, 0 failed' output || fail "compliant summary"
grep -q '2 OK, 0 MISSING, 0 DIFFERENT' output || fail "matching files"
scenario=invalid reject policy check
grep -q '0/1 checked, 0 compliant, 0 need changes, 1 failed' output || fail "ignored validation failure"
echo "PASS: storage check summaries distinguish findings from failures"
policy apply
echo '# drift' >>etc/needrestart/conf.d/longhorn.conf
reject policy rollback
cp modules/rke2-custom-cluster/templates/longhorn.conf etc/needrestart/conf.d/longhorn.conf
policy rollback
grep -q local etc/apt/apt.conf.d/52longhorn-storage || fail "lost original on repeat"
[[ ! -e etc/needrestart/conf.d/longhorn.conf ]] || fail "rollback left file"
echo "PASS: policy drift, validation, idempotency and rollback"

scenario=single reject bash scripts/upgrade-packages.sh
grep -q 'single-node maintenance' output || fail "single-node guard"
for scenario in preview blocked attached busy session changed io ok reboot; do
  rm -f drained recovered sessions/session1
  : >events
  if [[ "$scenario" == session ]]; then touch sessions/session1; fi
  case "$scenario" in
    preview)
      bash scripts/upgrade-packages.sh --check >output 2>&1 || fail preview
      grep -q 'storage: open-iscsi' output || fail "missing storage package"
      ! grep -Eq 'install|drain' events || fail "mutating preview" ;;
    ok)
      bash scripts/upgrade-packages.sh >output 2>&1 || fail "normal rollout"
      [[ "$(cat events)" == $'refresh\ndrain\ninstall rke2-test-worker-1\nuncordon\nrefresh' ]] ||
        fail "wrong order or duplicate apt refresh"
      grep -q 'PASS: recovered' output || fail "missing post-check" ;;
    reboot)
      UPGRADE_PACKAGES_WAIT_TIMEOUT_SECONDS=10 bash scripts/upgrade-packages.sh >output 2>&1 || fail reboot
      [[ "$(cat events)" == $'refresh\ndrain\ninstall rke2-test-worker-1\nreboot\nuncordon\nrefresh' ]] ||
        fail "unexpected reboot order" ;;
    io)
      reject bash scripts/upgrade-packages.sh
      grep -q 'I/O check failed' output || fail "missed I/O failure"
      [[ "$(grep -c refresh events)" == 1 ]] || fail "advanced after I/O failure" ;;
    *)
      reject bash scripts/upgrade-packages.sh
      grep -q '^drain$' events || fail "did not reach $scenario"
      ! grep -Eq 'install|uncordon' events || fail "unsafe $scenario" ;;
  esac
done
: >events
scenario=ok CLUSTER="" KUBECONFIG="$SSH_KEY" bash scripts/upgrade-packages.sh >output 2>&1 || fail k3s
[[ "$(cat events)" == $'refresh\nrefresh\ninstall rke2-test-worker-1' ]] || fail "K3s behavior changed"
echo "PASS: storage preview, drain, attachments, sessions, APT drift, I/O, reboot, dev and K3s"
