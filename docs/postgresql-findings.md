---
---
# PostgreSQL findings

Reads that hit Ceto's SSD cache still load and verify whole chunks, making them
more expensive than direct disk reads. Broad reads also exceed the available
SSD cache and fetch data remotely. Warm writes remain much slower than direct
Ceph because Ceto's current local commit path does considerably more persistence
work than a normal disk write.

These are measurements of the prototype, not inherent limits of object-backed
volumes. [Configuration and reproduction](integration.md) are separate.

## SQL tests that actually reach storage

The read diagnostic reads balances for ranges of 4,096 accounts. Ranges follow a
Zipf distribution and are permuted across a million-account table, preserving
locality without clustering every hot range at the beginning. A second case
restricts access to eight ranges, about 5 MiB of account data, to exercise a
smaller hot set. These are SQL range-query diagnostics, not raw random-block IO
or a replay of a particular production application.

Both modes execute the same 200 queries with seed 42. PostgreSQL has 4 MiB shared
buffers and a 128 MiB memory limit. Each measured read case must record at least
**128 PostgreSQL block reads and actual kernel RBD reads**. Ceto cases must also
record reads through its NBD session API. A test that stays entirely in those
memory caches fails instead of producing a misleading storage result.

The final Ceto run recorded:

| Read case | PostgreSQL block reads | Kernel RBD read bytes |
| --- | ---: | ---: |
| Broad ranges, cold | 12,872 | 153.8 MiB |
| Broad ranges, warm | 12,766 | 107.4 MiB |
| Small hot set, SSD primed and OS page cache cleared | 2,337 | 10.9 MiB |

PostgreSQL block reads are buffer misses and can still hit the OS page cache;
they are not themselves a physical-disk counter. The separate RBD and Ceto
counters establish that these cases reached the block-storage path too.

All ten unprofiled diagnostic cases passed, as did balance/history checks and
database restart verification in both clusters. Fsync, synchronous commit,
full-page writes and data checksums remained enabled.

## Read performance

| Queries per second | Ceto | Direct Ceph |
| --- | ---: | ---: |
| Broad ranges, cold | 15.64 | 477.00 |
| Broad ranges, warm | 27.64 | 969.01 |
| Small hot set, SSD primed | 501.97 | 1,671.21 |

These are short shared-host diagnostics on resumed fixtures, not a statistical
capacity study. Inputs and query counts are fixed; transaction history and heap
versions evolve between runs.

## Why SSD-cache hits still cost more

The small-hotset result is about **3.3 times slower than direct Ceph**. Priming
the SSD avoids most object requests, but Ceto's current cache-hit path still:

1. Opens the cached file and reads the whole 1 MiB chunk.
2. Checks its SHA-256 digest and the record's CRC, then validates its identity.
3. Copies out the requested range and returns it through NBD.

A 4 KiB request can therefore require reading and checking 256 times as much
payload. Repeated reads repeat this work, even if the cached file is already in
the OS page cache. The implementation uses bounded bulk copies, but its unit of
verification remains the whole chunk.

In a separate CPU-profile pass over the small hot set, **about 92% of Ceto's
sampled CPU time was spent in SHA-256 and CRC routines**. Only about 2% fell in
the file-reading path. This makes repeated whole-chunk verification the leading
measured CPU bottleneck. Those percentages describe Ceto CPU samples, not a
breakdown of end-to-end SQL latency; they do not prove that removing this cost
would eliminate the entire throughput gap.

The small-hotset test pauses uploads and clears the guest OS page cache after
priming the SSD. It recorded one object GET and no PUTs, so it is mostly local
rather than a perfectly network-free read test. Extra NBD scheduling and copies
also remain, but the profile does not identify them as the main CPU cost.

The next read optimization should let small reads verify only the data they
need, for example through checksums for smaller cache regions. A separately
budgeted RAM cache of already verified bytes is another option for repeated
reads. Neither is implemented yet; any change must preserve corruption
detection and keep RAM independent of SSD and volume capacity.

## Why warm writes are still slow

The final write controls explicitly warm PostgreSQL first. All three Ceto write
measurements below recorded **zero PostgreSQL block reads**. The paused-upload
case also recorded zero object GETs and PUTs.

| Warm TPC-B-style transactions | Transactions/second |
| --- | ---: |
| Direct Ceph | 647.34 |
| Ceto, uploads running | 46.62 |
| Ceto, uploads stopped | 59.59 |
| Ceto, uploads running again | 46.60 |

Stopping uploads helps, but does not remove most of the gap.

Ceto currently turns every flush into:

1. Sync the journal data.
2. Write and sync a new recovery-frontier file.
3. Rename that file and sync its directory.

That is **three filesystem syncs per Ceto flush**. In the paused-upload SQL run,
Ceph issued 1,800 flushes across the three OSDs for 200 transactions: about nine
flushes, and therefore 27 sync calls, per SQL transaction. Operations overlap
across OSDs; these counts cannot simply be added to get wall-clock latency.

A separate local-only component test, after the storage services were stopped,
compared 200 operations on the same guest filesystem:

| Operation | Mean time |
| --- | ---: |
| Overwrite 4 KiB and fsync a regular file | 0.32 ms |
| Append a 4 KiB journal record and complete Ceto's flush | 2.18 ms |

The journal path was about 6.8 times slower **without NBD, Ceph or object
storage**. It includes framing, append/allocation and recovery-metadata work as
well as the extra barriers. This supports local persistence work as a major
remaining bottleneck; it does not assign an exact percentage to each operation.
The regular file's initial directory entry is synced before timing its
overwrites.

The next write-performance task is reducing per-flush persistence work while
preserving the explicit recovery frontier and acknowledged-write guarantees.
Simply removing its syncs would change durability. This needs recovery-protocol
design and fault validation, rather than a benchmark-only shortcut.

## Upload traffic and cache pressure

The broader warm read case recorded 111 SSD-cache misses and 111 evictions in
the final run. That establishes pressure on the shared payload cache. Cache
counters include upload-merge reads too; they do not measure application working
set size directly.

The ten-second transaction workload also exposed substantial write amplification:
roughly ten-second phases uploaded about 213–229 MiB while accepted NBD write
payloads across all three OSDs totaled about 4.7–14.7 MiB. The uploader replaces
whole 1 MiB chunks after small durable changes and reads the current remote
object before conditional replacement to reconcile ambiguous publication.
High SSD hit rates can therefore coexist with heavy remote GET/PUT traffic.

Uploads also perform hashing, preparation and catalog work locally. The current
reader/publication gate can delay a backing read until active uploads finish,
including a read that ultimately hits the SSD cache. Catalog replacement still
has linear costs. These are additional optimization candidates; the local-commit
component shows why removing upload contention alone cannot fix warm writes.

Azurite shares this guest's CPU and filesystem with Ceto. The upload-on/off
comparison includes that local resource competition; real off-host object
storage would have a different cost and latency profile.

## Live inspection and profiling

Swank made it possible to inspect the running sessions, check whether a long
operation was progressing, and profile the actual service without restarting
it. Journal, cache and provider counters are bounded, process-local observations.
They are not durable billing records.

From a connected REPL, first evaluate this form on its own:

```lisp
(require :sb-sprof)
```

Then evaluate:

```lisp
(sb-sprof:start-profiling :mode :cpu :sample-interval 0.001
                         :max-samples 20000 :threads :all)
(unwind-protect (sleep 5)
  (sb-sprof:stop-profiling))
(sb-sprof:report :type :flat)
```

Inspect `(ceto:session-state session)`, `(ceto:catalog-cache-state session)` and
`(ceto:uploader-state uploader)` to relate CPU use to storage progress. The
sampling profiler is SBCL's bundled development tool. Diagnostic profiling runs
are separate from the unprofiled measurements above; their TPS values are not
used in the comparison tables.

## Evidence and limits

The two clusters use the same Ceph version, three 8 GiB OSDs, 4 KiB logical
sectors, eight PGs and RBD replication `size=3`, `min_size=2`. Baseline OSDs use
sparse loop disks; Ceto uses kernel NBD. Everything runs in one private KVM guest
on one physical host, with a local Azurite emulator. All original private cache
paths and the guest machine identity were preserved during resumption.

The first matched database comparison is retained under
`artifacts/integration/0d99cd8d8cfb4f6e85bdd0651060bb49/`. The diagnostics are under
its `share/.diagnostics/` directory:

- SQL diagnostic: `bdc1f3d4188b4172a9f68937548be964/reports/report.json`.
- Local component repeat: `f6d7867d324b4a4d94390ceb362d70f1/reports/report.json`.

Both reports have `passed: true`. The SQL report retains latency logs, IO/cache/provider
snapshots, integrity checks and CPU profiles. Source hashes and the selected
runtime revision are recorded alongside each run. Original fixtures are retained
on the stopped private VM. The older journal-scan and metadata-cache work is
recorded in [validation](validation.md) and [the chunk design](chunks.md).

These results establish local correctness and expose concrete costs. They do
not prove sustained throughput, cloud performance, machine-loss durability or
that this synthetic SQL mix represents a particular application. Longer runs,
application replay and repeated comparisons from identical starting snapshots
are still needed for capacity decisions.
