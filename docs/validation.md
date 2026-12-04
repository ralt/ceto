# Validation evidence

Local runs on 2026-12-04.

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

This validates the baseline and test harness. Ceto's NBD service, local journal,
uploader, dirty-cache-loss detection and object-backed BlueStore are NOT yet
implemented. No crash-during-write, power-loss, actual disk-loss, cloud-provider
durability or physical multi-host failure guarantee has been tested. Restart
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
