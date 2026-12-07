---
---
# PostgreSQL through Ceto, Ceph and RBD

Run a real database through the complete storage path, then compare it with the
same Ceph configuration using ordinary local disks:

```text
PostgreSQL -> ext4 -> kernel RBD -> three replicated BlueStore OSDs
                                      |-> direct: sparse local disks
                                      |-> Ceto: kernel NBD -> local journal/cache
                                                          -> object storage
```

All block devices, module loading, formatting and mounting happen inside a
private KVM guest. The host supplies Docker for building the guest, QEMU/KVM,
read-only source files and ordinary disk-image files. The existing container-only
lab remains available separately.

## Run locally

Requires Linux with readable `/boot/vmlinuz-$(uname -r)` and matching
`/lib/modules/$(uname -r)`, access to `/dev/kvm`, Docker Engine/Compose, QEMU
(`qemu-system-x86_64`, `qemu-img`), Python 3.12+ and OpenSSH clients. Install the
locked Lisp dependencies first and build the existing lab tools image:

```sh
./scripts/deps.sh install
docker compose build tools
./scripts/benchmark.sh --duration 10 --scales 1 10
```

The guest has four vCPUs, 8 GiB RAM and a 40 GiB sparse disk. Allow roughly
20 GiB of host disk for the initial build and run, with additional space for
retained attempts. The script requires KVM and fails if it is unavailable;
emulated CPU timings would be misleading. It uses the running host's kernel
inside the guest without changing the host's modules or devices.

The root image uses a digest-pinned Debian base and a complete explicit package
list in `docker/integration/guest-packages.lock`. Debian repositories must still
carry those package versions. Ceph, PostgreSQL and Azurite images are digest
pinned; the locally built tools image is recorded by content ID. The run records
the QEMU/kernel versions, source hashes and image IDs. Lisp dependencies come
from the copied project-local `.qlot/` environment and committed Qlot lock.

The runner creates a new VM for every comparison, prints progress, exports the
JSON reports and SQL logs, then stops that VM. It retains its original private
disk, cache identity, source snapshot and logs under
`artifacts/integration/<run-id>/`. Reports live in `reports/report.json`.
Failed attempts are retained too. No unrelated containers or volumes are removed.
Do not move a dirty cache to another path or machine and treat it as recovered.

For guest inspection while a run is active:

```sh
python3 scripts/integration/vm.py ssh artifacts/integration/<run-id> 'docker ps'
```

The guest SSH listener binds host loopback and uses a fresh per-run key. The
optional Swank listener binds guest loopback at port 4005 during the Ceto mode.
The Ceph lab disables authentication; its network is confined to the guest.

## What the comparison measures

Both modes use Ceph 19.2.3, three 8 GiB BlueStore disks, eight PGs and a replicated
RBD pool with `size=3`, `min_size=2`. Logical sectors are 4 KiB and maximum requests
are 1 MiB. The direct mode uses sparse loop devices. Ceto supplies the three disks
through kernel NBD and uploads 1 MiB offset chunks to a filesystem-backed Azurite
instance in the guest. The engine's default chunk size remains unchanged.

Each OSD has two upload workers, a 64 MiB clean LFU cache and a separately bounded
1 MiB/1,024-entry catalog metadata cache. Use `--catalog-cache-bytes 0` to disable
the metadata cache for a separate comparison. Bootstrap permits
1 GiB of journal backlog; timed workloads use a 64 MiB backlog limit. Metadata
admission remains separately capped. PostgreSQL 16 has a 128 MiB memory limit,
16 MiB shared buffers, data checksums, fsync, synchronous commit and full-page
writes enabled in both modes. Autovacuum is disabled for these short runs.

Scale 1 is approximately 23 MiB and scale 10 approximately 160 MiB; the report
records actual database sizes. Both execute a TPC-B-style transaction: account,
teller and branch updates plus a history insert. Account selection uses Zipf
locality (1.1), with a fixed seed and one client. This is a real SQL workload with
locality, not a random-block throughput test. It is not a certified TPC benchmark.

Before each cold phase the harness checkpoints and stops PostgreSQL, unmounts
and unmaps its RBD image, stops Ceph, drains already-flushed Ceto data and empties
the clean and metadata caches. It drops the **guest's** page cache, then starts the stack again.
The warm phase follows immediately. Kernel FLUSH comes from the real storage
stack; the observer never flushes sessions to make uploads progress.

Results include TPS, per-transaction p50/p95/p99 latency, PostgreSQL block reads
and buffer hits, Ceto request/byte counters, cache hits/misses/evictions and
upload-drain time. Provider byte totals count successful API payloads; request
counts are dispatched attempts rather than billing records. Cache hits include
application reads and upload merges. SQL balance sums and history counts must agree with the
completed transactions and survive a PostgreSQL restart.

## How to read the results

These short runs establish functionality and expose large costs. Use longer
runs and repeated comparisons before drawing capacity or sustained-throughput
conclusions. The modes execute sequentially, so order and shared-host activity
can affect timings.

Database size alone does not establish the active working set. PostgreSQL
buffers, filesystem caches, Ceph caches and the skewed access distribution can
hide reads from Ceto. Compare observed database reads and Ceto misses alongside
TPS; a larger database can still have a small hot set. Cache budgets apply per
OSD, while Ceph stores three replicas and adds its own metadata and write traffic.

Azurite on the same VM does not reproduce WAN latency, cloud throttling, billing
or remote failure modes. The three logical Ceph hosts share one physical machine.
Orderly database restart checks do not prove power-loss or machine-loss recovery.
See [validation](validation.md) for measured runs and retained evidence.

The harness uses [libnbd](https://libguestfs.org/libnbd.3.html) to negotiate block
constraints, then passes the connected socket to the Linux NBD driver; Python
is outside the data path. Debian nbd-client 3.26.1 does not request the block-size
information Ceto requires. RBD mapping uses
[`noudev`](https://docs.ceph.com/en/latest/man/8/rbd/) because the guest's Ceph
container does not run the host udev rules.
