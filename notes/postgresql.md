# PostgreSQL findings: current ublk implementation

The current write path now uses a bounded decoded-mapping write cache, dirty
modification epochs fenced by upload snapshots, and device sync outside the
foreground update locks. Ordinary WRITE completion may be volatile; a completed
FLUSH still persists its captured frontier. The payload read path is unchanged.

The full-stack reference below predates these write optimizations. Current
write-only sweeps retain SQL balance/history and restart checks, as well as a
remote drain after each phase. The measured transaction rate and the rate
including that drain are recorded separately so unfinished upload work cannot
be mistaken for sustainable throughput.

## Read regression with normal BlueStore caching

The read regression passed 20 measured batches and both SQL integrity/restart
cases. BlueStore RAM caching stays enabled in the main result. A hit above Ceto
is valid; counters record how much IO reaches each layer rather than forcing
all RBD reads through Ceto. The separate backend-forcing control is engineering
evidence, not the representative application benchmark.

The existing 157 MiB databases were resumed in their original private VM and
cache paths. The two paths have prior update history and different physical IO;
these are workload comparisons, not identical block traces. PostgreSQL uses
4 MiB shared buffers and a 128 MiB memory limit. BlueStore's memory target is
512 MiB per OSD; Ceto has 64 MiB payload cache, 128 mapping entries, queue eight,
one write worker, two upload workers and zero coalescing delay. The guest still
has 12 vCPUs and 8 GiB RAM. No host stress suite, native build or competing test VM ran during timing.

Every batch has 200 seeded range-aggregate queries. Broad cold/warm phases span
the larger database. Hot batches use eight regions after two primes. The guest
OS page cache is dropped before each hot batch; BlueStore's cache is retained.
Three idle repetitions stop Ceto uploads after draining. Five active repetitions
run beside one SQL writer targeting 25 transactions/s for 60 seconds. Both
writers actually completed 1,527 transactions, all included in history checks.

| Workload | Local OSD queries/s | Ceto queries/s |
| --- | ---: | ---: |
| Broad ranges, cold | 456 | 26 |
| Broad ranges, warm | 820 | 59 |
| Cached hot set, idle (three repeats) | 1,503–1,837 | 1,545–1,827 |
| Cached hot set, active writer (five repeats) | 1,785–1,883 | 1,364–1,447 |

Cached idle throughput remains in the range of the previous approximately 1,543
queries/s reference. There is no obvious idle cache-hit regression. The active
writer/ uploader reduces Ceto read throughput, so idle results must not describe
all concurrent workloads. The broad workload still has expensive remote misses.
Short sequential samples do not establish an exact before/after speedup.

Ceto idle p95 was 0.920–0.987 ms; active p95 was 1.017–1.287 ms. Every measured
batch had at least 2,208 PostgreSQL blocks read and positive kernel RBD reads.
Idle Ceto batches made zero GETs and PUTs, while serving a total 3,276,800 bytes
through its frontend. The active measurement windows dispatched 149 GETs and
73 PUTs; every one recorded PUTs. Provider and active IO counters also include
background work, and cannot be interpreted as query-only cache-miss counts.
Ceto frontend bytes and RBD bytes are different populations (metadata, replication
and read amplification differ); do not turn their ratio into a cache-offload
percentage. Cached Ceto CPU was 8–9% busy while idle and 38–41% with the writer,
with at least 36% guest CPU idle. CPU sampling windows are short.

Main receipt:
`artifacts/integration/3945f7d2ce8448cb83033cd5363d554c/share/.diagnostics/bc45af17e29141dd88f17bb86aeab101/reports/report.json`.
Compact summary: `artifacts/validation/read-regression-20261208.json`.

The separate control used Ceph's admin `flush_store_cache` before hot batches,
plus the guest page-cache drop. In the checked Ceph source this calls
`BlueStore::flush_cache`, trimming its onode and buffer caches. All ten Ceto
read batches and SQL/restart checks passed, with positive Ceto frontend bytes.
Receipt:
`artifacts/integration/3945f7d2ce8448cb83033cd5363d554c/share/.diagnostics/e7c9cc3d6e11492697c27502c32b865c/reports/report.json`.
These forced-backend numbers are not used in the public reference. Earlier
normal-cache measurements demonstrated that a legitimate BlueStore RAM hit can
produce RBD reads with zero Ceto read bytes; this is expected behavior.

## Write concurrency and metadata buffering

The first sweep used the original 22 MiB, one-branch database. More clients did
not reliably help either path: the SQL branch/teller updates contend even when
the storage path has room. Receipt:
`artifacts/integration/95c8324eeca24e1995865e658e7f350d/reports/report.json`.

A second sweep used ten branches and 100 tellers in a 157 MiB database, restricting
account selection to 100,000 rows with the same Zipf locality. This retains the
complete transaction while controlling the active account set. It is a different
workload from both the earlier one-branch test and the full-million-account
reference below. Each measured phase lasted 20 seconds, following a five-second
warmup when changing configurations. Both cases passed SQL integrity and restart
checks. Receipt:
`artifacts/integration/95c8324eeca24e1995865e658e7f350d/share/.diagnostics/cb63878f01104fa4946780819c38b841/reports/report.json`.

| Configuration | Clients | TPS | TPS including final drain |
| --- | ---: | ---: | ---: |
| One writer, queue 8, no mapping buffer | 1 | 103.1 | 83.8 |
| One writer, queue 8, 512 mapping entries | 1 | 114.3 | 105.8 |
| One writer, queue 8, no mapping buffer | 4 | 171.4 | 138.8 |
| One writer, queue 8, 512 mapping entries | 4 | 202.6 | 179.1 |
| One writer, queue 8, no mapping buffer | 8 | 208.4 | 169.3 |
| One writer, queue 8, 512 mapping entries | 8 | 282.6 | 244.3 |
| One writer, queue 32, 512 mapping entries | 8 | 267.7 | 204.0 |
| Four writers, queue 32, 512 mapping entries | 8 | 270.5 | 233.7 |

These rows use two upload workers. With four write workers and four SQL clients,
one/two/four uploaders measured 228.2/150.5/186.3 TPS respectively, and
177.8/127.3/176.7 TPS including their drain. This does not support increasing the
upload or write worker defaults. Direct OSD repetitions varied substantially:
one client 356.5 then 181.3 TPS, four clients 432.5 then 298.6, eight clients
515.0 then 419.3. Configuration order and short phases limit causal comparisons.

The 512-entry, one-writer, four-client phase had p95 25.2 ms and p99 39.1 ms.
Guest CPU was 34.3% busy, 22.3% idle and 42.5% IO wait, with 0.87% steal.
The provider transferred about 1.16 GB down and 0.60 GB up during that phase;
foreground throughput still competes with publication on the same host disk.
Its separate Swank CPU sample attributed 21.6% self time to SHA-256 compression
and 7.0% to CRC32 updates. These observations motivate reducing duplicate remote
reads and batching hot overwrites before considering additional concurrency.

## Conditional PUT and upload batching

The next sweep removed the redundant full-object pre-PUT GET and tested fixed
low-pressure coalescing windows. It used the same ten-branch, 100,000-account
hot-range SQL shape, 20-second phases, one write worker, queue depth eight and
512 mapping entries. Both cases passed all SQL and restart checks. Receipt:
`artifacts/integration/95c8324eeca24e1995865e658e7f350d/share/.diagnostics/03ab62a20f554f93a4c9551c23c6094e/reports/report.json`.

| Upload workers | Window ms | Clients | TPS | TPS including drain | PUTs per 1,000 transactions |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 2 | 0 | 4 | 238.7 | 157.6 | 173.5 |
| 2 | 0 | 8 | 306.8 | 225.2 | 123.2 |
| 2 | 100 | 4 | 245.4 | 187.1 | 123.4 |
| 2 | 100 | 8 | 300.1 | 233.2 | 92.1 |
| 2 | 250 | 4 | 301.1 | 217.6 | 68.7 |
| 2 | 250 | 8 | 378.1 | 234.6 | 63.3 |
| 1 | 100 | 4 | 296.2 | 178.3 | 69.1 |
| 1 | 100 | 8 | 413.5 | 273.5 | 47.5 |
| 4 | 100 | 4 | 207.5 | 196.6 | 120.8 |
| 4 | 100 | 8 | 348.5 | 301.5 | 81.7 |
| 2 | 0, repeated | 4 | 216.6 | 182.4 | 129.9 |
| 2 | 0, repeated | 8 | 324.3 | 292.7 | 86.3 |

Request counts include each phase's final drain and use that phase's transactions
as the denominator. The 250 ms window reduced PUTs per transaction by 47–60% at
four clients and 27–49% at eight, compared with the immediate-upload repetitions.
It improved foreground TPS but not consistently throughput including deferred
work: eight-client drain-amortized TPS was 234.6 versus immediate 225.2/292.7.
One uploader had the best foreground eight-client result, while four uploaders
had the best drain-amortized result. There is no single concurrency winner.
Keep one write worker, queue eight and two upload workers as defaults. Keep the
batching delay optional (zero by default). The 512-entry mapping buffer is an
explicit benchmark setting; the runtime default remains 128.

Direct OSD controls measured 669.4/455.9 TPS with four clients and 727.5/215.8
with eight. The slow eight-client direct phase was only 4.8% CPU busy and 63.0%
idle, versus 14.3% busy/59.2% idle in the fast phase; IO wait rose from 25.9% to
32.0%. This rules out aggregate CPU exhaustion in those samples, but does not
identify the storage-latency source. Do not assign all between-run gains to the
code change. Longer randomized repetitions on controlled storage remain needed.

The 250 ms Ceto phases had p95/p99 28.9/55.8 ms (four clients) and
49.7/97.7 ms (eight). Guest IO wait was 44–46% and CPU busy 27–28%. Reducing
publication churn helps request/transfer cost; the remaining write path still
adds request handoffs, buffered local IO and metadata work below BlueStore.
Persisting prepared replacements also competes for local storage. Dropping those
receipts or their payloads requires a separate lost-response/recovery design;
a volatile ordinary WRITE does not make an ambiguous remote PUT safe to forget.

Retired frontend measurements are kept separately in
[historical NBD comparisons](postgresql-nbd-history.md).

The completed benchmark fixtures have since been cleaned at the user's request.
The reports and frozen source hashes remain; rerunning now requires a new VM.
See `artifacts/validation/cleanup-write-20261208.json`.

## Current IO path and remaining write costs

```text
PostgreSQL -> ext4 -> replicated Ceph RBD -> BlueStore
           -> kernel ublk -> native ring owner -> Lisp operation workers
           -> local block-device cache
```

The ublk bridge uses one hardware queue and eight fixed request tags per volume,
with at most 1 MiB per request. A native thread owns the ring; separate Lisp
workers handle READ, WRITE and FLUSH. The foreign payload budget is 8 MiB per
volume; Lisp buffers and cache metadata have separate bounds. There is no socket
transport in this block path. See [the concurrency review](architecture-decisions.md)
and [the frontend implementation](../src/ublk.lisp).

Stopping uploads still leaves worker handoffs, foreign/Lisp buffer copies and
serialized cache updates beneath BlueStore. Mapping records are checked and
decoded on a bounded-cache miss rather than reread on every write. Repeated dirty
overwrites retain an epoch until a snapshot requires a newer one. FLUSH writes
pending mappings before syncing the pinned device descriptor, while subsequent
writes may proceed. Its completion leaves later mutations dirty. See
[local cache IO](../src/local-blocks.lisp) and
[the durability protocol](../docs/design-notes.md#buffered-mappings-and-concurrent-sync).

There is no payload journal or three-sync foreground commit protocol. BlueStore
and RocksDB still run above Ceto. The separate sync mutex follows BlueStore's
separation of flush ordering from new write submission; Ceto still preserves its
own local durability obligation. Runtime caches and worker buffers remain bounded
independently of SSD capacity.

## Pre-optimization full-stack reference

A fresh KVM guest used 12 vCPUs and 8 GiB RAM. Both modes ran Ceph 19.2.3 with
three 8 GiB BlueStore OSD disks and three-copy replicated RBD. PostgreSQL 16 used
one seeded TPC-B-style client with Zipf locality, 4 MiB shared buffers and
fsync, synchronous commit, full-page writes and data checksums enabled. Each
cold/warm phase lasted 30 seconds. Ceto had 64 MiB payload cache and two upload
workers per OSD, with 1 MiB remote objects. Azurite shared the guest and physical
backing storage. No agent host tests/builds or competing test VM ran during timing.

All four cases passed SQL balance/history checks and database restart checks.
Database size is not a measurement of the hot set: the two sizes exercise
locality below and above the cache budget without defining a cache-hit rate.

| Mode | Database | Cold TPS | Warm TPS | Warm p95 / p99 ms |
| --- | --- | ---: | ---: | ---: |
| Local OSDs | 22 MiB | 382.03 | 478.78 | 2.67 / 3.60 |
| Ceto ublk | 22 MiB | 151.09 | 142.98 | 13.96 / 22.29 |
| Local OSDs | 157 MiB | 450.92 | 359.55 | 4.10 / 5.66 |
| Ceto ublk | 157 MiB | 74.74 | 99.20 | 16.86 / 135.56 |

Ceto phases used 38–43% aggregate CPU busy time, with 22–34% idle and 27–35% IO
wait; steal was 0.24–0.41%. There was aggregate CPU headroom. It does not rule out
serialized workers, per-thread bottlenecks or shared-device contention.

Receipt: `artifacts/integration/f7683a7a9a94493799c213c4452452b4/reports/report.json`.
The report records `frontend: ublk`, queue geometry, SQL settings and CPU telemetry.

## Read and write diagnostics

The final diagnostic pass reused that guest and its original private cache
identity. All 12 cases passed, including SQL consistency, transaction counts and
database restart. No agent host builds/tests overlapped timing. Read cases ran
200 queries; write controls ran 1,000 transactions. Profiles ran separately.

| Control | Local OSDs | Ceto ublk |
| --- | ---: | ---: |
| Broad SQL ranges, cold (queries/s) | 241.69 | 21.86 |
| Broad SQL ranges, warm (queries/s) | 689.87 | 35.09 |
| Hot set, first measured pass (queries/s) | 1,089.23 | 296.86 |
| Hot set, repeated (queries/s) | 1,270.09 | 1,543.33 |
| Warm writes (TPS) | 447.65 | 112.43 |
| Uploads stopped (TPS) | — | 157.80 |
| Uploads resumed (TPS) | — | 79.17 |

### Local reads versus remaining remote misses

The first hot-set pass made 29 GETs. Repeating the same eight-region query set
after another guest OS page-cache drop made **zero GETs and PUTs**, with 2,245
PostgreSQL block reads and 58 kernel RBD reads. Its median/p95/p99 query latency
was 0.50/0.89/2.92 ms. The SQL test therefore exercised the block path rather than
serving everything from PostgreSQL buffers or the guest OS page cache.

A single prime was insufficient: remaining remote misses dominated total time
even though the typical query was already fast. The repeat distinguishes that
miss cost from a fully cached path. Different physical IO and short read bursts
still prevent a general speedup claim over ordinary Ceph.

The earlier native diagnostic made nine GETs in its primed case. The harness was
extended with this repeat to avoid presenting a partially primed run as an SSD-hit
measurement. Broad range queries continue to expose remote misses and publication
interference when useful data exceeds the local cache.

### Why uploads affect writes

The upload-off and resumed write controls had no PostgreSQL or kernel RBD reads;
the stopped case also made no provider requests. It nevertheless remained below
the direct path, demonstrating remaining engine/local-IO overhead. The ordinary
Ceto write control had three PostgreSQL block reads and four kernel reads; not
all three write cases were read-free.

| Ceto write control | Cache-device syncs | Aggregate session flush-call seconds | CPU busy / idle / IO wait |
| --- | ---: | ---: | --- |
| Uploads on | 9,018 | 11.768 | 40.7% / 22.5% / 33.7% |
| Uploads off | 9,013 | 7.012 | 15.4% / 41.2% / 41.6% |
| Uploads resumed | 9,211 | 20.156 | 35.2% / 23.5% / 37.7% |

Flush-call time includes lock waits and sums overlapping calls across OSDs; it
is not pure hardware latency or SQL wall time. This longer diagnostic had
1.8–3.5% guest steal during writes, above the 30-second matrix's 0.24–0.41%.
Stopping agent work does not reserve the laptop against other host activity.
The upload-off control is a short bounded experiment, not a sustainable mode.

Uploads share CPU, snapshot/prepared-file IO and sync bandwidth with foreground
requests. They also take session/device locks briefly for local snapshots and
clean-state updates. Network work and publication syncs run outside foreground
write locks, but still make the shared hardware busier. Azurite adds competition
on the same physical disk; this does not predict off-host cloud interference.

For an existing offset object, `prepare-chunk` fetches the old body, while
`publish-prepared-chunk` reads the current body again before its conditional PUT.
`%upload-chunk-slot` also checks the volume head. A steady replacement can
therefore dispatch two full-body GETs and one head GET per PUT, with repeated
integrity/codec work. Workers wake promptly on writes: local coalescing combines
writes already present, without a batching window. Small updates can repeatedly
process a 1 MiB chunk. See [the uploader](../src/chunks.lisp).

The separate write profile collected 4,024 CPU samples. SHA-256 compression used
22.3% self time and CRC updates 6.6%; encoding/decoding and buffer copies also
remain visible. These samples do not measure mutex wait or establish the
wall-time gain from any one prospective optimization.

## Interpretation and next targets

The current evidence points to repeated chunk fetch/hash/encode work, serialized
cache metadata IO and publication interference. It does not isolate a single
cause for the remaining write penalty. The historical matched transport control
favored ublk modestly for reads but showed no clear write+flush gain beyond
variability. The separate full-stack runs cannot attribute every throughput
change to the frontend.

The 1,000-transaction controls exercise more accounts than the old
200-transaction controls. Their TPS differences do not establish a regression
from removing unused code. An exploratory native pass also overlapped host
regression checks; its timings are excluded from the reference above. No further
storage-protocol optimization was introduced during the frontend comparison.
Any optimization must retain local flush durability and equivalent crash tests.

These are short single-host measurements. They do not prove sustained production
capacity, live-cloud performance, power-loss behavior or machine-loss durability.

## Evidence and reproduction

- Final diagnostic receipt: `artifacts/integration/f7683a7a9a94493799c213c4452452b4/share/.diagnostics/5db41259c7e1427fba8c7bcb34821582/reports/report.json`.
- First native diagnostic: `artifacts/integration/f7683a7a9a94493799c213c4452452b4/share/.diagnostics/9b77b03b7c724471bd2e2069a45c40ba/reports/report.json`.
- Exploratory pass, excluded from reference timing: `artifacts/integration/f7683a7a9a94493799c213c4452452b4/share/.diagnostics/1107ebb12c85405b9f287be66102ebfc/reports/report.json`.
- [Reproduction guide](../docs/integration.md), [validation evidence](validation-evidence.md) and [historical comparisons](postgresql-nbd-history.md).

At the user's request, bulky VM disks/cache payloads and source/dependency copies
were removed after verification. Reports, profiles, logs and source hashes remain
at the cited paths. The old VMs cannot be resumed; reproduce with a fresh guest.
Exact cleanup is recorded in `artifacts/validation/cleanup.json`.
