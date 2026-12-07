---
---
# Validation evidence

Local runs on 2026-12-04, with runtime, S3 and administration updates on 2026-12-07.

## Persistence library

Command: `./scripts/test-lisp.sh`, Debian SBCL 2.5.2, Python 3, Linux local
filesystem, project-local Qlot environment locked to Quicklisp `2024-10-12`: Ironclad 0.61, lisp-binary 1,
Flexi-Streams 1.0.20 and FiveAM 1.4.3.
Persistence tests do not use containers. The main ASDF runtime preloads the
codecs, cloud SDK and Swank/REPL extensions; FiveAM is only loaded by test systems.

- **1,758 FiveAM checks passed**, including the IEEE CRC-32 reference vector, format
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
- Nineteen NBD wire checks compare big-endian greeting, request, reply and
  block-size fields with independent byte vectors, preserving high cookie bits.
  Truncated/trailing layouts and oversized counted fields fail decoding. Six
  synchronized-limit checks ensure invalid changes update neither limit, disk
  budget increases leave the index cap unchanged, and explicit index growth
  permits new sectors while earlier writes remain readable and flushable.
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

- `artifacts/persistence/B866089E1E1ECE23E720E8432116A4EF/`
- `artifacts/crash/0ae0e48e42ef481d88e8aa8cab8d3838/report.json`

All fixtures, including intentional corruption and interrupted-flush files, are
retained locally. This validates the standalone component and process-crash
ordering. It does **not** prove power-loss/device-cache behaviour, real ENOSPC
space reservation, real-network ambiguity handling, distributed fencing,
cross-host takeover, kernel NBD conformance, asynchronous upload or database performance.
Those paths are unfinished; [the protocol](persistence.md) lists the boundaries.

## Native NBD integration

Command: `CETO_LIBNBD=/path/to/libnbd.so.0 ./scripts/test-nbd.sh`, Debian SBCL
2.5.2, Python 3 and libnbd 1.22.2. The tested shared library is retained in the
local evaluation tools; it is not a runtime dependency of Ceto. The
[native server](nbd.md) uses SBCL's bundled `sb-bsd-sockets`.

**Fourteen userspace NBD cases passed** against the actual journal/session API:

- libnbd negotiated fixed-newstyle GO and the persisted geometry at both 512-byte
  and 4 KiB sector sizes, with a 4 KiB preferred size and 1 MiB request cap.
  FLUSH is advertised; FUA is not.
- Seed `20261204`: 600 byte-varying 4 KiB writes, periodic flushes and sampled
  reads, followed by a full 1 MiB comparison with the saved byte model.
- After acknowledged FLUSH, SIGKILL and a new process using the same cache, all
  expected bytes remained readable through NBD. The remote dirty head is a saved
  test oracle imported into the in-memory backend, not a cloud provider.
- Journal exhaustion held a WRITE while a later READ and FLUSH completed.
  Increasing the journal budget through the synchronized API and notifying
  admission resumed that same request on the same connection. A separate index
  exhaustion case resumed only after explicitly increasing the index cap.
- Eight queued writes, including the blocked worker, reserved 32 KiB for eight
  4 KiB bodies. Submitting a ninth request and releasing admission kept peak
  reservations at eight and 32 KiB. The server reserves each slot before receiving
  its payload. No disk-sized RAM allocation is
  implied. General maximum request size is 1 MiB, hence an 8 MiB WRITE queue cap
  plus bounded active-operation scratch buffers; RSS and GC were not measured.
- A deliberately blocked backing read and three queued reads left WRITE and
  FLUSH available. Releasing it returned its earlier captured view. Read queue
  peak was four requests.
- Unknown options, absent block-size negotiation, oversized counted fields,
  duplicate info requests, unknown exports and invalid WRITE flags/alignment/range
  produced the expected replies. Invalid WRITE bodies were drained, preserving
  the next valid command; opaque all-one 64-bit cookies survived unchanged.
- Truncated WRITE bodies were never admitted. Oversized requests/options closed
  before payload allocation. ABORT received its acknowledgement; EXPORT_NAME was
  refused. An existing socket path was protected from replacement.
- An injected generic persistence error returned EIO from FLUSH and poisoned
  subsequent READ/WRITE operations. Corrupting flushed SSD bytes returned EIO,
  rather than zeros or a payload retained in RAM.
- Stopping a listener woke blocked admission and interrupted socket I/O without
  an implicit flush. Idle shutdown removed its socket; replacing the path with
  a test-created file before shutdown preserved that file.

Final report: `artifacts/nbd/27332871f6dd4c80aa808472b25c2ed6/report.json`.
Worker logs, expected model and cache fixtures remain beside it, along with
previous failed runs. Temporary sockets are cleaned only by their exact test
owner. No kernel module, host block device, filesystem mount, container or Ceph
OSD was used. This does not establish kernel-client saturation behaviour,
production performance, power-loss durability, cloud recovery or remote upload.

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

## ZS3 reuse evaluation

The [SDK evaluation](storage-sdks.md) pins ZS3 at
`afa0ad9f0f3d16facb07ae00a7f2271ba4a9f073`. It reproduces short reads returned
with a zero-filled remainder, closed returned streams, uncapped Content-Length
allocation requests and default TLS verification being disabled. The reviewed
runtime patch (74 additions, 13 removals) passes exact/bounded reads, conditional
PUTs with one winner among eight concurrent creates, TLS trust/hostname checks,
timeouts and path-style endpoints. Response limits include PUT error bodies.
Ceto also disables redirects and retries and requests explicit conditional-GET
failure signaling. Patched ZS3 is now a locked runtime dependency.

All 41 captured signatures match the independent botocore S3SigV4Auth reference.
Faults verify lost replies after commit and why default retries are unsuitable
for ambiguous conditional publication. This does not exercise a live cloud.
Final receipt:
`artifacts/evaluation/zs3-20261204/runs/5d0dbb7a53724b36883804746e010d43/report.json`.
The [harness](https://github.com/ralt/ceto/tree/main/evaluations/zs3) describes reproduction and exact-fixture
cleanup. Earlier failed fixtures are retained.

## S3 adapter

Command: `./scripts/test-s3.sh`, with only the local Moto service running.
**75 FiveAM checks passed** over actual HTTP through a fault proxy:

- Conditional writes, private byte buffers, exact version-checked ranges,
  missing keys and stale versions behave according to the object-store contract.
- Short/oversized bodies, invalid ETags, ignored ranges, false error codes,
  redirects, timeouts and lost mutation replies fail explicitly. Captured request
  counts verify that failed operations are not blindly retried.
- Transfer concurrency and body sizes have independent caps. Credential refresh
  happens per request; callback failures are sanitized and release transfer slots.
- A dirty-session claim whose reply is lost can be reconciled by reopening the
  original private cache. Provider outages do not prevent local writes/flushes
  in an attached session, but do prevent unsafe attachment. A fresh cache cannot
  take over a dirty volume.

Report: `artifacts/s3/6bf62052eab8498caf2c781361084050/report.json`.
Successful cleanup removes only keys recorded as created by that test run;
failed fixtures are exported and retained. The main ASDF runtime loads ZS3,
Drakma and the adapter without loading FiveAM.

These initial results cover object primitives and remote ownership markers.
See the offset-chunk results below for subsequent upload/reclamation evidence.
Live-cloud behaviour and kernel NBD/Ceph integration remain unverified.

## Azure and GCS adapters

Command: `./scripts/test-cloud.sh`, with the existing Azurite/tools services and
digest-pinned fake-gcs-server 1.56.1 running locally. **68 Azure and 76 GCS checks
passed** on 2026-12-07:

- Binary object/range operations, private buffers, conditional creates/replacements
  and one successful create among eight concurrent contenders.
- Azure Shared Key authentication is checked by Azurite; an incorrect key fails.
  GCS bearer credentials are placeholders, not real Google authorization proof.
- TLS rejects an untrusted certificate and a trusted certificate with the wrong
  hostname; the explicit trusted CA succeeds for both adapters.
- Known and chunked response bodies are bounded. Short, oversized, malformed-chunk,
  unknown-length, compressed, redirected and timed-out responses fail explicitly.
- Wrong versions/ranges, missing metadata, ambiguous writes and invalid GCS JSON
  identity/generation fields fail. GCS missing-object checks verify the bucket and
  reject missing/forbidden namespaces instead of returning absence.
- Transfer admission rejects without dispatch, and a lost dirty-claim reply
  reconciles through the original cache. Local WRITE/FLUSH remains usable during
  provider outages; unsafe attachment fails.

Receipt: `artifacts/cloud/df28715ef7e344778ec68401947cda48/`, with separate provider
reports and captured targets/condition headers. Successful cleanup is restricted
to the run's recorded keys. Earlier failures and the failed emulator read-condition
probe remain retained; the latter demonstrated that the pinned emulator ignores
read-generation preconditions. Ceto rejects that stale response by inspecting its
returned generation; a separate 412 fixture checks conflict mapping.

The 1,758-check Lisp suite and 75-check S3 HTTP suite also passed after extracting
shared key validation, usage estimates and HTTP test mechanics. Latest S3 receipt:
`artifacts/s3/90abd32cd0d44875a3b1c10a1caf2ba8/report.json`.
That run did not test live Azure/GCS accounts, credential discovery/refresh,
remote payload recovery, reclamation or kernel/Ceph integration. Subsequent
offset-chunk evidence follows.

## Offset-based chunk publication and reads

On 2026-12-07 the replacement passed **1,873 Lisp checks**, **82 S3 checks**,
**76 Azure checks**, **84 GCS checks**, **15 NBD cases**, the original **12
journal/session SIGKILL cases**, and **12 additional chunk-publication SIGKILL
cases** (six each through Azure and GCS).

The journal-segment uploader and its tests were removed. The new checks exercise:

- Repeated overwrites coalesced before upload, stable offset keys, partial chunk
  replacement preserving untouched sectors, and remote reads after reclamation.
- A seeded 200-write byte model across eight sectors, with regular publication,
  reclamation and full-image comparison. No performance inference follows.
- Two distinct chunk PUTs simultaneously blocked in the provider, with the third
  held back by the configured two-worker limit. Local WRITE, READ and FLUSH
  progress while those PUTs wait. A waiting cold read gets a turn before the next
  upload group, and deferred reclamation resumes after its pins are released.
- Lost replies reconciled without a duplicate mutation; newer unflushed writes
  remain local. Missing/corrupt chunks, unexpected versions, damaged catalogs and
  missing recovery metadata fail rather than returning zeros.
- Independent catalog capacity reserved across prepared slots, initialization
  reconciliation, partial worker-start failure cleanup and repeated journal-space
  reuse beyond the configured live-byte budget.
- NBD automatically resumes a WRITE blocked by a full journal after publication
  reclaims space, then returns a coherent mix of remote and newer local bytes.

Each cloud crash case kills a separate SBCL process after preparation, object
replacement, catalog publication, prepared-job removal, reclaimed-frontier
publication or physical hole punching. A new process opens the same private cache
and verifies both sectors after reconciliation and reclamation.

Receipts:

- Lisp: `artifacts/persistence/77D56C1882003272A00FD90C0D17C8AB/tests.log`;
  `journal-allocation.json` records logical and allocated sparse-file bytes.
- S3: `artifacts/s3/12c5aed8591d455681000cac6fe32b0a/report.json`.
- Azure/GCS: `artifacts/cloud/b50e4455f72f46ab98adcef2c815c70a/`, including
  per-provider reports, six crash fixtures, request records and worker logs.
- NBD: `artifacts/nbd/8e26553a6bfb4a9dabc40bedf6325b57/report.json`.
- Original crash cases: `artifacts/crash/6c72499103e44eedb3dca53456633af3/report.json`.

These are local emulator/process-crash results. They do not prove power-loss or
machine-loss tolerance, live-cloud behaviour, hard RSS limits or performance.
Clean detach, a remotely published allocation map, large-volume catalog
efficiency and distributed fencing remain unfinished. Clean caching and the
kernel/Ceph/PostgreSQL lab are described below. See [the chunk design and tradeoffs](chunks.md) and
[database benchmark requirements](stress-testing.md#database-performance-comparison-to-add).

## Clean SSD cache

The optional aging-LFU cache passed **1,909 Lisp checks**, including **36 new cache
checks**, on 2026-12-07. They verify request avoidance on hits, scan resistance,
aging out an old hot set, bounded disk/metadata admission, warm-cache restart,
partial overwrite coherence, damaged-copy refetch and publication progress when
clean cache writes fail. Shrinking/clearing the cache preserves unflushed writes.

Actual HTTP checks passed with the cache enabled: **83 S3**, **80 Azure**, and
**88 GCS** checks, including successful cached reads during a provider outage.
The **12 publication SIGKILL cases** passed again with clean configuration/copies
enabled. All **15 userspace NBD cases** also passed.

Receipts:

- Lisp: `artifacts/persistence/AA8C329A8236E2709840070A162955F8/tests.log`.
- S3: `artifacts/s3/7681d6d91f844efcaee755fdf7aae176/report.json`.
- Azure/GCS: `artifacts/cloud/b6ee3860d83f4ce9b958514131bc6206/`.
- NBD: `artifacts/nbd/9e3f2eef20054f298e52148832a498b7/report.json`.

Payloads remain on disk; only capped metadata is retained. These tests establish
correctness/cardinality bounds, not a hard RSS limit, performance result or
machine-loss guarantee. See [the cache policy and tradeoffs](clean-cache.md).

## Bounded upload indexing and bulk payload codecs

The real BlueStore bootstrap exposed repeated whole-journal scans during chunk
preparation. Upload now uses rebuildable, bounded sector references and reads
only the selected records for one chunk. An indexed sector can retain one older
flushed reference beneath its latest unflushed write. No payload queue is added.

**1,931 Lisp checks** passed on 2026-12-07. New checks cover flushed/unflushed
overwrite separation, partial-publication restart, current-source corruption and
preparation reading less than 4 MiB from a journal containing over 32 MiB of
repeated writes. This is an IO-bound regression, not a throughput benchmark.
Independent SHA-256 fixtures verify that bulk payload codecs preserve version-1
wire bytes and reject invalid lengths. Fixed headers still use lisp-binary.

The final codec/index combination also passed **83 S3**, **80 Azure**, **88 GCS**
and **15 NBD** checks. The original **12 journal/session SIGKILL cases** passed.
The indexed uploader separately passed all **12 cloud publication SIGKILL cases**
before the byte-compatible bulk codec change.

Receipts:

- Lisp: `artifacts/persistence/396D0C5861402E943E7BC9479C7F846B/tests.log`.
- S3: `artifacts/s3/083d4125c95643bf99e455874a194343/report.json`.
- Azure/GCS: `artifacts/cloud/a73436f558d840328265291766503ffc/`.
- NBD: `artifacts/nbd/924aaade6d6844eca16dc9045fd35071/report.json`.
- Journal/session crashes: `artifacts/crash/8ca8f6037299439aace000d36e038b38/report.json`.
- Indexed-uploader publication crashes: `artifacts/cloud/3d14867ab3f64ab0b71c8f6ddbabbe34/`.

These establish local correctness and bounded preparation IO, not hard RSS limits,
cloud performance or machine-loss safety. FLUSH/work selection still scan bounded
metadata; disk-catalog lookup and replacement still have linear costs.

## Bounded RAM catalog cache

The discardable catalog cache passed **1,962 Lisp checks**, including **31 new
checks**, on 2026-12-07. They cover independent entry/byte limits, eviction,
caller mutation isolation, insertion shifting cached positions, replacement
coherence, uncached absence, damaged/missing disk metadata and failure after
catalog rename. A warm cache cannot replace the disk's authority.

The cache-enabled code also passed **83 S3**, **80 Azure**, **88 GCS**, all **12
publication SIGKILL cases** and **15 NBD cases**. Retained metadata has capped
cardinality and byte-vector storage; these are not hard process RSS measurements.

Receipts:

- Lisp: `artifacts/persistence/30BBB5D70C6237EE1890E293206EC6AF/tests.log`.
- S3: `artifacts/s3/3f2d1311593740f88a25b9aa826794f3/report.json`.
- Azure/GCS: `artifacts/cloud/89951af277504d54b7198bc8c56dff77/`.
- NBD: `artifacts/nbd/27c34c1dfc46470f8c981d319febfd39/report.json`.

## Kernel NBD, Ceph RBD and PostgreSQL

The private KVM lab completed a matched direct/Ceto comparison on 2026-12-07.
Both clusters used three real BlueStore OSDs, replicated RBD (`size=3`,
`min_size=2`), ext4 and PostgreSQL 16 with fsync, synchronous commit, full-page
writes and data checksums enabled. The baseline used sparse loop disks; Ceto
used real kernel NBD disks and a local Azurite object store.

All **four cases passed**: approximately 22.5 MiB and 157.0 MiB databases in each
mode, with ten-second cold/warm TPC-B-style SQL phases, balance/history checks
and database restart verification. Ceto used a 64 MiB SSD cache and separately
bounded 1 MiB/1,024-entry RAM metadata cache per OSD. Its 64 MiB timed journal
budget remained separate from those caches.

| Backing | Database | Cold TPS | Warm TPS |
| --- | ---: | ---: | ---: |
| Direct Ceph | 22.5 MiB | 339.23 | 296.59 |
| Direct Ceph | 157.0 MiB | 315.44 | 346.85 |
| Ceto | 22.5 MiB | 9.30 | 24.93 |
| Ceto | 157.0 MiB | 4.48 | 12.79 |

Receipt: `artifacts/integration/0d99cd8d8cfb4f6e85bdd0651060bb49/reports/report.json`.
The original VM, private caches, exact source snapshot, image/package versions,
per-transaction logs and provider/cache counters are retained. The VM and test
emulators were stopped after collection; data was preserved.

An earlier pre-metadata-cache attempt completed the small database but timed out
while initializing the larger one. Its report remains failed and is preserved
under `artifacts/integration/474860b494ed4e6d8a08e7569c50be35/`. See the
[testing findings](postgresql-findings.md) for all measurements, harness fixes,
live profiling and remaining upload amplification.

These short runs validate the full local integration path and expose prototype
costs. They do not prove sustained throughput, cloud performance, machine-loss
recovery or a working set larger than cache. Timed SSD-cache evictions were zero;
total database size alone does not establish cache pressure. See the
[reproduction guide](integration.md) and [broader benchmark requirements](stress-testing.md#database-performance-comparison).

## PostgreSQL block reads and codec-copy correction

The follow-up diagnostic on 2026-12-07 required SQL reads to leave PostgreSQL's
buffers and reach kernel RBD; Ceto cases also recorded NBD session reads. Both
clusters reused their original private VM disks and cache paths. All **ten
unprofiled cases passed**, with balance/history checks and restart verification
in both modes. Durability settings remained enabled.

The final Ceto broad-range cases recorded **12,872/12,766 PostgreSQL block
reads**, **153.8/107.4 MiB kernel RBD reads** and positive NBD read payloads.
The warm case recorded 111 SSD-cache evictions. A smaller hot set also reached
RBD; it recorded one object GET, so it was mostly local rather than entirely
network-free. Upload-paused warm writes recorded no PostgreSQL block reads or
provider requests, isolating a substantial local persistence cost.

CPU profiles exposed byte-at-a-time payload copying in generic memory-stream
operations. Bounded array copies and decoding within validated frame slices
improved the three SQL read cases by about 2.5–2.7 times. Checksums, format bytes
and persistence barriers remain unchanged. **1,969 Lisp checks passed**,
including seven new slice-bound, library-compatibility and corruption checks.
Independent golden payload hashes remain unchanged.

The same runtime passed **83 S3**, **80 Azure**, **88 GCS**, **15 NBD**, the
original **12 journal/session SIGKILL cases** and all **12 cloud publication
SIGKILL cases**. The extracted Swank test client also passed the live
administration harness.

Receipts:

- Lisp: `artifacts/persistence/D3245C081BA6D5BC5BEA68C53A012B1E/tests.log`.
- S3: `artifacts/s3/a50e7d9949d94b1abca009eca9e97ff3/report.json`.
- Azure/GCS: `artifacts/cloud/012b0051e60f40f89fd1aa9c1a6aadee/`.
- NBD: `artifacts/nbd/68b347c63dfc4f42956a9cd7c0739eae/report.json`.
- Journal/session crashes: `artifacts/crash/035b28ece71341438a0b12808de2312d/report.json`.
- Swank: `artifacts/admin/7d44a874ff774f568b64e1a020be8080/report.json`.
- Codec component: `artifacts/performance/codec-copy-20261207/`.
- SQL comparison and local-flush receipts are under the original integration
  fixture's `share/.diagnostics/`: `7f91d269812a4ede835e9697aa0aa964/`,
  `bdc1f3d4188b4172a9f68937548be964/` and
  `f6d7867d324b4a4d94390ceb362d70f1/`.

Warm writes remain slow: about 47 transactions/s with uploads running, 60 with
uploads stopped, versus 647 for direct Ceph. The local component measured
2.18 ms for a journal write/flush versus 0.32 ms for a regular-file overwrite
and fsync; Ceto currently needs three sync calls per flush. These are short,
shared-host diagnostic results on evolving datasets, not production capacity
figures. See [the findings](postgresql-findings.md) for aligned comparisons,
remaining costs and limits, and [the reproduction guide](integration.md#diagnose-read-and-local-commit-costs).

## Live administration and operational statistics

`./scripts/test-admin.sh` exercises the real loopback Swank listener (SLIME 2.30)
without requiring Emacs. Twenty immediate start/stop cycles verify listener
registration before shutdown. The harness verifies actual IPv4 loopback binding,
duplicate-listener rejection, live evaluation and counter inspection, reconnects,
listener stop with an existing connection preserved, and restart on the same
port with the same live Lisp state. Runtime loading includes Swank's bundled
REPL extensions and excludes FiveAM. A separate launcher smoke test started on an
ephemeral port, inspected its state and stopped cleanly.

Report: `artifacts/admin/d5ba61fee2bf464ab46a2439e5c227fb/report.json`.
This verifies the server protocol with a small client; an interactive Emacs
session and a saved executable image were not tested.

The persistence suite includes concurrent counter updates (eight threads, 800
successful calls), error/nonlocal-exit accounting, preservation of live debugger frames, independent snapshots,
successful byte totals and local flush/capacity state. Deterministic cost checks
cover request units, storage byte-hours, egress, known zero rates, missing inputs
and invalid units. HTTP faults verify ambiguous PUTs remain dispatched attempts;
a transfer-budget rejection is counted without dispatch. This measures API/SDK
usage, not provider billing, remote inventory, process RSS or throughput.
See [live operations](operations.md) for counter semantics and usage input.

## Existing implementation comparison

The [alternatives comparison](alternatives.md) reviews pinned s3backer, GlideFS
and ZeroFS sources against Ceto's contract. A focused GlideFS release test
confirmed local FLUSH and retained-cache recovery, but reproduced stale reads
after dirty-cache loss and after corruption of a flushed WAL record. Reports,
remote objects, cache fixtures and the harness are retained under ignored local
`artifacts/comparison/glidefs-20261204/`. No candidate was tested beneath
BlueStore and these results do not establish comparative performance.
