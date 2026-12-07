---
---
# Findings from the PostgreSQL storage lab

The goal is to exercise a real application through the full storage path:
PostgreSQL → ext4 → kernel RBD → replicated Ceph BlueStore OSDs → kernel NBD →
Ceto → local journal/cache and object storage. The comparison uses a separate
Ceph cluster with ordinary local disks, keeping database and replication settings
matched. [Run instructions and exact configuration](integration.md) are separate.

## What the first complete paths established

All three genuine BlueStore OSDs can run on Ceto's NBD devices. A real kernel RBD
image can be formatted with ext4 and host PostgreSQL with checksums, fsync,
synchronous commit and full-page writes enabled. The small-database run completed
transactions, verified balance/history totals and retained them across a database
restart. These are local integration results, not a power-loss guarantee.

Both clusters run sequentially inside the same private KVM guest. Baseline disks
are sparse files exposed as 4 KiB-sector loop devices. Ceto supplies three NBD
devices with the same geometry. Each cluster has three 8 GiB OSDs, eight PGs and
replication `size=3`, `min_size=2`. Object storage is filesystem-backed Azurite in
the guest, not a real cloud account.

## The test plumbing mattered

Several failed attempts were harness issues, and are preserved:

| Finding | Change |
| --- | --- |
| The minimal initramfs could not mount ext4 without its CRC32C dependency. | Include and load the matching kernel modules inside the guest. |
| Debian separates `docker-cli` from `docker.io`. | Pin both in the guest package list. |
| Debian nbd-client 3.26.1 does not request the block-size information Ceto requires. | Use libnbd to negotiate, then hand the socket directly to the kernel NBD driver. Python does no data IO. |
| Without a Ceph manager, PG queries hung and useful readiness/statistics were missing. | Start a manager in both benchmark clusters. |
| RBD mapped in the kernel, but its CLI waited for udev rules absent from the container. | Use `noudev` for mapping and unmapping, and verify exact image/pool identities through sysfs. |
| ext4's `lost+found` makes the filesystem root unsuitable as an empty PGDATA directory. | Place PGDATA in a subdirectory and verify the actual data path/mount. |
| A transient SQL connection error escaped the readiness retry. | Retry the wrapped subprocess error while waiting for PostgreSQL. |
| pgbench clears its history table before each run by default. | Use `-n` during timed phases so cold and warm totals can be verified together. |
| Shutting OSDs down before releasing an RBD client can leave kernel IO pending. | Stop the database, unmount and unmap its owned image while Ceph is still running. Always retain and stop the exact private VM. |

None of this requires host NBD/RBD modules or mounting host block devices. VM
markers, run IDs and exact device/image checks constrain destructive setup to
owned fixtures. Caches remain at their original private guest path and machine
identity; exporting logs is not cache migration or writer fencing.

## The first engine bottlenecks

BlueStore initialization wrote roughly 400 MiB per OSD before database work. The
first uploader repeatedly scanned the entire journal to prepare each chunk.
One early attempt published only about fifteen chunks after five minutes while
SBCL consumed several CPU cores.

Upload preparation now uses the bounded journal-reference overlay. It retains
at most the newest accepted version and one older locally flushed version per
indexed sector, and reads only the selected source records for one chunk.
Recovery still streams the journal and rebuilds these references. A regression
prepares a chunk from a journal with over 32 MiB of repeated writes while reading
less than 4 MiB. This checks IO amplification, not throughput.

Live inspection through Swank also let us profile the running service. A five
second bootstrap profile showed payload codecs spending substantial CPU in
lisp-binary's per-byte read/write machinery. Payload fields now use its existing
custom bulk octet interface; fixed headers remain declarative. Independently
assembled fixtures verify unchanged version-1 bytes, checksums and length bounds.

The same live connection is useful for checking whether a long operation is
making progress. During the retest, a Swank inspection showed roughly 3,700–4,000
metadata-cache hits per OSD and bounded journal occupancy, without triggering a
flush or changing the workload. Counters are process-local observations, not
persistent accounting.

To repeat the CPU profile from a connected REPL, first evaluate this form on its
own so SBCL creates the profiler package before reading the next forms:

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

Use a diagnostic interval outside timed benchmark phases. The sampling profiler
is SBCL's bundled development tool; it does not add a runtime library dependency.
Inspect `(ceto:session-state session)`, `(ceto:catalog-cache-state session)` and
`(ceto:uploader-state uploader)` to relate the profile to actual storage progress.

The next candidate was repeated catalog lookup. The new
[bounded metadata cache](catalog-cache.md) retains decoded entries and positions,
while verifying the selected record on disk and updating cached positions only
after publication is durable. It adds no payload queue or durability requirement.
Misses and catalog rewrites still have linear costs.

## Measurements before the metadata cache

This exploratory comparison used ten seconds each for cold and warm phases, one
client, seed 42 and TPC-B-style SQL with Zipf account locality 1.1. PostgreSQL had a
128 MiB memory limit and 16 MiB shared buffers; each Ceto OSD had a 64 MiB SSD
cache. Cold runs followed checkpoint/shutdown, Ceph restart, upload drain, clean
cache clearing and a guest page-cache reset.

| Backing | Database size | Cold TPS | Warm TPS |
| --- | ---: | ---: | ---: |
| Direct Ceph | 22.5 MiB | 333.36 | 330.42 |
| Direct Ceph | 157.0 MiB | 377.96 | 417.31 |
| Ceto, before metadata cache | 22.5 MiB | 4.62 | 16.50 |

The small Ceto case passed SQL consistency and database-restart checks. Larger
Ceto database initialization exceeded the 600-second setup deadline, so that
attempt failed overall and has **no larger-database TPS result**. The retest allows
up to 1,800 seconds for untimed initialization and records metadata-cache and
provider byte counters. Setup time is separate from transaction timings.

Receipt: `artifacts/integration/474860b494ed4e6d8a08e7569c50be35/`, with exported
JSON, SQL logs, source hashes and the retained original VM disk. The earlier
history-truncation failure is retained under
`artifacts/integration/3e460980a82046398aa8e9c1df19ea7d/`. Bootstrap profiling and
earlier plumbing failures are retained under
`artifacts/integration/242b40849e8a4196bc51cbc15de3af6d/`.

## Retest with bounded catalog caching

The retest passed all four cases, including SQL consistency checks and a database
restart in each. Fsync, synchronous commit, full-page writes and data checksums
were enabled throughout. Both Ceto cases drained their already-flushed backlog
at the end; the measured drains took about 2.03 seconds and 0.51 seconds.

| Backing | Database size | Cold TPS | Warm TPS | Cold p99 | Warm p99 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Direct Ceph | 22.5 MiB | 339.23 | 296.59 | 6.18 ms | 6.99 ms |
| Direct Ceph | 157.0 MiB | 315.44 | 346.85 | 6.26 ms | 5.15 ms |
| Ceto, metadata cache enabled | 22.5 MiB | 9.30 | 24.93 | 761.73 ms | 400.21 ms |
| Ceto, metadata cache enabled | 157.0 MiB | 4.48 | 12.79 | 661.44 ms | 580.80 ms |

These are short exploratory runs on a shared host, not a statistically controlled
before/after study. The small Ceto result improved compared with the earlier run,
but this does not isolate a causal percentage improvement from metadata caching.

The metadata cache recorded 812–900 hits and 17–31 misses per timed phase across
the three OSDs. It retained at most 56 entries and 8,008 byte-vector bytes in any
sampled per-OSD snapshot. The SSD cache had only 6–20 misses per phase and **zero
evictions** during timing. This did not demonstrate a read working set exceeding
the SSD cache, despite the larger database's total size.

The larger initialization completed with the extended untimed deadline. An
inspection during setup found PostgreSQL building the accounts primary key and
waiting on `DataFileRead`; it was not simply waiting for the daemon to start.
A later profiling request correctly skipped itself because initialization had
finished, keeping that profile out of timed phases.

### Upload amplification deserves attention

Each roughly ten-second Ceto phase dispatched 213–230 PUTs and uploaded about
213–229 MiB, while accepted NBD write payloads across the three OSDs totaled only
about 4.7–14.7 MiB. GET counts were 448–563 and successful downloaded payloads
roughly 216–239 MiB. These intervals include background Ceph traffic and upload
work overlapping the SQL workload; they are not per-transaction billing figures.

The uploader replaces complete 1 MiB chunks after small durable updates. It also
reads the current remote object before conditional replacement to reconcile
ambiguous publication. Consequently, high SSD hit rates can coexist with heavy
remote GET/PUT traffic. The next performance investigation should measure
publication frequency, chunk size and safe request avoidance, alongside the
remaining catalog and payload-verification CPU costs.

Receipt: `artifacts/integration/0d99cd8d8cfb4f6e85bdd0651060bb49/reports/report.json`.
The report has `passed: true` and four cases; JSON snapshots, per-transaction SQL
latencies, container logs, source hashes and the stopped original VM are retained.

## What these numbers cannot tell us

The baseline's small warm run recorded **zero PostgreSQL block reads**. Even its
larger warm run read only 99 blocks, about 792 KiB. Most accesses were satisfied
by PostgreSQL buffers. A database larger than the SSD cache does not establish
an active read working set larger than that cache.

These runs expose prototype overhead and exercise durable transactions. They do
not establish sustained upload capacity or the penalty for exceeding cache.
Account locality, access rate, run length and memory limits all affect the pages
actually touched. Cache counters also include upload-merge reads, so their hit
rate is not purely an application-read hit rate.

A useful next study needs longer repeated runs, several locality/cache ratios,
CPU and admission-delay measurements, and an application-specific workload. It
must retain separate dataset size and observed IO counters. Azurite on one host
cannot predict cloud latency, throttling or prices, and three logical Ceph hosts
on one machine cannot prove independent machine-loss durability.
