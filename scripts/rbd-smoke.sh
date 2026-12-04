#!/usr/bin/env bash
set -euo pipefail
config=/state/ceph.conf
image="ceto-smoke-$(cat /proc/sys/kernel/random/uuid)"
clone="$image-clone"
work=$(mktemp -d)
rbd_cmd() { rbd -c "$config" "$@"; }
cleanup() {
  rbd_cmd rm "rbd/$clone" >/dev/null 2>&1 || true
  rbd_cmd snap unprotect "rbd/$image@before" >/dev/null 2>&1 || true
  rbd_cmd snap rm "rbd/$image@before" >/dev/null 2>&1 || true
  rbd_cmd rm "rbd/$image" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT
python3 - "$work/source" <<'PY'
import sys
with open(sys.argv[1], 'wb') as f:
    f.write(bytes(range(256)) * 4096)
PY
rbd_cmd import --image-format 2 "$work/source" "rbd/$image"
rbd_cmd snap create "rbd/$image@before"
rbd_cmd snap protect "rbd/$image@before"
rbd_cmd clone "rbd/$image@before" "rbd/$clone"
rbd_cmd bench "rbd/$image" --io-type write --io-size 4096 --io-total 1048576 --io-threads 4
rbd_cmd export "rbd/$clone" "$work/clone"
rbd_cmd export "rbd/$image@before" "$work/snapshot"
cmp "$work/source" "$work/clone"
cmp "$work/source" "$work/snapshot"
rbd_cmd export "rbd/$image" "$work/changed"
if cmp -s "$work/source" "$work/changed"; then
  echo 'Source image did not change during the write workload' >&2
  exit 1
fi
ceph -c "$config" osd metadata --format json | python3 -c '
import json,sys
osds = json.load(sys.stdin)
assert len(osds) == 3 and all(o["osd_objectstore"] == "bluestore" for o in osds), osds
print("PASS: three real BlueStore OSDs; RBD writes, snapshot, and clone isolation")'
