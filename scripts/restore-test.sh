#!/usr/bin/env bash
# Restore test for homelab.backup (installed as `homelab-restore-test`, run as root): extracts an
# archive into a temporary directory and checks it against the archive's own manifest.json:
#   pg_restore --list for every Postgres dump, PRAGMA integrity_check for every SQLite copy, and
#   every registered path present. Exits 1 if any check fails.
# Usage: homelab-restore-test [repo (default local)] [archive (default: the newest)]
set -euo pipefail

repo=${1:-local}
borg=borg-job-$repo # nixpkgs' wrapper: repository and passphrase of that job
archive=${2:-$("$borg" list --last 1 --format '{archive}{NL}')}
if [[ -z $archive ]]; then
  echo "restore-test: no archive in $repo"
  exit 1
fi

dir=$(mktemp -d /var/tmp/restore-test.XXXXXX)
trap 'rm -rf "$dir"' EXIT
cd "$dir"
start=$SECONDS
"$borg" extract "::$archive"

manifest=homelab-backup/manifest.json
if [[ ! -f $manifest ]]; then
  echo "FAIL  $archive has no $manifest: not a homelab.backup archive"
  exit 1
fi

checks=0
failures=0
check() { # check <label> <command...>
  local label=$1
  shift
  checks=$((checks + 1))
  if "$@" >/dev/null 2>&1; then
    echo "ok    $label"
  else
    echo "FAIL  $label"
    failures=$((failures + 1))
  fi
}
# -s first: sqlite3 reports "ok" for a file that does not exist.
sqlite_ok() { [[ -s $1 && $(sqlite3 -readonly "$1" 'PRAGMA integrity_check') == ok ]]; }

while IFS= read -r db; do
  check "postgres $db" pg_restore --list "homelab-backup/postgres/$db.dump"
done < <(jq -r '.postgres[]' "$manifest")
while IFS= read -r db; do
  check "sqlite $db" sqlite_ok "homelab-backup/sqlite$db"
done < <(jq -r '.sqlite[]' "$manifest")
while IFS= read -r path; do
  check "path $path" test -e ".$path"
done < <(jq -r '.paths[]' "$manifest")

echo "restore-test: $archive ($repo): $((checks - failures))/$checks ok," \
  "$(du -sh . | cut -f1) extracted in $((SECONDS - start)) s"
[[ $failures -eq 0 ]]
