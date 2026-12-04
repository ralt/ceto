#!/usr/bin/env bash
set -euo pipefail
config=/state/ceph.conf
image=rbd/ceto-restart-fixture
expected=/state/ceto-restart-expected
case "$1" in
  seed)
    if rbd -c "$config" info "$image" >/dev/null 2>&1; then
      echo 'Restart fixture already exists; verify the previous run before seeding again.' >&2
      exit 1
    fi
    python3 - "$expected" <<'PY'
import sys
with open(sys.argv[1], 'wb') as f:
    f.write(b'ceto-restart-test\n'.ljust(4096, b'\0') * 256)
PY
    rbd -c "$config" import "$expected" "$image"
    ;;
  verify)
    actual=$(mktemp)
    trap 'rm -f "$actual"' EXIT
    rm "$actual"
    rbd -c "$config" export "$image" "$actual"
    cmp "$expected" "$actual"
    rbd -c "$config" rm "$image"
    rm "$expected"
    echo 'PASS: RBD payload survived a restart of all three OSDs and the monitor'
    ;;
  *) exit 2 ;;
esac
