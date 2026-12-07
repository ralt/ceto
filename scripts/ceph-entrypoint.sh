#!/usr/bin/env bash
set -euo pipefail

state=/state
config=$state/ceph.conf
fsid=4cdff6ad-a918-49cb-84c6-9cdb39eb7ad1
mkdir -p "$state/mon" "$state/log"
rm -f "$state/lab-ready"
children=()
cleanup() {
  trap - EXIT INT TERM
  if ((${#children[@]})); then
    kill -TERM "${children[@]}" 2>/dev/null || true
    wait "${children[@]}" 2>/dev/null || true
  fi
}
trap cleanup EXIT
trap 'exit 0' INT TERM

cat > "$config" <<EOF
[global]
fsid = $fsid
mon initial members = mon0
mon host = 127.0.0.1:6789
auth cluster required = none
auth service required = none
auth client required = none
public network = 127.0.0.0/8
log to stderr = true
err to stderr = true
log to file = false
admin socket = /state/\$name.asok
pid file = /state/\$name.pid
[mon]
mon allow pool delete = true
[osd]
osd objectstore = bluestore
osd memory target = 536870912
osd crush update on start = false
osd pool default size = 3
osd pool default min size = 2
bluestore block create = false
bluestore block db create = false
bluestore block wal create = false
EOF

ceph_cmd() { timeout -k 2 30 ceph -c "$config" "$@"; }
if [[ ! -d "$state/mon/store.db" ]]; then
  monmaptool --create --fsid "$fsid" --add mon0 127.0.0.1 "$state/monmap"
  ceph-authtool --create-keyring "$state/mon.keyring" --gen-key -n mon. --cap mon 'allow *'
  ceph-mon -c "$config" --no-mon-config -i mon0 --mon-data "$state/mon" \
    --mkfs --monmap "$state/monmap" --keyring "$state/mon.keyring"
fi
ceph-mon -c "$config" --no-mon-config -i mon0 --mon-data "$state/mon" \
  --foreground --setuser root --setgroup root &
children+=("$!")
ready=false
for _ in {1..60}; do
  if timeout -k 2 3 ceph -c "$config" status >/dev/null 2>&1; then ready=true; break; fi
  sleep 1
done
if [[ $ready != true ]]; then echo 'Monitor did not become ready' >&2; exit 1; fi
ceph_cmd mon enable-msgr2

if [[ ${CETO_LAB_MANAGER:-0} == 1 ]]; then
  mkdir -p "$state/mgr"
  ceph-mgr -c "$config" --no-mon-config -i mgr0 --mgr-data "$state/mgr" \
    --foreground --setuser root --setgroup root &
  children+=("$!")
fi

# Real device tests are confined to the marked QEMU guest. The default lab keeps
# its sparse-file backing and never loads host modules or maps host devices.
devices=()
if [[ -n ${CETO_OSD_DEVICES:-} ]]; then
  [[ $(cat /etc/ceto-e2e-guest) == CETO-QEMU-LAB-v1 ]]
  [[ $(cat /sys/class/dmi/id/product_name) == 'Ceto integration VM' ]]
  grep -Eq '(^| )ceto.e2e=[a-f0-9]{32}( |$)' /proc/cmdline
  IFS=, read -ra devices <<< "$CETO_OSD_DEVICES"
  [[ ${#devices[@]} == 3 ]]
  for device in "${devices[@]}"; do [[ -b $device ]]; done
  [[ ${devices[0]} != "${devices[1]}" && ${devices[0]} != "${devices[2]}" && ${devices[1]} != "${devices[2]}" ]]
fi

for id in 0 1 2; do
  directory=$state/osd-$id
  mkdir -p "$directory"
  if [[ ! -f "$directory/ready" ]]; then
    if [[ ! -f "$directory/ceto-osd-uuid" ]]; then
      cat /proc/sys/kernel/random/uuid > "$directory/ceto-osd-uuid"
    fi
    osd_uuid=$(cat "$directory/ceto-osd-uuid")
    ceph_cmd osd new "$osd_uuid" "$id"
    if ((${#devices[@]})); then
      ln -s "${devices[$id]}" "$directory/block"
    else
      if [[ ! -e "$directory/data" ]]; then truncate -s "${OSD_SIZE:-8G}" "$directory/data"; fi
      ln -sfn data "$directory/block"
    fi
    ceph-osd -c "$config" --no-mon-config -i "$id" --osd-data "$directory" \
      --osd-uuid "$osd_uuid" --mkfs --setuser root --setgroup root
    touch "$directory/ready"
  fi
  if ((${#devices[@]})); then [[ $(readlink "$directory/block") == "${devices[$id]}" ]]; fi
  ceph_cmd osd crush add "osd.$id" 0.008 root=default "host=lab-host-$id"
  ceph-osd -c "$config" --no-mon-config -i "$id" --osd-data "$directory" \
    --foreground --setuser root --setgroup root &
  children+=("$!")
done

if ! ceph_cmd osd pool ls --format json | python3 -c 'import json,sys; sys.exit("rbd" not in json.load(sys.stdin))'; then
  ceph_cmd osd pool create rbd 8 8
fi
ceph_cmd osd pool set rbd size 3
ceph_cmd osd pool set rbd min_size 2
ceph_cmd osd pool set rbd pg_autoscale_mode off
ceph_cmd osd pool application enable rbd rbd
rbd -c "$config" pool init rbd
touch "$state/lab-ready"
if ((${#devices[@]})); then
  echo "BlueStore/RBD ready on explicit guest devices: ${devices[*]}"
else
  echo 'BlueStore/RBD baseline ready on sparse files.'
fi
wait -n "${children[@]}"
exit 1
