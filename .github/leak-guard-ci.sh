#!/usr/bin/env bash
# CI leak guard: the local hooks' denylist, from the LEAK_DENYLIST Actions secret. This log is public,
# so it never prints a match or a denylist entry: only counts and file names. Fails closed without the secret (fork
# pull requests get no secrets, so they cannot pass; maintainers re-run them from a branch here).
set -euo pipefail

if [[ -z ${LEAK_DENYLIST:-} ]]; then
  echo "::error::LEAK_DENYLIST secret missing; refusing"
  exit 1
fi
list=$(mktemp)
trap 'rm -f "$list"' EXIT
printf '%s\n' "$LEAK_DENYLIST" | grep -vE '^[[:space:]]*(#|$)' >"$list" || true
if [[ ! -s $list ]]; then
  echo "::error::LEAK_DENYLIST is empty; refusing"
  exit 1
fi
fail=0

# 1. The tree at HEAD: names of affected files only.
if files=$(git grep -I -i -F -l -f "$list" HEAD -- .); then
  echo "::error::denylisted string in $(grep -c . <<<"$files") file(s) at HEAD:"
  printf '%s\n' "${files//HEAD:/}"
  fail=1
fi

# 2. Every commit reachable from HEAD: contents, messages and identities, as a count.
n=$(git log -p --no-color --format='%an <%ae>%n%cn <%ce>%n%B' HEAD | grep -c -i -F -f "$list" || true)
if [[ $n -gt 0 ]]; then
  echo "::error::denylisted string in $n line(s) of the history (contents, messages or identities)"
  fail=1
fi

# 3. Identities: GitHub no-reply addresses only (GitHub's own web-flow committer included).
bad=$(git log --format='%ae%n%ce' HEAD | sort -u |
  grep -cvE '(@users\.noreply\.github\.com|^noreply@github\.com)$' || true)
if [[ $bad -gt 0 ]]; then
  echo "::error::$bad commit address(es) not on a GitHub no-reply address"
  fail=1
fi

if [[ $fail -eq 0 ]]; then echo "leak guard: clean ($(grep -c . "$list") denylist entries)"; fi
exit "$fail"
