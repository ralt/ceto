---
---
# PostgreSQL through Ceto, Ceph and RBD

Run a real database through the complete storage path, then compare it with the
same Ceph configuration using ordinary local disks:

```text
PostgreSQL -> ext4 -> kernel RBD -> three replicated BlueStore OSDs
                                      |-> direct: sparse local disks
                                      |-> Ceto: native ublk -> local block-device cache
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

The guest defaults to 12 vCPUs and 8 GiB RAM and a 40 GiB sparse disk. Allow roughly
20 GiB of host disk for the initial build and run, with additional space for
retained attempts. The script requires KVM and fails if it is unavailable;
emulated CPU timings would be misleading. It uses the running host's kernel
inside the guest without changing the host's modules or devices.

The root image uses a digest-pinned Debian base and a complete explicit package
list in `docker/integration/guest-packages.lock`. Debian repositories must still
carry those package versions. Ceph, PostgreSQL and Azurite images are digest
pinned; the locally built tools image is recorded by content ID. The run records
the QEMU/kernel versions, source hashes and image IDs. `--vcpus` controls CPU
allocation; it cannot exceed the host CPU affinity. Phase reports include
aggregate and per-vCPU utilization, IO wait, steal time and CPU/IO pressure.
Guest and host `vmstat` logs retain samples throughout the comparison. Lisp dependencies come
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
through native ublk and uploads 1 MiB offset chunks to a filesystem-backed Azurite
instance in the guest. The engine's default chunk size remains unchanged.

Each Ceto OSD has a private 128 MiB loop block device backed by an owned sparse
fixture. Its explicit 1,024-slot limit supplies 64 MiB of payload cache plus
4 MiB of mapping metadata. Dirty slots share that payload cache. This exercises
the actual block-device ioctl/flush backend; regular-file cache devices are used
only by the separate component tests.

Each OSD has two upload workers and a separately bounded 1 MiB/1,024-entry catalog
metadata cache. Use `--catalog-cache-bytes 0` for a separate metadata comparison.
PostgreSQL 16 has a 128 MiB memory limit and 4 MiB shared buffers, with data
checksums, fsync, synchronous commit and full-page writes enabled in both modes.
Autovacuum is disabled for these short runs.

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
counts are dispatched attempts rather than billing records. Cache-hit counters track application reads; upload snapshots do not add heat. SQL balance sums and history counts must agree with the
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
See [validation](../notes/validation-evidence.md) for measured runs and retained evidence.

The native ublk frontend uses a libublksrv/liburing bridge to send bounded
requests to the Lisp engine without a socket transport. All tests retain the
same cache, sector size, replication and durability settings.

## Diagnose read and local-commit costs

Read phases use 200 queries; write controls default to 1,000 transactions
(`--write-transactions`, 200–2,000). The hot-set read repeats after another guest
OS page-cache drop so residual remote misses remain visible in the report.

After a successful `--scales 1 10` run, reuse its original private VM and large
PostgreSQL datasets without repeating database initialization:

```sh
./scripts/diagnose-postgresql.sh artifacts/integration/<run-id>
```

The VM must be stopped first. The runner resumes its original disk, machine
identity and cache paths. It refuses to recreate missing resumed volume state.
It snapshots current source into a new hidden directory, preserves every result
and stops the VM afterward. No cache is copied to another machine or path.

The diagnostic runs 200 seeded SQL queries/transactions per case. Read cases
aggregate 4,096-account ranges with Zipf locality. PostgreSQL uses 4 MiB shared
buffers, and measured reads must leave those buffers, reach kernel RBD and, for
Ceto, reach the Ceto session API. A smaller eight-range hot set is primed on SSD;
its object request counts are reported rather than assumed to be zero.

Warm transaction controls compare uploads running, stopped and running again.
The stopped interval is bounded to 200 transactions with the existing dirty-space
budget enforced. Uploads resume and drain afterward. Balance/history checks and
database restart verification remain required. Separate CPU-profile passes and
a local-only file/cache component test explain costs without mixing profiler
TPS into the headline measurements. PostgreSQL IO timing and kernel block
counters distinguish buffer misses from requests that reached storage.

To repeat only the local file/cache measurement while leaving the storage
services stopped:

```sh
./scripts/diagnose-postgresql.sh artifacts/integration/<run-id> --component-only
```

Diagnostics require a fresh version-2 cache fixture; there is no legacy-format
migration. Source hashes are recorded. The retained databases receive additional
transactions, so repeated diagnostics are not bit-identical replay.
See [public benchmark guidance](benchmarks.md) for workload expectations and
[engineering notes](../notes/postgresql.md) for measurements and investigation.

## Write concurrency experiments

Run a local sweep of bounded write workers, queue depth, mapping-cache entries,
upload workers and PostgreSQL clients:

```sh
./scripts/benchmark.sh --write-sweep --duration 20
```

This uses the original one-branch, 22 MiB database and verifies SQL balances,
history and restart recovery. Its shared SQL rows can limit application
concurrency. To compare a larger database with ten branches and an explicitly
bounded hot account set, reuse the exact retained private VM (replace the path
with the fixture printed by the first command):

```sh
./scripts/diagnose-postgresql.sh artifacts/integration/FIXTURE_ID \
  --write-sweep --write-scale 10 --hot-accounts 100000 --duration 20
```

Add `--focused-upload` to compare immediate uploads and fixed 100/250 ms
coalescing windows with four/eight SQL clients. Every phase records both timed
TPS and TPS including its final upload drain. These are separate workloads from
the one-client full-account reference; compare matching configurations and SQL
client counts. Reconfiguration stops PostgreSQL, unmaps RBD and stops Ceph before
replacing the ublk frontends. It resumes the original private cache identity,
never a copied cache. Profiles run separately from timed phases.

## Read regression

```sh
./scripts/benchmark.sh --read-regression
```

This creates a private VM and compares direct and Ceto-backed Ceph OSDs using
one PostgreSQL read client, the 157 MiB database and 64 MiB Ceto payload caches.
It repeats the existing 200-query range workload across the larger database,
then primes an eight-region hot set. Three idle and five concurrent-writer
batches each drop the guest OS page cache before timing. Every measured batch
must show PostgreSQL buffer misses and kernel RBD reads; Ceto batches must also
record frontend read bytes. BlueStore RAM caching stays enabled: a read it
satisfies without Ceto IO is a valid result. Priming passes may correctly remain
in the guest page cache. Add `--force-backend` only for a separate control that
clears BlueStore caches before hot batches and requires positive Ceto read bytes.

Idle Ceto batches run with uploads stopped and must make zero provider requests.
A separate one-client SQL writer runs for 60 seconds at a target 25 transactions
per second during the active measurements. The writer must remain alive through
each active batch, and provider PUTs must overlap the active read measurements
as a group. Active IO counters include both readers and the background writer.
Writer transactions are included in balance/history and database-restart checks.
