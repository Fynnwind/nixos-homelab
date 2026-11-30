# Workflow entry points for the modules. `just` lists them; the pyramid is explained in CLAUDE.md.
# Host operations (eval, build, deploy, smoke) live in the private host flake.

system := "x86_64-linux"

default:
    @just --list

# --- L1 static (seconds) ------------------------------------------------------

# Format all files in place
fmt:
    nix fmt

# Static lint: statix, deadnix, shellcheck
lint:
    nix run .#lint

# Secret scan of the working tree (the hooks scan staged and pushed changes)
leaks:
    gitleaks dir --no-banner --redact .

# --- L2 eval (seconds) ---------------------------------------------------------

# Run one eval suite from tests/eval/<name>.nix (unit layer: no build, no VM)
unit name:
    nix build --no-link --print-out-paths .#checks.{{ system }}.eval-{{ name }} | xargs cat

# --- L3 VM tests (minutes) ----------------------------------------------------

# Run one NixOS VM test from tests/<name>.nix
vm name:
    nix build .#checks.{{ system }}.vm-{{ name }} -L

# Full pyramid: formatting, lint, leak scan, eval suites, all VM tests (cached by hash)
check:
    nix flake check -L

# --- Maintenance --------------------------------------------------------------

# Update one flake input (or all); commit the lock change on its own. Host flakes follow these pins.
update input="":
    nix flake update {{ input }}
