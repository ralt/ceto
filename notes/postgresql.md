# PostgreSQL engineering notes

After verification, bulky VM disks/cache payloads and source/dependency copies
were removed at the user's request. The reports, profiles, logs and source hashes
cited below remain; old VM-resumption instructions describe historical fixtures.
See `notes/validation-evidence.md` and `artifacts/validation/cleanup.json`.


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

For an existing offset object, `prepare-chunk` fetches the old body, while
`publish-prepared-chunk` reads the current body again before its conditional PUT.
`%upload-chunk-slot` also checks the volume head. Steady replacements therefore
can dispatch roughly two full-body GETs and one head GET per PUT. Each download
and replacement requires integrity/codec work. A worker wakes promptly on writes;
local coalescing combines writes already present, but does not impose a batching
window. Small, frequent updates can repeatedly process a 1-MiB chunk. These are
current implementation costs, not a requirement of local-flush durability.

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

## 12-vCPU follow-up, 2026-12-08

The full four-case matrix passed with 12 vCPUs, unchanged 8 GiB RAM and cache
budgets, and 30-second transaction phases. This changes both CPU allocation and
measurement duration relative to the earlier run, so it is not an isolated CPU
scaling experiment. The engine is unchanged. The source snapshot and its hashes
are retained with the fixture.

| Mode / scale | Cold TPS | Warm TPS | Cold CPU busy / idle / IO wait | Warm CPU busy / idle / IO wait |
| --- | ---: | ---: | --- | --- |
| direct / 1 | 314.34 | 444.64 | 8.0% / 64.9% / 27.0% | 9.6% / 61.9% / 28.5% |
| direct / 10 | 457.28 | 345.51 | 9.2% / 61.8% / 28.9% | 7.3% / 63.6% / 29.0% |
| ceto / 1 | 109.64 | 116.90 | 31.1% / 34.7% / 34.0% | 31.8% / 31.9% / 36.2% |
| ceto / 10 | 51.74 | 86.97 | 31.6% / 47.5% / 20.7% | 34.0% / 39.5% / 26.4% |

Ceto CPU-pressure time was 0.77–1.37% of each phase and steal time was under
0.25%. There is aggregate CPU headroom. The IO wait and IO-pressure counters
remain substantial; they do not by themselves identify a particular mutex or
physical device as the cause. Per-thread bottlenecks are still possible even
with aggregate CPU capacity available.

All SQL consistency and restart checks passed. Receipt:
`artifacts/integration/4a0888abdaaf4e489eac6f65d0fd6a7b/reports/report.json`.
The fixture also contains host and guest vmstat samples and immutable source
hashes. The full read/write diagnostic rerun uses the original private VM.

### Matching 12-vCPU diagnostics

All ten diagnostic cases passed, including database integrity and restart checks.
The warm write controls all had zero PostgreSQL block reads and zero kernel RBD
reads. The stopped-upload control made zero provider GETs or PUTs.

| Write control | TPS | CPU busy / idle / IO wait | Device syncs | Aggregate session flush-call seconds |
| --- | ---: | --- | ---: | ---: |
| direct-writes | 630.56 | 9.9% / 70.0% / 20.1% | not collected | not collected |
| ceto-writes | 116.00 | 29.4% / 34.3% / 36.2% | 1812 | 3.368 |
| ceto-writes-upload-off | 290.12 | 13.0% / 57.3% / 29.6% | 1800 | 0.960 |
| ceto-writes-upload-on-warm | 118.08 | 30.0% / 32.6% / 37.2% | 1800 | 3.296 |

The stopped and resumed controls each performed 1,800 cache-device syncs for
200 SQL transactions. Aggregate session flush-call time increased from 0.96 s
to 3.296 s when uploads resumed, about 3.4×, despite aggregate CPU headroom.
Those times sum concurrent calls across three OSDs and include lock waits; they
are not SQL wall time or pure device-service latency. Upload count, shared IO
and snapshot locks have not been independently varied, so this does not isolate
the exact contribution of each.

The upload-off gap remains real: about 290 TPS versus 631 direct. The current
Ceto path adds per-request socket/worker overhead, payload copies, a serialized
cursor, and read/checksum/decode/rewrite of each touched 4-KiB mapping record.
The standalone file component measured 0.46 ms versus 0.30 ms direct for a 4-KiB
write and flush. Small costs repeat across several BlueStore operations per SQL
commit; the component does not quantify each one's share of the whole gap.

Primed SQL reads reached 1,201 queries/sec for Ceto and 1,072 direct. Ceto fetched
two objects and did no PUTs. Broad cold/warm reads were 9/42 queries/sec for Ceto
and 249/718 direct. Short measurements and unequal physical IO do not establish
a pure local-hit speedup. Remote misses and publication interference remain in
the broad cases.

Diagnostic receipt:
`artifacts/integration/4a0888abdaaf4e489eac6f65d0fd6a7b/share/.diagnostics/0e39c4a2b5a4469fa81ff0888bca83cc/reports/report.json`.
The directory contains SQL logs, source hashes and separate profiles. CPU
telemetry and all original fixture state are retained. The VM is stopped after
collecting the reports.

## Native ublk: first full workload run (2026-12-08)

The frontend changed to native ublk; the direct block-cache format, uploader,
64 MiB payload budgets and two upload workers per OSD stayed unchanged. A fresh
12-vCPU/8-GiB VM ran every phase for 30 seconds. All four SQL integrity and
restart checks passed. There was no competing test VM during timing.

| Mode | Database | Cold TPS | Warm TPS | Warm p95 / p99 ms |
| --- | --- | ---: | ---: | ---: |
| Local OSDs | 22 MiB | 382.03 | 478.78 | 2.67 / 3.60 |
| Ceto ublk | 22 MiB | 151.09 | 142.98 | 13.96 / 22.29 |
| Local OSDs | 157 MiB | 450.92 | 359.55 | 4.10 / 5.66 |
| Ceto ublk | 157 MiB | 74.74 | 99.20 | 16.86 / 135.56 |

Against the earlier NBD run, Ceto throughput increased by 38%/22% at scale 1 and
44%/14% at scale 10 (cold/warm). These are separate runs, not an isolated transport
experiment: the direct baseline also varied, especially scale-1 cold. Matched
alternating transport controls and upload-off diagnostics are needed before
attributing the entire difference to sockets.

Ceto phases used 38–43% aggregate CPU busy time, with 22–34% idle and 27–35% IO
wait; steal was 0.24–0.41%. The additional throughput also raised CPU utilization.
Aggregate idle capacity does not rule out serialized workers or shared-device
contention. The local object-store emulator still shares that physical IO path.

Receipt: `artifacts/integration/f7683a7a9a94493799c213c4452452b4/reports/report.json`.
The report records `frontend: ublk`, actual queue geometry, all SQL settings,
source hashes and kernel/CPU telemetry. Native library binaries are frozen with
the fixture source. The original guest is stopped with its dirty identity intact.

### Matched transport control

The same private cache device and Lisp engine ran NBD/ublk/ublk/NBD sequentially,
with no uploader, one client, aligned O_DIRECT and 1,000 operations per phase.
These are component controls, not database benchmarks or raw-SSD measurements.

| Frontend / round | Primed reads/s | Read p50 us | Write+flush/s | Write+flush p50 us |
| --- | ---: | ---: | ---: | ---: |
| NBD / 0 | 25,374 | 36.2 | 1,358 | 599 |
| ublk / 1 | 27,853 | 34.7 | 1,141 | 688 |
| ublk / 2 | 31,582 | 31.3 | 1,404 | 581 |
| NBD / 3 | 26,253 | 35.9 | 1,418 | 573 |

Read results favor ublk modestly. Write+flush variability exceeds any clear
frontend gain; the fsync and engine path remain in both cases. This does not
support attributing all of the PostgreSQL improvement to transport alone.

Receipt: `artifacts/integration/5db21d7732444acfaf439d07c6eb2884/transport-reports-e227a7589a3d4523896256a96f0e1b69/report.json`.

### ublk-only diagnostic iterations

The first 200-transaction native diagnostic passed all ten cases, but its primed
SQL read still made nine GETs and its write controls varied widely. That was not
a pure local-hit comparison. Receipt:
`artifacts/integration/f7683a7a9a94493799c213c4452452b4/share/.diagnostics/9b77b03b7c724471bd2e2069a45c40ba/reports/report.json`.

The harness now repeats the eight-region read after another guest OS page-cache
drop and uses 1,000 transactions per write control. An exploratory 12-case run
passed while host cleanup regression checks were also active. Its receipt is
`artifacts/integration/f7683a7a9a94493799c213c4452452b4/share/.diagnostics/1107ebb12c85405b9f287be66102ebfc/reports/report.json`;
those timings are not the published reference.

A final rerun with agent builds and tests finished passed all **12 cases**, SQL
balance/history checks, transaction counts and database restarts. It reused the
original private native VM and cache identity; no copied cache was attached.

| Control | Local OSDs | Ceto ublk |
| --- | ---: | ---: |
| Broad SQL ranges, cold (queries/s) | 241.69 | 21.86 |
| Broad SQL ranges, warm (queries/s) | 689.87 | 35.09 |
| Hot set, first measured pass (queries/s) | 1,089.23 | 296.86 |
| Hot set, repeated (queries/s) | 1,270.09 | 1,543.33 |
| Warm writes (TPS) | 447.65 | 112.43 |
| Uploads stopped (TPS) | — | 157.80 |
| Uploads resumed (TPS) | — | 79.17 |

The first hot-set pass made 29 GETs; the repeated pass made **zero GETs and PUTs**,
with 2,245 PostgreSQL block reads and 58 kernel RBD reads. Its median/p95/p99 query
latency was 0.50/0.89/2.92 ms. A single prime was insufficient to demonstrate SSD
hits: a few remaining remote misses dominated total time even though the typical
query was already fast. Repeating the measured hot set exposed that distinction.
Different physical IO and short read bursts still prevent a general speedup claim.

The upload-off and resumed write controls had no PostgreSQL or kernel RBD reads;
the stopped case also made no provider requests. It nevertheless remained below
the direct path, so socket removal has not eliminated engine/local-IO overhead.
The ordinary Ceto write control had three PostgreSQL block reads and four kernel
reads; do not describe all three write cases as read-free.

| Ceto write control | Cache-device syncs | Aggregate session flush-call seconds | CPU busy / idle / IO wait |
| --- | ---: | ---: | --- |
| Uploads on | 9,018 | 11.768 | 40.7% / 22.5% / 33.7% |
| Uploads off | 9,013 | 7.012 | 15.4% / 41.2% / 41.6% |
| Uploads resumed | 9,211 | 20.156 | 35.2% / 23.5% / 37.7% |

Flush-call time includes lock waits and sums overlapping calls across OSDs; it
is not pure hardware latency or SQL wall time. This longer diagnostic had
1.8–3.5% guest steal during writes, above the 30-second matrix's 0.24–0.41%.
Stopping agent work does not reserve the laptop against other host activity.
Controls of 1,000 transactions also exercise more accounts than the old
200-transaction controls; do not treat their TPS differences as a regression
caused by deleting unused NBD code.

The separate write profile collected 4,024 CPU samples: SHA-256 compression used
22.3% self time and CRC updates 6.6%; encoding/decoding and buffer copies also
remain visible. Upload preparation/publication and the emulator share CPU and
local IO with foreground requests. These samples do not measure mutex wait or
prove the wall-time gain from any one prospective optimization.

Re-reading BlueStore confirmed its transaction batching, redundant-flush skipping
and coordination between data flush and BlueFS/RocksDB commit. Ceto runs below
that work. Its own changed cache still needs a durable flush; removing that flush
would weaken the consumer's contract. The next performance targets are repeated
chunk fetch/hash/encode work and serialized cache metadata IO, with equivalent
crash tests required for any change. No further storage-protocol optimization was
introduced during this frontend comparison.

Final receipt:
`artifacts/integration/f7683a7a9a94493799c213c4452452b4/share/.diagnostics/5db41259c7e1427fba8c7bcb34821582/reports/report.json`.
Profiles, SQL logs, counters and source hashes remain beside the report. NBD
implementation and comparison harness code were removed after the comparison;
earlier receipts record historical code and remain evidence, not supported modes.
