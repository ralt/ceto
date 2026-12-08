---
published: true
title: Benchmarks and workload sizing
---
# Performance depends on what stays local

Ceto trades local disk capacity for object-storage capacity. Its performance
depends on how much useful data fits on SSD, how quickly changes can be uploaded,
and the CPU and storage available to both foreground IO and background work.

## Reads: locality matters

A read served from SSD avoids an object-storage round trip. Reads outside the
local cache fetch remote objects, so workloads with a small hot set can behave
very differently from scans across a large dataset. Total database size alone
does not describe that hot set.

## Writes: local durability, shared resources

A flush persists data on the local SSD. It does not wait for an upload. Background
workers nevertheless share CPU, device bandwidth and brief cache locks with
foreground IO. Upload capacity must keep up over time; otherwise new writes
wait at the dirty-data limit.

Small changes can replace larger remote objects. Larger objects reduce request
counts but increase transfer after scattered updates. Measure both latency and
provider traffic when choosing a cache size and upload configuration.

## PostgreSQL reference workload

The local benchmark runs PostgreSQL through ext4 and replicated Ceph RBD. It
compares three ordinary BlueStore OSD disks with three Ceto-backed OSD disks.
Both modes retain Ceph replication and PostgreSQL durability settings.

The write workload is a seeded TPC-B-style SQL transaction with Zipf locality.
It is not a certified TPC result. A 157 MiB database has ten branches and
100 tellers; account accesses select from 100,000 rows, so the active account
range is smaller than the full database. Tests use four and eight SQL clients.
Database size alone does not establish how much of the working set fits in cache.

## Write reference results

Measured on 2026-12-08 using native ublk, with uploads enabled in every Ceto
phase. Each measured phase lasted 20 seconds. SQL balance/history checks and
database restart checks passed in both modes. Throughput is transactions per
second (TPS); ranges show repeated measurements of the same configuration.

| Clients | Local OSDs | Ceto, immediate | Ceto, 250 ms |
| --- | ---: | ---: | ---: |
| 4 | 456–669 | 217–239 | 301 |
| 8 | 216–727 | 307–324 | 378 |

A short upload window lets repeated writes combine before replacing remote
objects. It does not delay a local flush. In these samples, the 250 ms window
reduced PUT requests per transaction by roughly 47–60% with four clients and
27–49% with eight. Its p95 transaction latency was 29 ms and 50 ms respectively.

Foreground TPS does not include the time needed to finish outstanding uploads.
Including that final drain, the four-client Ceto results were 158–182 TPS for
immediate uploads and 218 TPS with the window. Eight-client results were
225–293 TPS and 235 TPS respectively. Batching therefore did not consistently
improve throughput including all deferred work. It remains optional, disabled by
default. More upload workers also trade foreground latency against drain time.

The direct-disk repetitions varied substantially despite ample idle CPU. These
short, sequential measurements on shared storage do not establish a fixed
slowdown ratio, sustainable throughput, or a production sizing recommendation.
They show that writes still have a substantial cost beneath BlueStore even when
active data benefits from the local cache.

### SQL read queries

The read reference keeps **BlueStore's RAM cache enabled**. Reads satisfied there
retain Ceph's usual fast path. Ceto records any remaining block IO; a read that
does not reach it is a valid cache hit in the consumer.

Each batch runs 200 seeded range-aggregate queries. Broad ranges span the
157 MiB database. The cached case uses eight regions, with three idle repetitions
and five alongside a SQL writer targeting 25 transactions/s. The guest OS page
cache is dropped before hot batches to exercise RBD; BlueStore caching remains
in place. Both modes pass PostgreSQL balance/history and restart checks.

| Read workload | Local OSD queries/s | Ceto queries/s |
| --- | ---: | ---: |
| Broad ranges, cold | 456 | 26 |
| Broad ranges, warm | 820 | 59 |
| Cached hot set, idle | 1,503–1,837 | 1,545–1,827 |
| Cached hot set, active writer | 1,785–1,883 | 1,364–1,447 |

Ranges include every repeated batch. The cached idle Ceto batches made no
object-storage requests, and their p95 query latency was 0.92–0.99 ms. With the
writer and uploads active, Ceto p95 was 1.02–1.29 ms. PostgreSQL and RBD counters
confirmed block reads in every batch. Cached read samples retained at least 36%
guest CPU idle time.

These results show how a small hot set can stay close to local-disk performance,
while background writes and uploads still have a cost. Broader reads that fetch
remote objects have much longer latency tails. The paths perform different
physical IO; short single-host samples do not establish a general advantage or
fixed slowdown ratio.

### Reference configuration

- One KVM guest with **12 vCPUs and 8 GiB RAM**, on an AMD Ryzen 7 7840U host
  with 8 physical cores and 16 hardware threads.
- Ceph 19.2.3, three 8 GiB BlueStore OSD disks, replicated RBD with three copies
  and a 512 MiB memory target per OSD.
- **64 MiB payload cache per Ceto OSD**, separate bounded metadata caches,
  1 MiB remote objects and two upload workers per OSD. Write measurements
  used a 512-entry mapping buffer, one write worker and an eight-request queue.
  Read measurements used the default 128 mapping entries and no upload batching.
- PostgreSQL 16, 4 MiB shared buffers, a 128 MiB container memory limit, Zipf locality. Write phases used four/eight
  clients; the separate read reference used one. Fsync, synchronous commit, full-page writes and
  data checksums were enabled.
- Azurite supplied the object-store API. The emulator and all VM disks shared
  the same physical host and storage.

The Ceto write phases shown above averaged 27–37% guest CPU busy time and
19–27% idle time, with under 1.1% steal time. IO wait was 43–46%. CPU was
available, while the database, OSDs, cache and object-store emulator shared local
storage. A cloud object store would change that resource-sharing pattern as well
as network latency and service limits.

## Applying a benchmark to your workload

Keep these conditions in view when reading results:

- **Hot data and write bursts.** Leave SSD room for unpublished writes as well
  as data that benefits from being cached.
- **CPU and local storage.** Upload work competes for both, even when its network
  requests are asynchronous.
- **Object-store behavior.** A local emulator shares host resources and does not
  model cloud latency, throttling or network costs.
- **Durability and replication.** Compare equivalent flush settings and replica
  counts. Ceto runs beneath the consumer's existing storage stack.

Use the repository's [reproduction guide](https://github.com/ralt/ceto/blob/main/docs/integration.md)
to run the same workload. Short single-host benchmarks describe those conditions;
they do not establish sustained production capacity or machine-loss tolerance.
