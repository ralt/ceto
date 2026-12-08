# PostgreSQL engineering notes

The initial measurements below used one shared 4-vCPU, 8-GiB VM for Ceph,
PostgreSQL, Ceto and Azurite. They do not isolate storage-engine cost from CPU
contention. A 12-vCPU rerun with CPU utilization and pressure telemetry follows.

## Why writes can be slower with uploads stopped

Direct Ceph submits local block IO directly. Ceto adds kernel NBD/socket
transport, worker wakeups and copies, then a serialized cache-device cursor.
Every touched 64-KiB slot reads and validates a 4-KiB mapping record, writes the
payload, and encodes/writes that mapping again. A small overwrite therefore has
extra IO and codec work even when no object request is needed. The slot table is
bounded in RAM, but the per-sector sequence records are still reread on writes.

In the original 200-transaction upload-off control, the three sessions together
recorded 1,927 write calls and 1,887 flush calls. Of those flush calls, 28 were redundant and 1,859 performed device syncs. BlueStore can emit several local IOs
per SQL commit; Ceto adds overhead on those IOs while retaining BlueStore
and RocksDB underneath. The local-only component is insufficient to attribute
the remaining whole-stack penalty to any single layer.

## Why background uploads interfere

Foreground writes do not wait for a provider response. Uploads nevertheless use
CPU for checksums and codecs, SSD bandwidth for snapshot reads/prepared files,
and filesystem sync bandwidth for prepared jobs and catalog publication. They
also acquire the session/device locks for local snapshots and clean-state
updates. Publication syncs and network work run outside foreground write locks.
An upload still makes the same hardware busier and can lengthen foreground
flushes. On a shared filesystem, flush contention extends beyond Ceto mutexes.

This lab also runs Azurite on the same VM and physical backing disk. The 4-vCPU
on/off/on result therefore conflates upload work, emulator work and host IO
competition. It demonstrates interference in that setup, not its exact production
magnitude or a proof that NBD is the main cause. A larger CPU allocation and
utilization/pressure data are needed before attributing the slowdown.


Ceto's local storage engine now writes directly into a block-device cache.
A flush syncs payloads and mapping metadata together. Local reads use requested
ranges instead of hashing entire cached objects. See [the architecture](../docs/architecture.md)
and [persistence details](../docs/persistence.md) for the integrity choices.

## Full-stack transaction results

A fresh run on 2026-12-07 passed all four cases, including SQL balance/history
checks and PostgreSQL restart verification. Both modes use Ceph 19.2.3 with
three BlueStore OSDs and replicated RBD. PostgreSQL 16 runs one seeded client
with Zipf locality, 4 MiB shared buffers and durability enabled. Each phase lasts
10 seconds. Ceto has 64 MiB of payload cache per OSD and two upload workers.

| Database size | Direct Ceph cold / warm TPS | Ceto cold / warm TPS | Warm slowdown |
| --- | ---: | ---: | ---: |
| 22 MiB | 410 / 418 | 68 / 81 | 5.2× |
| 157 MiB | 470 / 480 | 32 / 52 | 9.2× |

Ceto remains substantially slower on this write-heavy workload. Warm p95 latency
was 27 ms for the smaller database and 43 ms for the larger one, versus about
3 ms for direct Ceph. Cold Ceto p99 reached 140 ms and 330 ms respectively.

The larger database also produces more observed cache pressure. In its warm
phase Ceto recorded 248 missing local sectors and 603 slot evictions across the
three OSDs; the smaller warm phase issued no Ceto reads. Database size alone is
not a measurement of the hot set, and the two modes complete different numbers
of transactions in these timed phases. These counts are observations, not an
aligned cache-hit-rate comparison.

The larger warm phase dispatched 868 GETs and 279 PUTs, transferring about
581 MiB down and 279 MiB up. That interval includes background work and must not
be read as a per-transaction billing estimate. Replacing 1 MiB objects after
small changes creates substantial transfer and CPU work even though foreground
writes stay local.

Runtime and harness snapshots match commit `2821d5c`. Retained receipt:
`artifacts/integration/ddd579540392474db4b00d2cb42db9e4/reports/report.json`.
The [reproduction guide](../docs/integration.md) describes the lab.

## Read and write diagnostics

All ten diagnostic cases passed on the same retained VM, with 200 seeded SQL
operations per case. Read cases exceeded 128 PostgreSQL block reads and reached
kernel RBD; Ceto's cases also recorded NBD session reads. Both modes passed
balance/history checks and PostgreSQL restart verification with fsync,
synchronous commit, full-page writes and data checksums enabled.

| SQL read workload | Direct Ceph queries/sec | Ceto queries/sec |
| --- | ---: | ---: |
| Broad ranges, cold | 399 | 16 |
| Broad ranges, warm | 980 | 91 |
| Primed eight-region hot set, OS page cache dropped | 1,616 | 1,359 |

The primed case has a much smaller gap: Ceto delivers 84% of direct throughput.
It is **not an all-hit SSD measurement**: Ceto still fetched ten remote objects
(10 MiB) and made no PUTs. It recorded 2,214 PostgreSQL block reads, 52 kernel
RBD reads and 53 Ceto read calls. The direct case recorded 2,347 PostgreSQL block
reads and 76 kernel RBD reads. These are SQL queries with locality, not raw disk
IOPS, and the two paths did not perform identical physical IO.

The broader warm case still had 2,583 missing local sectors and 1,108 evictions,
with 172 GETs and 22 PUTs. Its slowdown includes remote misses and publication
work; it cannot be used to judge the cost of a local cache hit.

### Writes and uploads

| Warm write control | Transactions/sec | p50 / p95 latency |
| --- | ---: | ---: |
| Direct Ceph | 639 | 1.5 / 2.2 ms |
| Ceto, uploads on | 102 | 8.7 / 19.3 ms |
| Ceto, uploads off | 256 | 3.1 / 9.2 ms |
| Ceto, uploads resumed | 97 | 8.0 / 21.9 ms |

All four controls recorded **zero PostgreSQL block reads**. Stopping uploads
raises Ceto throughput about 2.5×; resuming them restores the slower behavior.
This implicates shared upload/publication resources, rather than application
read misses, in much of the remaining write penalty. Upload-off is a short,
bounded diagnostic, not a sustainable operating mode. It still made one remote
GET for a lower-level read and no PUTs.

The local-only component test overwrote 4 KiB and flushed it 200 times. A direct
file needed **0.30 ms per operation**; Ceto's regular-file test device needed
**0.44 ms**, with exactly **200 device syncs**. Both files were preconditioned
outside timing. This excludes NBD, Ceph and uploader work, and uses one guest
filesystem; it is not raw SSD latency. The three-sync foreground protocol has
been removed, but the full stack still adds serialization and IO overhead.

### What the profiles show

A separate write profile collected 913 CPU samples. SHA-256 compression accounted
for 24% of self samples, CRC32 for 8%, and another Ironclad compression routine
for 6%. Catalog entry decoding accounted for 18% inclusive samples; these
inclusive percentages overlap and must not be added. Hashing, repeated catalog
processing and codec allocation remain substantial background costs.

The read profile collected only 86 samples and included remote misses. Most
sampled work was in backing-read/download validation, so it does not establish a
CPU bottleneck in pure local hits. Profiling ran separately; its TPS is excluded
from the tables.

The evidence points toward reducing repeated chunk processing, catalog scans and
publication contention before attributing the large write gap to the kernel
frontend. A frontend comparison still needs an isolated, matched experiment.

Diagnostic receipt, relative to the repository:
`artifacts/integration/ddd579540392474db4b00d2cb42db9e4/share/.diagnostics/4ebd9e5731ea4a218628835a17a154c7/reports/report.json`.
The same directory contains transaction logs and separate CPU profiles.

## Costs that remain relevant

The foreground path has no object-storage requests. The uploader still shares
CPU, device bandwidth and bounded local snapshot locks with foreground IO.
Conditional publication and the sorted disk catalog add background work. The
current read/publication gate can delay a cache miss while uploads are active.

The local Azurite emulator shares the guest's CPU and filesystem. Upload-on/off
results include that resource competition and cannot directly predict off-host
cloud performance. Short runs on one physical host establish local behavior,
not sustained production capacity or machine-loss durability.
