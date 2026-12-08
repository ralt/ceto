# Validation evidence

## Artifact cleanup after verification

At the user's request, completed test VM disks, copied image archives, base-image
caches, synthetic device payloads and the obsolete NBD development/runtime cache
were removed after the final reports were collected. Artifact usage fell from
183,640,965,120 to about 836,423,680 allocated bytes, freeing **170 GiB**. Required
native libraries, the Qlot environment, compact reports/logs and source hashes
remain. `artifacts/validation/cleanup.json` records exact removed paths and all
14 VM fixture IDs.

Earlier statements that fixtures or source snapshots were retained describe the
state at test time. Reports and hashes still exist at their recorded paths;
VM resumption and inspection of old cache payloads are no longer available.
Reproduce with a fresh VM. No unrelated containers or host resources were removed.


## Native ublk gates: 2026-12-08

Real kernel ublk IO passed with 512-byte and 4 KiB logical sectors. Each sector
case ran 600 seeded operations and 800 concurrent writes with byte comparisons,
FLUSH progress under write-admission pressure, slow-read isolation, active-buffer
shutdown, two SIGKILL/recovery boundaries, and corrupt-map attachment refusal.
The original dirty cache and its private metadata stayed inside the same VM.
These are process-death tests, not independent-machine or power-loss evidence.

Initial kernel receipt (retained guest):
`artifacts/integration/5db21d7732444acfaf439d07c6eb2884`,
`/state/ublk-check/8fe95ee575b04ed7a4ea4ac29aa5706a/report.json`.
Host log: `/tmp/ceto-native-kernel-check-6.log`.
The source snapshots preserve each attempt. Earlier failures exposed synchronous
deletion waiting on an open consumer descriptor and asynchronous kernel cleanup
outliving waitpid; lifecycle tests and strict token-checked cleanup cover those.

The shared engine/notifier regressions also passed: 1,759 FiveAM checks, six
process-kill cases and all 15 NBD cases.

- Core crash receipt: `artifacts/crash/4c981b3e29e34be6a06ec7c0600244e2/report.json`
- NBD receipt: `artifacts/nbd/eb3b98c1f07e4aa0afb6b4bb1c6c376a/report.json`


## Native ublk Ceph/PostgreSQL: 2026-12-08

All four 30-second transaction cases passed in a fresh 12-vCPU, 8-GiB KVM guest,
with unchanged cache/upload budgets. SQL consistency, durability settings and
database restart checks passed in both ordinary-OSD and Ceto modes.

Receipt: `artifacts/integration/f7683a7a9a94493799c213c4452452b4/reports/report.json`.
Source hashes and native libraries are retained with the fixture. See
[PostgreSQL findings](postgresql.md) for measurements and comparison limits.


## Previous NBD Ceph/PostgreSQL run: 2026-12-08

All four 30-second transaction cases and all ten diagnostic cases passed with
12 vCPUs and unchanged 8 GiB RAM and cache budgets. SQL consistency and restart
checks passed in both modes. CPU utilization and pressure counters establish
aggregate CPU headroom; shared local IO remains part of the test conditions.

- Matrix: `artifacts/integration/4a0888abdaaf4e489eac6f65d0fd6a7b/reports/report.json`
- Diagnostics: `artifacts/integration/4a0888abdaaf4e489eac6f65d0fd6a7b/share/.diagnostics/0e39c4a2b5a4469fa81ff0888bca83cc/reports/report.json`

See [archived NBD findings](postgresql-nbd-history.md) for the controls and resource counters,
and [public benchmark guidance](../docs/benchmarks.md) for the reference workload.
The original four-vCPU run and earlier engine test receipts follow.


The current storage format writes directly into an SSD block-device cache.
It has no payload journal, commit log or legacy-format compatibility layer.
Checks below ran locally on 2026-12-07 using SBCL 2.5.2 and the locked Qlot environment.

## Persistence library

**1,759 FiveAM checks passed**, including seeded byte models at 512-byte and
4 KiB logical sectors, repeated overwrite/reopen comparisons, independent slot
and dirty-sector limits, owner/device identity, metadata corruption, flush-error
poisoning, LFU aging and scan resistance, catalog coherence and statistics.
A 1 TiB logical volume with two local slots verifies that logical size does not
allocate a matching payload buffer or disk image.

A small local hit is checked against Linux read-syscall counters. Foreground IO
is checked to avoid metadata-file replacement; a changed cache needs one device
flush and a redundant flush needs none. Writes to uncached regions work with the
provider offline. Mapping corruption fails before remote publication.

**Six separate-process SIGKILL cases passed** at payload write, mapping write,
accepted-write, device-sync and acknowledged-flush boundaries, plus cross-process
lock exclusion. Recovery preserves acknowledged sectors; unflushed writes may
survive. These tests use regular-file test devices and a saved remote-head oracle.

Receipt: `artifacts/crash/57abaa704ed44abeacd8cb07a38a5b55/report.json`.
Expected byte models and failed fixtures remain locally under
`artifacts/persistence/`. These are process-crash tests, not power-loss proof.

## Native NBD integration

**All 15 userspace NBD cases passed** with libnbd 1.22.2, including the seeded
600-write byte model, acknowledged-flush recovery after SIGKILL, 512-byte
geometry, dirty-space and sector backpressure, bounded queues, slow remote-read
isolation, malformed requests, opaque 64-bit cookies and safe listener shutdown.
Known mapping corruption poisons subsequent IO. Payload integrity belongs to the
consumer, primarily BlueStore.

Receipt: `artifacts/nbd/45a516b10f4f498a87a0649149ccfefd/report.json`.
These tests do not touch host block devices or load kernel modules.

## Azure and GCS adapters

**80 Azure and 88 GCS checks passed** over actual HTTP to local emulators.
All **12 publication SIGKILL cases passed**, covering preparation, remote
replacement, catalog sync, local clean-state changes, job removal and a newer
acknowledged in-place write after an older upload snapshot. Recovery reconciles
the old job, retains the newer bytes and verifies the final remote image.

Receipts: `artifacts/cloud/f74a440430a24638b09c859d98816700/`, with per-provider
reports, request records and crash fixtures. These tests do not establish
live-cloud authentication, performance or machine-loss tolerance.

## S3 adapter

**83 S3 checks passed**, covering conditional primitives, bounded transport
faults, ambiguous claims, same-cache recovery, offline local writes and
offset-chunk publication. Receipt:
`artifacts/s3/18eb9d76dc0a4b4e94a2f08a3215ac1a/report.json`.
See [S3 implementation details](../docs/s3.md).

## Live administration and operational statistics

The real loopback Swank listener passed immediate start/stop cycles, live
evaluation and counter inspection, reconnects and listener restart with retained
state. Receipt: `artifacts/admin/345c223295da4ca098fd6748e07bde7f/report.json`.
The main ASDF runtime was saved as an SBCL image and used to start the local test
workers; it includes runtime dependencies and excludes FiveAM.

## Kernel NBD, Ceph RBD and PostgreSQL

**All four full-stack cases and all ten diagnostic cases passed** with the
version-2 block-device engine. Each mode uses three real BlueStore OSDs and
PostgreSQL on replicated RBD. Ceto's caches are actual loop block devices backed
by private sparse fixtures inside a guarded KVM guest. SQL balance/history checks
and PostgreSQL restart checks passed in both modes with durability enabled.

The 22 MiB database reached 410/418 TPS cold/warm on direct Ceph and 68/81 on
Ceto; the 157 MiB database reached 470/480 and 32/52 respectively. Primed-hot-set
SQL reads reached 1,616 queries/sec direct and 1,359 on Ceto, including ten remote
GETs. Warm Ceto writes improved from 102 to 256 TPS with uploads stopped, then
returned to 97 when resumed; all write controls had zero PostgreSQL block reads.
These are short one-host measurements, not sustained-throughput or power-loss proof.

Receipts:

- `artifacts/integration/ddd579540392474db4b00d2cb42db9e4/reports/report.json`
- `artifacts/integration/ddd579540392474db4b00d2cb42db9e4/share/.diagnostics/4ebd9e5731ea4a218628835a17a154c7/reports/report.json`

See [archived NBD findings](postgresql-nbd-history.md) for the settings, latency,
block-read evidence, profiles and costs measured in those runs.

## SBCL service evaluation

The native Unix-socket NBD service, approved cloud SDKs, declarative codecs and
live Swank inspection are loaded by the main ASDF system. Library feasibility
alone does not establish production readiness. Clean detach, distributed fencing,
production deployment and device power-loss behavior remain unfinished or unverified.

## Existing implementation comparison

The [alternatives comparison](../docs/alternatives.md) records pinned source reviews and
a focused GlideFS conformance experiment. Its retained fixtures describe that
experiment's source revision, not the current Ceto storage format.

## Final native frontend rerun

Both sector cases passed again with the final bridge, including concurrent stop
calls, process-death recovery and corrupt-map refusal. Matched alternating
NBD/ublk transport controls also passed. Reports and worker logs were exported
without copying the cache payload devices; original fixtures remain in the VM.

- Kernel: `artifacts/integration/5db21d7732444acfaf439d07c6eb2884/ublk-reports-e227a7589a3d4523896256a96f0e1b69/report.json`
- Transport: `artifacts/integration/5db21d7732444acfaf439d07c6eb2884/transport-reports-e227a7589a3d4523896256a96f0e1b69/report.json`
- Frozen source/native libraries: `artifacts/integration/5db21d7732444acfaf439d07c6eb2884/share/.ublk-check/e227a7589a3d4523896256a96f0e1b69/`

## ublk-only cleanup gates

NBD runtime code, wire codecs, exported APIs, compatibility branches, clients,
harnesses and the guest's libnbd/nbd-client packages have been removed. The live
session-limit test formerly sharing the wire-test file moved into `tests/session.lisp`.
The current suite has **1,740 checks**; the difference is the 19 removed protocol
checks, not a reduction in storage-engine coverage.

- Fresh guest without NBD packages: `artifacts/integration/df8f4aa5076641969ed83212e173e843/ublk-reports-1e87ea1d36164af79e281aa3f723bf39/report.json`, both sector cases passed.
- Six process-kill cases: `artifacts/crash/37205d46497549458dba03d8bb486569/report.json`, passed using a fresh saved runtime image built from the ublk-only ASDF system. Image construction asserted that `START-NBD-SERVER` does not exist.
- Swank binding, evaluation, statistics, reconnect and shutdown: `artifacts/admin/f765d31e32b94cd4a3f9a99075967d02/report.json`, passed.

Host workers now have bounded waits accommodating cold library initialization
and normal Swank process exit. One redundant cold-start crash run was superseded
by the passing saved-image run before final timing. No host checks/builds run
concurrently with the final quiet-host SQL diagnostic reference.

## Final ublk-only PostgreSQL diagnostics

All **12 diagnostic cases** passed after the frontend cleanup: broad SQL reads,
repeated hot-set reads, 1,000-transaction write controls, consistency checks and
database restart. No agent host builds/tests overlapped the final timing pass.
The repeated Ceto hot set performed real PostgreSQL and kernel RBD block reads
with zero object-store requests. The upload-off write control also made zero
provider requests. Profiles were collected separately from unprofiled results.

Receipt: `artifacts/integration/f7683a7a9a94493799c213c4452452b4/share/.diagnostics/5db41259c7e1427fba8c7bcb34821582/reports/report.json`.
The longer controls are not directly comparable to old 200-transaction cases;
see [PostgreSQL findings](postgresql.md) for counts, CPU/steal and remaining costs.

## Buffered mappings and concurrent sync gates

The write path now buffers bounded decoded mappings, coalesces dirty modification
epochs until upload snapshot capture, and performs device sync outside update
locks while serializing flush/close. Flushed work remains durable; later writes
remain dirty. Validation includes delayed-sync write progress, exact flush
frontiers, close waiting for sync, stale-close ownership, cold metadata corruption,
one-entry mapping-cache eviction, and old-snapshot/newer-write protection.

- 1,788 persistence checks and eight process-kill cases passed. Receipt: `artifacts/crash/8fd46b7e4ecf4d30b64eb998d62f289b/report.json`.
- Both real-kernel sector cases passed with four bounded write workers, including dirty-overwrite progress during new-slot backpressure. Receipt: `artifacts/integration/134e0a223be64d0ea205b3ce8a9e3fa4/ublk-reports-5fb7e9d12b884d36b90f9b6de552fbfa/report.json`.
- Azure 80 and GCS 88 checks, plus all 12 publication SIGKILL cases, passed after the epoch/sync changes. Receipts: `artifacts/cloud/8d28a3a78fd94834b1e25d416ac965e4/{azure,gcs}/report.json`.
- S3's 83 checks also passed after the initial mapping-buffer change: `artifacts/s3/caf82862eb0a4eadb5a7042c2d44365e/report.json`.

These are correctness gates, not a claim of production readiness or a quantified
performance improvement. Write-only concurrency sweeps are recorded separately.

## Conditional upload and bounded coalescing gates

Fresh prepared jobs now use conditional PUT directly, avoiding a redundant
full-object GET. Retried jobs retain lost-response reconciliation. An optional
fixed coalescing window combines low-pressure writes; pressure and prepared
retries bypass it. It keeps no payload backlog in RAM and does not delay local
FLUSH acknowledgement.

- 1,797 local checks and eight process-kill cases passed; receipt: `artifacts/crash/04d0ac4a58a54b2a8586ea60fa594489/report.json`.
- S3 83 checks passed: `artifacts/s3/90eb468e105d444d96c73dba296209c2/report.json`.
- Azure 80 and GCS 88 checks, with six publication SIGKILL cases each, passed: `artifacts/cloud/19e6956cea5f4c029ad6ac2871f4d4c9/{azure,gcs}/report.json`.
- The added request-count assertions verify no pre-PUT chunk GET for a fresh job, one reconciliation GET after a lost response, and one merge GET for an existing object's normal replacement. The background coalescing test verifies hot overwrites combine, remain locally flushable, and pressure bypasses the window.

The current uploader sweep passed all 16 timed phases and both SQL/restart cases:
`artifacts/integration/95c8324eeca24e1995865e658e7f350d/share/.diagnostics/03ab62a20f554f93a4c9551c23c6094e/reports/report.json`.
The preceding mapping/concurrency sweep passed its 25 timed phases and both
SQL/restart cases in the same fixture (diagnostic `cb63878f01104fa4946780819c38b841`).

After collecting these reports, user-requested cleanup removed completed VM
disks, source snapshots, cached VM images and synthetic payloads. About 40.5 GiB
was freed, leaving about 1 GiB of artifacts. Compact reports, source hashes and
logs remain; those old fixtures can no longer resume. Receipt:
`artifacts/validation/cleanup-write-20261208.json`. The fixture for the failed
coalescing-test macro assertion was retained.

## Read regression with consumer caching retained

The main run keeps BlueStore RAM caching enabled, as requested. All 20 measured
200-query batches and both SQL consistency/restart cases passed, with actual
PostgreSQL buffer reads and kernel RBD reads. Idle Ceto batches dispatched no
provider requests. Active batches overlapped 73 PUTs from a bounded SQL writer
(target 25 TPS); both modes completed 1,527 writer transactions. The test records
Ceto frontend bytes without requiring every RBD read to reach Ceto. The optional
backend control clears BlueStore caches and adds that requirement separately.

Main receipt: `artifacts/integration/3945f7d2ce8448cb83033cd5363d554c/share/.diagnostics/bc45af17e29141dd88f17bb86aeab101/reports/report.json`.
The separate Ceto backend control passed ten measured batches and its SQL/restart
case: diagnostic `e7c9cc3d6e11492697c27502c32b865c` in the same fixture.
The compact normal-cache summary is `artifacts/validation/read-regression-20261208.json`.

A previous control attempt failed during native ublk publication with errno -11,
before Ceto read timing began. Its service log reports `wait cqe: Resource
temporarily unavailable`. A VM restart/retry passed; the startup issue is not
resolved by this read test. Failed evidence is retained under diagnostic
`5ea303aab3914beeb782ac9404aabb9a`. The pinned control library uses a CQE peek
after submit-and-wait; this is a lead to investigate, not an established cause.
The test harness now preserves startup errors instead of masking them with a
broken stdin pipe during cleanup. Earlier harness assertions around priming and
legitimate BlueStore cache hits are preserved with their source snapshots too.

The duplicate host image bundles were removed after the run, reclaiming about
2.45 GiB. The original VM disk, required base image, cache paths and failed
startup/assertion evidence remain intact for investigation. Cleanup receipt:
`artifacts/validation/cleanup-read-20261208.json`.
