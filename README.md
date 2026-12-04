# Ceto

Ceto stores your volumes in object storage and uses local SSDs for fast access
to active data and incoming writes. It connects to Linux through NBD (Network
Block Device), so applications can use each volume like a regular disk.

Writes persist locally and upload in the background, so SSD capacity only needs
to cover active data and pending uploads. For example, a 1 TB volume could use
50 GB of local SSD, with the rest stored remotely, provided its active data and
pending uploads fit in that local space.

Ceph BlueStore is the first use case. Ceph replicates writes across OSDs, so if
a local SSD fails before its writes reach object storage, Ceph can recover from
the surviving replicas. Ceto preserves RBD, snapshots and clones too.

**Current state:** architecture and a real BlueStore/RBD baseline lab. The NBD
service, local journal and object-backed disk are not implemented yet.
The planned service uses Common Lisp on SBCL, with a native NBD server and
provider-neutral storage adapters. See the [feasibility results](docs/validation.md#sbcl-service-evaluation).

**Durability:** local SSD persistence on flush; asynchronous remote uploads.
Losing a dirty local disk fails the volume; redundancy and recovery belong to
the consumer, initially Ceph. Ceto does not replicate journals or silently attach
stale remote images.

Read [the architecture](docs/architecture.md) for the design and tradeoffs, and
[the design notes](docs/design-notes.md) for protocol constraints and milestones.
The [alternatives comparison](docs/alternatives.md) covers s3backer, GlideFS and
ZeroFS against the same durability requirements.

## Run the development lab

Requires Linux, Docker Engine and Docker Compose. No host block devices,
privileged containers or host NBD kernel module are required for this baseline.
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

Ceph and the emulators currently run independently. No RBD data is uploaded to
either emulator. Future integration tests will replace the sparse-file backing
with NBD devices supplied by ceto.

The first implementation milestone is volume identity, writer fencing, dirty
markers and journal recovery. The evaluation prototypes are separate from the
lab; no Ceto service implementation ships here yet.

See [stress testing](docs/stress-testing.md) for seeds, longer runs, failure
fixtures and reports. Image digests and Python dependencies are pinned.
