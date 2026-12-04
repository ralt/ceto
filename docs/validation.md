# Validation evidence

Local runs on 2026-12-04.

## Persistence library

Command: `./scripts/test-lisp.sh`, Debian SBCL 2.5.2, Python 3, Linux local
filesystem, project-local Qlot environment locked to Quicklisp `2024-10-12`: Ironclad 0.61, lisp-binary 1,
Flexi-Streams 1.0.20 and FiveAM 1.4.3.
No running containers. ASDF declares the codecs as runtime dependencies and FiveAM
only for `ceto/tests`.

- **1,679 FiveAM checks passed**, including the IEEE CRC-32 reference vector, format
  version rejection, cache identity mismatch/corruption and exclusive locking.
- Logical sector geometry persists across reopen. A 512-byte-sector journal
  flushes/replays; invalid geometry and cache/remote sector mismatches fail.
- Conditional create/update rejects stale versions; 16 concurrent conditional
  creates produce one winner. A dirty marker refuses same-cache and fresh-cache
  claims. These tests use an in-memory object store, not a cloud provider.
- Journal budget includes framing and repeated writes; a capacity rejection
  leaves previously accepted writes flushable. There is no reclamation yet.
- Seed `20261204`: 1,500 overlapping writes to a 16 KiB byte model, with 42
  flush/reopen/full-model comparisons. Expected bytes and model progress are
  saved before verification; fixtures remain available on failure.
- Corruption inside the committed prefix, a truncated committed record, corrupt
  or missing frontier, and a valid-checksum frontier with another journal
  generation fail open. A partial tail beyond the validated frontier is removed.
- Injected errors after journal sync, frontier-file sync, frontier rename and
  directory sync poison the open journal; reopening recovers a whole boundary
  and preserves the earlier successful flush.
- Corruption discovered during live replay applies no callbacks and poisons
  the journal, preventing later writes/flushes from acknowledging more data.
- Frozen pre-Ironclad identity, journal and frontier files replay correctly;
  appending and flushing a new record preserves that existing version-1 state.
  Four compatibility assertions supplement the original 127 checks.
- Another 38 checks cover the session gate: aligned writes/flushes after claim,
  same-host reopen with acknowledged bytes, closed-handle rejection, and refusal
  of missing/corrupt owners, replaced journals, copied paths, changed machine
  identity or a changed remote owner. A competing cache cannot attach.
- Injected claim interruption after owner-file sync, directory sync or remote
  publication, plus simulated requests failing before or after a conditional
  commit, return no session. Reopen reconciles the same persisted owner. Once
  attached, writes and local flushes continue with the test store offline.
- Loading `ceto` alone leaves FiveAM unloaded. The named geometry test runs twice
  in the same Lisp process, passing nine checks each time with distinct retained
  fixture directories. Failed FiveAM results make the ASDF/script run exit nonzero.
- The overlay adds 1,476 checks: accepted-write visibility, overlapping sectors,
  private input/output buffers, invalid ranges, guarded raw journal writes,
  incompatible recovery records, and malformed cached sectors failing as errors.
  Publication faults poison the session until recovery, preserving the previous
  successful flush. Synthetic backing tests reject missing/short/unknown replies
  and propagate outages; only explicit holes become zeros.
- Seed `20261204`: another 700 session operations at each of 512-byte and 4 KiB
  sector geometry, with byte-varying writes, checked reads, flushes and 22 total
  reopen/full-model comparisons. Accepted and durable models remain separate;
  an unflushed tail is discarded on reopen. Expected models and RNG progress are
  retained. This is a correctness workload, not a performance benchmark.
- A semaphore-controlled backing read blocks while a concurrent write and local
  flush complete. The original read returns its captured older view; later reads
  see the new write. Fully covered reads succeed with the test backing offline.
- Sixteen independent-memory-budget assertions verify a 1 TiB logical volume
  with a 1 GiB journal budget and a two-entry index: a third dirty sector is
  rejected before append, 1,024 overwrites retain two metadata references, and
  accepted writes still flush. Disk corruption is observed on read instead of
  being hidden by a RAM payload copy. Streamed replay advances record by record;
  recovery with too small an index cap fails attachment. A single read-buffer
  permit rejects another read while local writes/flushes continue.
- Eighteen declarative-codec assertions verify exact encoding/decoding of all
  six layouts against independent Python `struct`/`zlib` byte vectors. Valid-CRC
  records claiming oversized payloads/paths, insufficient input, and truncated or
  trailing fixed fields fail decoding. Original pre-library journal fixtures also
  remain readable. Ceto validates field lengths before lisp-binary allocates arrays.
- **Twelve separate-process SIGKILL cases passed**: partial uncommitted append,
  journal synced, frontier synced, frontier renamed, directory synced, flush
  acknowledged, and cache-lock exclusion/release after process kill. The parent
  waits for an explicit boundary receipt before killing the child. Recovery
  preserves all acknowledged bytes; unacknowledged writes follow the observed
  atomic rename boundary on this filesystem. Five additional cases use the session
  API, killing after append, overlay publication, write acknowledgement, journal
  sync or acknowledged flush. They reattach and read through the rebuilt overlay
  in a fresh process. Their remote dirty head is a frozen test
  oracle imported into a memory backend, not a durable cloud adapter.

Final run fixtures:

- `artifacts/persistence/5E5C6AD75F52BB24CE961F3B46288CC6/`
- `artifacts/crash/0ec3ded8b2f34c68ae11b8598839f452/report.json`

All fixtures, including intentional corruption and interrupted-flush files, are
retained locally. This validates the standalone component and process-crash
ordering. It does **not** prove power-loss/device-cache behaviour, real ENOSPC
space reservation, real-network ambiguity handling, distributed fencing,
cross-host takeover, NBD conformance, asynchronous upload or database performance.
Those paths are unfinished; [the protocol](persistence.md) lists the boundaries.

## Ceph baseline

- Shell syntax, Python compilation and Docker Compose configuration checks.
- Real Ceph v19.2.3: three BlueStore OSDs, distinct logical CRUSH hosts,
  replicated RBD pool (`size=3`, `min_size=2`).
- Three 8 GiB sparse files: approximately 417 MiB allocated each at initial setup.
- RBD import/write/export, snapshot and clone isolation smoke test.
- Moto and Azurite: create-if-absent, byte-range reads, conditional update and
  rejection of stale conditional writes.
- Seeded random stress: 30-second workload, four workers, 16 MiB per image,
  seed `20261204`, snapshot interval 100 operations.
- **6,300 ordinary I/O operations; 67 snapshot/clone checks; no byte mismatches.**
  Every block of all four images was checked after the workload.
- Two complete monitor/OSD restart cycles with known-payload verification.
- After those restarts, every block of all four retained random-stress images
  still matched its saved final expected model.
- Exact-run cleanup removed the test images; the RBD pool was empty afterward.

Stress run: `b4a8a429c2ba4c54b9a047cf97155aaf`. Raw JSON, expected models and the
retained-verification receipt are in ignored local
`artifacts/stress/b4a8a429c2ba4c54b9a047cf97155aaf/` and the Ceph named volume.
An earlier eight-second bootstrap run also passed (1,000 operations and 24
snapshot/clone checks). Those earlier reports retain the provisional project name.

### Scope

This validates the baseline and test harness, independently of the persistence
library above. It does not exercise a Ceto NBD service, journal, uploader,
dirty-cache-loss detection or object-backed BlueStore. No power-loss, actual
disk-loss, cloud-provider durability or physical multi-host failure guarantee
has been tested. Restart
stress is orderly process restart on retained disks.

Moto is an in-memory S3 API emulator, not durable storage. Azurite persists to a
named volume. All containers share one physical host. Ceph has no manager and
uses lab-only disabled authentication, so HEALTH_WARN is expected; `ceph -s`
PG/capacity statistics may show zero without the manager. Direct RBD data tests
and OSD/pool queries establish the tested state.

The lab is stopped after validation, with named volumes and reports retained.

## SBCL service evaluation

**Result:** native SBCL NBD and provider-neutral object-storage adapters are
feasible. This supports the language/runtime choice, not a production-readiness
claim. Prototypes remain outside the service source tree.

Environment: Debian SBCL 2.5.2, libnbd 1.22.2, Drakma 2.0.10, Ironclad 0.61 and
CFFI 0.24.1. The native NBD prototype used a 1 MiB flat file, a separate reader
and write-admission worker, simulated dirty-byte credits and a local stdin REPL.

Passed:

- Existing libnbd client negotiated, wrote, read and flushed the volume.
- A waiting write did not prevent a later read or flush of completed writes.
- Redefining the admission function from the REPL resumed a waiting write on
  the same connection without restarting the process.
- Eight queued 64 KiB writes stayed bounded at 512 KiB of queued payload.
- Seed `20261204`: 2,500 random 4 KiB writes, 503 flushes, sampled reads and a
  full 1 MiB byte comparison, with three forced full garbage collections.
- After a successful flush, process kill and restart retained the expected
  flat-file contents. This did not exercise journal replay or power loss.
- Injected flush failure returned an I/O error. Rejected write payloads were
  drained correctly; invalid flags, bounds, commands, oversized requests and
  truncated payloads did not corrupt subsequent valid I/O.
- Both native Lisp storage adapters passed binary round-trips, range reads,
  create-if-absent, conditional update, stale-update rejection and cleanup of
  their successful test fixtures against Moto and Azurite.
- The Lisp S3 SigV4 signer matched an independent botocore fixed-input reference.
  Moto does not validate authentication; no live AWS authentication was tested.
- Azurite accepted Shared Key signatures and rejected a deliberately invalid
  signature. Duplicate creation returned `409 BlobAlreadyExists`; stale updates
  returned `412`. The adapter must preserve that distinction.

The comparison nbdkit 1.42.3 probe used a C plugin. With 1, 2 and 4 workers,
occupying every worker with blocked writes prevented a later read and flush
from reaching their callbacks until the writes were released.

### Limits and retained evidence

A full bounded input queue eventually stops the native socket reader too. Later
requests on that byte stream may then wait behind write payloads. Queue depth
must be matched to the supported client, and kernel NBD saturation still needs
testing. The prototype did not guarantee progress past unlimited queued writes.

These short local runs do not establish production throughput or GC latency.
They also do not test Ceto journal durability, fencing, dirty markers, upload
reconciliation, remote garbage collection, TLS, credential refresh, real cloud
providers or Ceph over NBD. Those remain implementation and validation work.

Sources, successful reports, earlier failed fixtures and logs are retained under
ignored local `artifacts/evaluation/sbcl-20261204/`. Final NBD run:
`0d240e813d1d41339df837e8cc9016d4`. Failed Azure fixture
`ceto-lisp-eval20261204b` is retained in the lab volume after the duplicate-create
status check was corrected; successful fixtures were removed. The emulators
were stopped afterward without deleting their volumes.

## Existing implementation comparison

The [alternatives comparison](alternatives.md) reviews pinned s3backer, GlideFS
and ZeroFS sources against Ceto's contract. A focused GlideFS release test
confirmed local FLUSH and retained-cache recovery, but reproduced stale reads
after dirty-cache loss and after corruption of a flushed WAL record. Reports,
remote objects, cache fixtures and the harness are retained under ignored local
`artifacts/comparison/glidefs-20261204/`. No candidate was tested beneath
BlueStore and these results do not establish comparative performance.
