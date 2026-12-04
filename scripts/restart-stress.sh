#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
cycles=${RESTART_CYCLES:-10}
if [[ ! "$cycles" =~ ^[1-9][0-9]*$ ]]; then
  echo 'RESTART_CYCLES must be a positive integer' >&2
  exit 2
fi
for ((cycle = 1; cycle <= cycles; cycle++)); do
  echo "Restart persistence cycle $cycle/$cycles"
  ./scripts/lab.sh restart-check
done
