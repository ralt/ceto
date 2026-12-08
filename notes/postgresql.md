# PostgreSQL findings: current ublk implementation

These are the current ublk results, measured on 2026-12-08. Ceto uses ublk
exclusively. The retired frontend measurements are kept separately in
[historical NBD comparisons](postgresql-nbd-history.md).

The main finding is that a fully cached SQL read can be fast, while writes still
have substantial overhead beneath BlueStore. Uploads increase that overhead even
though a foreground flush does not wait for an object-storage request. Removing
the socket frontend did not remove the engine's metadata, copies or sync work.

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

Stopping uploads still leaves work that ordinary Ceph OSD disks do not perform:
worker handoffs, copies between foreign and Lisp buffers, a serialized cache
cursor, and Ceto's own mapping maintenance. Every touched 64 KiB cache slot reads
and validates a 4 KiB mapping record, writes the requested payload, then encodes
and writes the mapping again. The slot table is bounded in RAM; per-sector
sequence records are still reread on writes. See
[local cache IO](../src/local-blocks.lisp).

A changed cache needs one device sync per FLUSH; a redundant flush skips the
sync. There is no payload journal or three-sync foreground commit protocol.
BlueStore and RocksDB still run above Ceto. Their transaction batching and
coordination between data flush and BlueFS/RocksDB commit do not remove Ceto's
own local durability obligation. These are identifiable costs, but the available
profiles do not quantify each one's share of the whole-stack write gap.

## Full-stack transaction benchmark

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
