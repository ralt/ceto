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

**Current state:** a Common Lisp persistence library and a real BlueStore/RBD
baseline lab. The library implements local identities, exclusive cache locking,
checksummed journal records, flush/replay and coherent reads of accepted writes.
The dirty-marker interface has memory, S3, Azure Blob Storage and GCS backends.
The cloud adapters provide bounded object reads, conditional writes and
version-checked ranges. Sessions can resume a matching dirty journal on the same
host and cache path; cross-host takeover and distributed fencing are unsupported.
A native Unix-socket NBD server connects READ, WRITE and FLUSH to this library;
an offset-chunk uploader merges durable writes locally, replaces objects at stable
keys, serves remote reads and reclaims published journal prefixes. An optional
[aging LFU cache](docs/clean-cache.md) keeps clean chunks on SSD with independent
disk and RAM limits. Clean detach remains unfinished. See the
[NBD interface](docs/nbd.md), [S3 primitives](docs/s3.md),
[Azure/GCS adapters](docs/cloud-adapters.md), [offset-based chunks](docs/chunks.md),
[live inspection and usage estimates](docs/operations.md),
[persistence protocol](docs/persistence.md) and [validation results](docs/validation.md).

**Durability:** local SSD persistence on flush; asynchronous remote uploads.
Losing a dirty local disk fails the volume; redundancy and recovery belong to
the consumer, initially Ceph. Ceto does not replicate journals or silently attach
stale remote images.

Read [the architecture](docs/architecture.md) for the design and tradeoffs, and
[the design notes](docs/design-notes.md) for protocol constraints and milestones.
The [alternatives comparison](docs/alternatives.md) covers s3backer, GlideFS and
ZeroFS against the same durability requirements.

## Connect from Emacs

Run `./scripts/deps.sh install`, then `./scripts/repl.sh`. Connect with
`M-x slime-connect` to `127.0.0.1:4005` (SLIME 2.30). This starts a live Lisp
environment; volume attachment is still configured through the library API.
See [live operations](docs/operations.md) for SSH forwarding, statistics and
cost estimates.

## Run the persistence tests

Requires Linux, SBCL (tested with 2.5.2), Python 3, Git, curl, tar, sha256sum
and the system OpenSSL runtime libraries.
Dependencies are installed project-locally with Qlot; no global Quicklisp install
is needed. Docker and a kernel NBD device are not needed.

```sh
./scripts/deps.sh install
./scripts/test-lisp.sh
```

This runs seeded byte-model, corruption, capacity and ownership tests, followed
by separate-process SIGKILL tests at persistence boundaries. Fixtures and reports
are retained under `artifacts/persistence/` and `artifacts/crash/`, including
failed runs. Compilation caches default to `/tmp/ceto-lisp-cache` (override with
`CETO_LISP_CACHE`). Tests use the installed `.qlot/` environment through ASDF;
they do not install or update dependencies. FiveAM is only a test dependency.

`scripts/deps.sh` bootstraps checksum-pinned Qlot 1.8.4 under ignored
`artifacts/.tools/`; its bundled Quicklisp client is version `2021-02-13`.
`qlfile` selects the Quicklisp `2024-10-12` distribution, and the committed
`qlfile.lock` freezes that complete distribution, including transitive libraries.
YASON, used for GCS JSON metadata, comes from that same pinned distribution.
ZS3 is pinned separately to a Git revision, with a reviewed project-local patch
applied by `scripts/deps.sh`. The main `ceto` ASDF system preloads every runtime
dependency for a future application image; FiveAM remains test-only.
Installed libraries live in ignored `.qlot/`. Your global Quicklisp is untouched.

For a full snapshot update, change the date in `qlfile`, then run:

```sh
./scripts/deps.sh update
./scripts/test-lisp.sh
git diff -- qlfile qlfile.lock
```

Qlot also supports per-library overrides in `qlfile`, such as
`ql ironclad :latest`, followed by `./scripts/deps.sh update ironclad`.
Review and commit updates after the Ceto suite passes. SBCL and system libraries
are outside this Lisp dependency lock.

Start a project-local REPL:

```sh
./scripts/deps.sh exec sbcl --no-sysinit --no-userinit
```

Then, from the repository root:

```lisp
(asdf:load-asd (truename "ceto.asd"))
(asdf:load-system :ceto/tests)
(asdf:test-system :ceto)
(fiveam:run! 'ceto/tests::geometry) ; or any named test, with fresh retained fixtures
```

The ASDF test operation runs the FiveAM suite. The shell command also runs the
separate Python-controlled SIGKILL tests.

Run the separate userspace NBD harness with libnbd installed (`libnbd0` on Debian):

```sh
./scripts/test-nbd.sh
```

This exercises the actual journal/session implementation through a private Unix
socket, including write backpressure, protocol errors and crash recovery. It does
not attach host block devices. See [NBD operations and limits](docs/nbd.md).

For the S3 adapter tests, start only the existing S3 emulator:

```sh
docker compose up -d s3mock
./scripts/test-s3.sh
```

These exercise object operations, dirty-session claims, offset-chunk publication
and remote reads over HTTP. Azure/GCS have their own
[local adapter harness](docs/cloud-adapters.md#local-verification-and-dependency-choices). See [S3 operations](docs/s3.md).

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

The first implementation milestone is in progress: volume identity, writer
fencing, dirty markers and journal recovery. The persistence library is separate
from both the evaluation prototypes and the Ceph lab. Its native NBD server is
tested in userspace; the Ceph lab still uses sparse files directly.

See [stress testing](docs/stress-testing.md) for seeds, longer runs, failure
fixtures and reports. Image digests and Python dependencies are pinned.

## License

GNU GPL version 3 only (`GPL-3.0-only`). See [LICENSE](LICENSE).
