# Validation evidence

## Latest Ceph/PostgreSQL run: 2026-12-08

All four 30-second transaction cases and all ten diagnostic cases passed with
12 vCPUs and unchanged 8 GiB RAM and cache budgets. SQL consistency and restart
checks passed in both modes. CPU utilization and pressure counters establish
aggregate CPU headroom; shared local IO remains part of the test conditions.

- Matrix: `artifacts/integration/4a0888abdaaf4e489eac6f65d0fd6a7b/reports/report.json`
- Diagnostics: `artifacts/integration/4a0888abdaaf4e489eac6f65d0fd6a7b/share/.diagnostics/0e39c4a2b5a4469fa81ff0888bca83cc/reports/report.json`

See [engineering notes](postgresql.md) for the controls and resource counters,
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

See [the lab](../docs/integration.md) and [findings](postgresql.md) for settings,
latency, block-read evidence, profiles and remaining costs.

## SBCL service evaluation

The native Unix-socket NBD service, approved cloud SDKs, declarative codecs and
live Swank inspection are loaded by the main ASDF system. Library feasibility
alone does not establish production readiness. Clean detach, distributed fencing,
production deployment and device power-loss behavior remain unfinished or unverified.

## Existing implementation comparison

The [alternatives comparison](../docs/alternatives.md) records pinned source reviews and
a focused GlideFS conformance experiment. Its retained fixtures describe that
experiment's source revision, not the current Ceto storage format.
