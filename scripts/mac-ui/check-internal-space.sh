#!/bin/bash
set -euo pipefail
info="$(df -g /)"
printf '%s\n' "$info"
available="$(awk 'NR == 2 && $4 ~ /^[0-9]+$/ {print $4}' <<<"$info")"
if [[ ! "$available" =~ ^[0-9]+$ ]] || (( available < 25 )); then
    printf 'BLOCKED: internal volume free space on %s is %s GB (requires 25 GB)\n' "$(hostname)" "${available:-unknown}"
    exit 73
fi
