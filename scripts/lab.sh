#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
compose() { docker compose "$@"; }
case "${1:-help}" in
  up) compose up -d --wait --wait-timeout 240 ceph s3mock azurite ;;
  smoke)
    compose exec -T ceph bash /lab/scripts/rbd-smoke.sh
    compose run --rm --build tools s3
    compose run --rm tools azure
    ;;
  status) compose exec -T ceph ceph -c /state/ceph.conf status ;;
  stress)
    options=()
    if [[ ${STRESS_KEEP:-0} == 1 ]]; then options+=(--keep); fi
    compose exec -T ceph python3 /lab/scripts/rbd-stress.py \
      --seconds "${STRESS_SECONDS:-60}" --workers "${STRESS_WORKERS:-4}" \
      --image-mib "${STRESS_IMAGE_MIB:-64}" --seed "${STRESS_SEED:-20261204}" \
      --verify-every "${STRESS_VERIFY_EVERY:-100}" \
      --snapshot-every "${STRESS_SNAPSHOT_EVERY:-500}" "${options[@]}"
    ;;
  stress-verify)
    compose exec -T ceph python3 /lab/scripts/rbd-stress.py --verify-run "${2:?provide a run ID}"
    ;;
  stress-clean)
    compose exec -T ceph python3 /lab/scripts/rbd-stress.py --cleanup-run "${2:?provide a run ID}"
    ;;
  restart-stress) ./scripts/restart-stress.sh ;;
  logs) compose logs --tail 100 "${@:2}" ;;
  down) compose down ;;
  restart-check)
    compose exec -T ceph bash /lab/scripts/persistence-check.sh seed
    compose restart ceph
    compose up -d --wait --wait-timeout 180 ceph
    compose exec -T ceph bash /lab/scripts/persistence-check.sh verify
    ;;
  *) echo 'Usage: scripts/lab.sh up|smoke|stress|stress-verify RUN|stress-clean RUN|restart-stress|status|logs [service]|restart-check|down' ;;
esac
