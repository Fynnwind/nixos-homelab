# shellcheck shell=bash
# Leak guard for this public repository, sourced by pre-commit and pre-push.
#
# The denylist holds what must never appear here: domains, the tailnet name, names, key fragments,
# Matrix IDs. It lives outside every repository (so this public one never lists it), one fixed string
# per line, case-insensitive, `#` comments:
#   path = `git config homelab.denylist`, default ~/.config/nixos-homelab/denylist
# Without a non-empty denylist the hooks refuse (fail closed): a fresh clone must get it first.

leak_guard_denylist() {
  local path
  path=$(git config --get homelab.denylist || echo "$HOME/.config/nixos-homelab/denylist")
  echo "${path/#\~/$HOME}"
}

# Prints the active patterns; fails if there are none.
leak_guard_patterns() {
  local path
  path=$(leak_guard_denylist)
  if ! grep -qvE '^[[:space:]]*(#|$)' "$path" 2>/dev/null; then
    echo "leak-guard: no denylist at $path (README \"Public by design\"); refusing" >&2
    return 1
  fi
  grep -vE '^[[:space:]]*(#|$)' "$path"
}

# stdin: text to check; $1: what it is (for the message).
leak_guard_text() {
  local what=$1 patterns hits
  patterns=$(leak_guard_patterns) || return 1
  hits=$(grep -inF -f <(printf '%s\n' "$patterns") || true)
  if [[ -n $hits ]]; then
    echo "leak-guard: denylisted string in $what:" >&2
    cut -c1-200 <<<"$hits" >&2
    return 1
  fi
}

# stdin: a unified diff; checks added lines and new file names only, so removing a leak is allowed.
leak_guard_diff() {
  { grep -E '^\+' || true; } | leak_guard_text "$1"
}

# $@: identities as "Name <mail>"; each must be a GitHub no-reply address (or GitHub's web-flow
# committer, for merges made on github.com) and pass the denylist.
leak_guard_identity() {
  local ident email
  for ident in "$@"; do
    email=${ident#*<}
    email=${email%%>*}
    if [[ $email != *@users.noreply.github.com && $email != noreply@github.com ]]; then
      echo "leak-guard: identity <$email> is not a GitHub no-reply address; set it for this repo:" >&2
      echo "  git config user.email '<id>+<user>@users.noreply.github.com'" >&2
      return 1
    fi
  done
  printf '%s\n' "$@" | leak_guard_text "commit identity"
}

# Paths that belong to a host flake, never here.
leak_guard_paths() {
  local bad
  bad=$(grep -E '(^|/)(secrets|hosts|homes)/|\.age$|(^|/)hardware-configuration\.nix$' || true)
  if [[ -n $bad ]]; then
    echo "leak-guard: host-only paths (they belong in the private host flake):" >&2
    echo "$bad" >&2
    return 1
  fi
}
