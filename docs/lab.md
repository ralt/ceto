---
---
# Container lab

Requires Linux, Docker Engine and Docker Compose. No host block devices,
privileged containers or host block-device kernel modules are required for this baseline.
Allow several GiB for downloaded images and roughly 2 GiB RAM for Ceph.

```sh
./scripts/lab.sh up
./scripts/lab.sh smoke
./scripts/lab.sh restart-check
./scripts/lab.sh stress
RESTART_CYCLES=10 ./scripts/lab.sh restart-stress
./scripts/lab.sh status
./scripts/lab.sh down
```

`up` starts one monitor and three genuine BlueStore OSDs, each using an 8 GiB
sparse file, plus Moto and Azurite. The three OSDs have distinct logical CRUSH
hosts and a replicated RBD pool (`size=3`, `min_size=2`). All run on one physical
Docker host. Sparse capacity is not preallocated, but writes consume real space.

`smoke` writes an RBD image, snapshots it, clones it, overwrites the original and
checks that the snapshot and clone retain the original bytes. It also checks
create-if-absent, range reads and conditional updates on both storage emulators.
Only its own uniquely named fixtures are removed.

`restart-check` creates a known RBD payload, restarts the monitor and every OSD,
and verifies the payload. On failure it preserves the fixture for investigation;
verification can be retried with
`docker compose exec -T ceph bash /lab/scripts/persistence-check.sh verify`.
This verifies retained-volume restart persistence, not cache-loss recovery.

Data lives in project-scoped Docker named volumes. `down` preserves it. To delete
ONLY this lab's data intentionally, run `docker compose down --volumes`.

## Inspect

```sh
docker compose exec ceph ceph -c /state/ceph.conf status
docker compose exec ceph ceph -c /state/ceph.conf osd tree
docker compose exec ceph ceph -c /state/ceph.conf osd metadata
docker compose exec ceph rbd -c /state/ceph.conf ls rbd
docker compose exec ceph bash -c 'du -h /state/osd-*/data'
docker compose exec ceph bash -c 'ls -lh /state/osd-*/data'
./scripts/lab.sh logs ceph
```

Moto API: `http://127.0.0.1:19000`. Public lab credentials: `ceto-lab` /
`ceto-development-only`. Azurite Blob: `http://127.0.0.1:11000/ceto`.
Moto is an in-memory S3 API mock and loses its state when restarted.
Its credentials are placeholders, not enforced authentication. Azurite persists
to a named volume; its custom account/key are in `compose.yaml`. Emulator ports bind only localhost.
Ceph authentication is disabled only for this isolated lab; its ports are not
published. A manager is deliberately omitted, so `HEALTH_WARN` is expected and
`ceph -s` PG/capacity statistics may show zero; use direct OSD/pool queries.

This container-only baseline keeps Ceph and the emulators independent. For the
complete kernel ublk → Ceto → Ceph → RBD → PostgreSQL path, use the separate
[VM integration harness](integration.md). Its baseline also runs a manager and
uses loop devices; the container lab above keeps its original sparse-file setup.

See [stress testing](stress-testing.md) for seeds, longer runs, failure fixtures
and reports. Image digests and Python dependencies are pinned.
