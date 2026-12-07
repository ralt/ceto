---
---
# PostgreSQL findings

The slowdown has several causes. Reads were spending substantial CPU copying
payloads byte by byte; that is now fixed. Broad reads also exceed the available
SSD cache and fetch data remotely. Warm writes remain much slower than direct
Ceph because Ceto's current local commit path does considerably more persistence
work than a normal disk write.

These are measurements of the prototype, not inherent limits of object-backed
volumes. [Configuration and reproduction](integration.md) are separate.

## SQL tests that actually reach storage

The original short TPC-B-style runs often stayed in PostgreSQL's buffers. They
were useful write tests, but insufficient to assess the read path.

The new diagnostic reads balances for ranges of 4,096 accounts. Ranges follow a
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

## Why reads were expensive, and what changed

Even a small read can require Ceto to load and verify a whole 1 MiB chunk. The
old codec sent that payload through Flexi-Streams' generic sequence operations.
Those methods iterate byte by byte. In the small-hotset CPU profile, about 61%
of samples fell below the sequence-reading path. Upload profiles also showed
substantial copying through the output-stream path.

The codec now lets lisp-binary handle the fixed headers and uses bounded array
operations for the final payload. Decoding works directly inside the validated
frame, avoiding another full-payload intermediate copy. Flexi-Streams remains
in use for metadata; its library sources were not patched. Checksums, allocation
bounds, disk-format bytes and persistence barriers are unchanged.

A component check encoding and decoding fifty 1 MiB records fell from about
2.45 seconds to 0.41 seconds. Total allocation across those iterations fell from
about 480 MB to 168 MB; this is allocation traffic, not peak resident memory.

The real SQL read cases also improved:

| Queries per second | Old Ceto | Updated Ceto | Direct Ceph reference |
| --- | ---: | ---: | ---: |
| Broad ranges, cold | 5.98 | 15.64 | 477.00 |
| Broad ranges, warm | 11.06 | 27.64 | 969.01 |
| Small hot set, SSD primed | 183.84 | 501.97 | 1,671.21 |

The direct column comes from the final control run. Inputs and query counts were
fixed, and the broad Ceto cases recorded identical PostgreSQL block-read counts
before and after the change. These are short shared-host diagnostics on resumed
fixtures, not a statistical capacity study; transaction history and heap versions
also evolve between runs.

The small-hotset test pauses uploads and clears the guest OS page cache after
priming the SSD. It still recorded one object GET and no PUTs in each compared
run, so it is mostly local rather than a perfectly network-free read test.
Remaining CPU includes SHA-256/CRC verification of whole chunks for smaller
requests. Avoiding that repeated whole-chunk work safely is a further read-path
optimization.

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

Stopping uploads helps, but does not remove most of the gap. An earlier
upload-on/off experiment mixed colder and warmer database buffers; its much
larger apparent gain was not a clean measure of uploader overhead.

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
The copy fix improved reads, but did not solve this write cost. The earlier
component run measured 0.30 ms versus 2.28 ms; the repeat above also syncs the
regular file's initial directory entry before timing its overwrites.

The next write-performance task is reducing per-flush persistence work while
preserving the explicit recovery frontier and acknowledged-write guarantees.
Simply removing its syncs would change durability. This needs recovery-protocol
design and fault validation, rather than a benchmark-only shortcut.

## Upload traffic and cache pressure

The broader warm read case recorded 111 SSD-cache misses and 111 evictions in
the final run. That establishes pressure on the shared payload cache, unlike
the original short transaction runs, which recorded no timed evictions. Cache
counters include upload-merge reads too; they do not measure application working
set size directly.

The earlier transaction runs also exposed substantial write amplification:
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

- Before the copy fix: `7f91d269812a4ede835e9697aa0aa964/reports/report.json`.
- Final updated run: `bdc1f3d4188b4172a9f68937548be964/reports/report.json`.
- Local component repeat: `f6d7867d324b4a4d94390ceb362d70f1/reports/report.json`.

All three reports have `passed: true`. The SQL reports retain latency logs, IO/cache/provider
snapshots, integrity checks and CPU profiles. Source hashes and the selected
runtime revision are recorded alongside each run. Original fixtures are retained
on the stopped private VM. The older journal-scan and metadata-cache work is
recorded in [validation](validation.md) and [the chunk design](chunks.md).

These results establish local correctness and expose concrete costs. They do
not prove sustained throughput, cloud performance, machine-loss durability or
that this synthetic SQL mix represents a particular application. Longer runs,
application replay and repeated comparisons from identical starting snapshots
are still needed for capacity decisions.
