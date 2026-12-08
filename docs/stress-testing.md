---
---
# Stress testing

These tests currently exercise real RBD and BlueStore on sparse files. They are
the regression baseline for plugging ceto in later. They do not yet test
ublk, object-backed volumes, or independent-machine loss. The separate
`./scripts/test-lisp.sh` suite now exercises the local persistence library;
see [its protocol and limits](persistence.md) and [recorded evidence](../notes/validation-evidence.md).

## Random I/O with an integrity oracle

```sh
./scripts/lab.sh up
./scripts/lab.sh stress
STRESS_SECONDS=3600 STRESS_WORKERS=8 STRESS_IMAGE_MIB=128 STRESS_SEED=42 ./scripts/lab.sh stress
```

Each worker writes and reads an independent RBD image. The workload is 70% random
writes and 30% checked random reads, with aligned 4/16/64/256 KiB requests.
Block contents are deterministic pseudorandom bytes derived from the seed,
worker, generation and block index. Overlapping writes update an independent
expected-state model. Unwritten blocks must read as zeros.

Every 100 operations, flush and verify sampled blocks. Every 500 operations,
create a snapshot and clone, check bytes, mutate the clone, and prove that the
parent and snapshot remain unchanged. At the end, always exercise snapshot/clone
isolation and read-check EVERY block of each image. These extra reads and clone
operations are excluded from the ordinary operation counters.

Adjust `STRESS_VERIFY_EVERY` and `STRESS_SNAPSHOT_EVERY` to change those intervals.
The requested duration covers the workload loop; final verification adds time.
The suite caps images at 4 GiB total to leave space in this lab's 8 GiB OSDs.
Workloads share the same RADOS cluster and pool, but do not concurrently overwrite
one image. Multi-writer RBD semantics are not being tested.

## Repeat complete process restarts

```sh
RESTART_CYCLES=10 ./scripts/lab.sh restart-stress
```

Each cycle writes a known payload, restarts all three OSDs and the monitor, and
verifies it before cleanup. This is orderly process-restart stress with retained
disks. It is not crash-during-write, cache-loss, or power-failure testing.

For a stronger restart check of random data, retain a successful stress run,
restart the cluster, then verify every byte against its saved final model:

```sh
STRESS_KEEP=1 ./scripts/lab.sh stress
# Use the run ID printed above:
./scripts/lab.sh restart-check
./scripts/lab.sh stress-verify <run-id>
./scripts/lab.sh stress-clean <run-id>
```

This checks final, successfully completed writes across an orderly restart.
It does not resolve ambiguous writes from a killed workload client.

## Reports and failures

Random stress reports live in the Ceph named volume at
`/state/stress/<run-id>/`: parameters, per-worker expected models and JSON results.
Results include operation counts, bytes, full-scan counts, snapshot checks and
p50/p95/p99 end-to-end operation latency from a bounded sample of recent ops.
This is a correctness stress suite, not a pure storage latency benchmark: Python
pattern generation and validation affect the timing. A seed fixes each worker's
operation sequence; elapsed-time stopping and scheduling still change total ops.

Successful runs remove only their own RBD fixtures and retain reports. Failures
retain the images, snapshots and clones for investigation. The saved model is
the latest state observed by this client; it is NOT an external crash-recovery
oracle for ambiguous writes or abruptly killed clients.

```sh
docker compose cp ceph:/state/stress ./artifacts
# After investigating, remove only fixtures from that exact recorded run:
./scripts/lab.sh stress-clean <32-character-run-id>
```

Set `STRESS_KEEP=1` to preserve successful fixtures too. They consume real space;
clean them before accumulating many runs. No test sweeps unrelated pool contents.

## Integration tests to add

Some cases now run against the standalone persistence library. Repeat them
through the ublk and Ceph layers in the [integration lab](integration.md).

- Kill the Ceto process after local persistence but before its reply.
- Interrupt mapping updates or corrupt required metadata; reject unsafe recovery.
- Restart with a surviving dirty cache; retain every successfully flushed write.
- Delete a dirty cache while uploads are paused; refuse stale attachment and
  exercise Ceph's failed-disk replacement/recovery workflow.
- Drain cleanly, lose the clean cache, and attach from remote state safely.
- Interrupt upload, catalog publication and local clean-state changes at every boundary.
- Fill dirty cache slots under a remote outage; exercise bounded backpressure.
- Attempt concurrent owners; verify fencing prevents stale acknowledgements.
- Run RBD stress with scrub/backfill traffic and observe cache admission.

<a id="database-performance-comparison-to-add"></a>

## Database performance comparison

Use PostgreSQL or MariaDB with an application transaction workload: reads with
hot records, index lookups, inserts and updates, and normal durable commits.
Prefer an application replay or documented application fixture with a realistic
query mix and access skew. Generic database benchmark presets can supplement
that fixture, but are not evidence that an application's access pattern matches.
Uniform random disk reads remain a useful stress bound, not our headline
application benchmark. The [private VM lab](integration.md) now runs a matched
Ceph/RBD/PostgreSQL comparison with a skewed SQL workload. Its
[initial findings](benchmarks.md) are short integration measurements; the
broader study below still needs longer runs and measured cache pressure.

Compare identical database versions, schemas, datasets, transaction sequences,
durability settings, filesystem, CPU and memory on native disk and on Ceto.
Keep database buffers and OS page-cache conditions controlled and report them;
a database served entirely from RAM says little about either disk. For Ceph,
compare the same replicated RBD setup with native OSD disks and Ceto-backed OSD
disks. Do not mix a raw local-disk baseline with a replicated Ceph treatment.

Test both of these regimes, with cold-start and warm runs in each:

- Active pages fit in Ceto's available cache, while still requiring disk I/O
  beyond the database/OS memory caches. The total volume may be much larger.
- Active pages exceed the cache. Increase the ratio in recorded steps and
  measure the penalty and upload/backpressure behaviour as locality decreases.

Record total dataset size separately from measured active pages, local SSD
capacity, dirty-data budget and memory. Repeat the same workload and load levels;
report transactions/second, commit/transaction p50/p95/p99 latency, errors, cache
hits, cold reads, dirty lag, time blocked in admission, CPU, and remote bytes and
requests. Include steady runs long enough to expose the sustained upload limit,
plus bursts and recovery after bursts. Avoid reporting a short run that merely
fills the dirty cache as sustainable throughput. Retain SQL/workload seeds,
configuration, byte/request counters and latency distributions so the comparison
can be reproduced locally. Correctness/recovery gates must pass before timing.
