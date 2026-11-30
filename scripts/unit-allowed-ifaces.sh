#!/usr/bin/env bash
# Print the ifindexes a unit's RestrictNetworkInterfaces BPF filter allows right now, one per line.
# systemd resolves interface names once at unit start, so this is what the kernel actually enforces,
# not what the unit file says. Needs root and bpftool (BPFTOOL=/path/to/bpftool to override PATH).
# Usage: unit-allowed-ifaces.sh <unit>
set -euo pipefail

unit=${1:?usage: unit-allowed-ifaces.sh <unit>}
bpftool=${BPFTOOL:-bpftool}

cg=$(systemctl show "$unit" -p ControlGroup --value)
if [[ -z $cg ]]; then
  echo "unit-allowed-ifaces: $unit is not running" >&2
  exit 1
fi

prog=$("$bpftool" cgroup show "/sys/fs/cgroup$cg" | awk '/sd_restrictif_i/ {print $1}')
if [[ -z $prog ]]; then
  echo "unit-allowed-ifaces: $unit has no RestrictNetworkInterfaces filter" >&2
  exit 1
fi

# The program references the allowlist (hash map, first) and its read-only settings.
map=$("$bpftool" prog show id "$prog" | grep -o 'map_ids [0-9,]*' | awk '{print $2}' | cut -d, -f1)
"$bpftool" map dump id "$map" | grep -o '"key": [0-9]*' | awk '{print $2}'
