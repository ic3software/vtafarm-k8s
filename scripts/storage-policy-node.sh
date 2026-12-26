#!/usr/bin/env bash
# Executed on the selected Ubuntu node over SSH.
set -euo pipefail
umask 077
fail() { echo "ERROR: $*" >&2; exit 1; }
[[ $# == 4 && "$(hostname -s)" == "$1" ]] || fail "wrong host or incomplete policy"
[[ "$EUID" == 0 && -f /etc/needrestart/needrestart.conf ]] || fail "requires root and needrestart"
mode="$2"
files=(/etc/apt/apt.conf.d/52longhorn-storage /etc/needrestart/conf.d/longhorn.conf)
desired=("$3" "$4")
backups=/var/backups/vtafarm-storage-policy

validate() {
  local config pkg
  config="$(apt-config dump)" || return 1
  if [[ "$mode" != rollback ]]; then
    for pkg in open-iscsi libopeniscsiusr multipath-tools; do
      grep -Fqx "Unattended-Upgrade::Package-Blacklist:: \"$pkg\$\";" <<<"$config" ||
        { echo "APT exclusion missing for $pkg" >&2; return 1; }
    done
  fi
  # Load the distribution configuration including conf.d without restarting anything.
  perl -e '
    our %nrconf;
    my $loaded = do "/etc/needrestart/needrestart.conf";
    die $@ if $@;
    die $! if !defined($loaded) && $!;
    exit if shift eq "rollback";
    for my $name (qw(iscsid open-iscsi iscsi multipathd multipath-tools systemd-networkd)) {
      my @rules = grep { "$name.service" =~ $_ } keys %{$nrconf{override_rc}};
      die "missing exclusion for $name\n" unless @rules;
      die "conflicting rule for $name\n" if grep { $nrconf{override_rc}{$_} } @rules;
    }
  ' "$mode"
}

case "$mode" in
  check) ;;
  apply|rollback)
    mkdir -p "$backups"
    exec 9>"$backups/lock"
    flock -n 9 || fail "policy update already running"
    locks="$(lslocks --noheadings --notruncate --output PATH)"
    if grep -Eq '/var/lib/dpkg/lock(-frontend)?$' <<<"$locks"; then
      fail "wait for the current package transaction to finish"
    fi
    ;;
  *) fail "unknown policy action" ;;
esac

changes=()
for i in 0 1; do
  file="${files[i]}"
  [[ ! -L "$file" && -d "${file%/*}" ]] || fail "symlink or missing parent for $file"
  status=MISSING
  if [[ -e "$file" ]]; then
    [[ -f "$file" && "$(stat -c '%u:%g' "$file")" == 0:0 ]] || fail "unsafe owner or type: $file"
    status=DIFFERENT
    content="$(base64 <"$file" | tr -d '\n')"
    permissions="$(stat -c %a "$file")"
    if [[ "$content" == "${desired[i]}" && "$permissions" == 644 ]]; then
      status=OK
    fi
  fi
  echo "$status $file"
  [[ "$status" == OK ]] || changes+=("$i")
done
if [[ "$mode" == check && ${#changes[@]} -gt 0 ]]; then
  exit 0
fi
if [[ "$mode" != rollback && ${#changes[@]} == 0 ]]; then
  validate
  echo "PASS: both policies effective"
  exit 0
fi

restore() {
  local source="$1" i file tmp
  for i in 0 1; do
    file="${files[i]}"
    if [[ -f "$source/$i" ]]; then
      tmp="$(mktemp "${file%/*}/.storage.XXXXXX")"
      cp -p "$source/$i" "$tmp"
      mv -f "$tmp" "$file"
    elif [[ -f "$source/$i.absent" ]]; then
      rm -f "$file"
    else
      fail "incomplete backup for $file"
    fi
  done
}

if [[ "$mode" == rollback ]]; then
  previous="$(cat "$backups/latest")"
  [[ "$previous" =~ ^backup\.[a-zA-Z0-9]+$ && -d "$backups/$previous" ]] || fail "missing backup"
  [[ ${#changes[@]} == 0 ]] || fail "current files differ from this policy; refusing rollback"
fi

saved="$(mktemp -d "$backups/backup.XXXXXX")"
for i in 0 1; do
  if [[ -f "${files[i]}" ]]; then
    cp -p "${files[i]}" "$saved/$i"
  else
    touch "$saved/$i.absent"
  fi
done
trap 'echo "Restoring $saved after failure" >&2; restore "$saved"' EXIT
if [[ "$mode" == apply ]]; then
  for i in "${changes[@]}"; do
    file="${files[i]}"
    tmp="$(mktemp "${file%/*}/.storage.XXXXXX")"
    printf '%s' "${desired[i]}" | base64 -d >"$tmp"
    chmod 0644 "$tmp"
    mv -f "$tmp" "$file"
  done
  validate
  printf '%s\n' "${saved##*/}" >"$backups/latest.tmp"
  mv -f "$backups/latest.tmp" "$backups/latest"
else
  restore "$backups/$previous"
  validate
  rm "$backups/latest"
fi
trap - EXIT
echo "PASS: $mode verified"
