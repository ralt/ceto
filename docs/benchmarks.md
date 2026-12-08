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

A separate read reference runs 200 seeded range-aggregate queries with the same database
and cache budgets. Both paths record PostgreSQL buffer misses and kernel RBD
reads. The cached case uses a smaller eight-region hot set, repeats those queries,
then drops the guest OS page cache before timing. Throughput below is queries
per second.

| Read workload | Local OSDs | Ceto |
| --- | ---: | ---: |
| Broad ranges, cold | 242 | 22 |
| Broad ranges, warm | 690 | 35 |
| Cached hot set | 1,270 | 1,543 |

The broad workload fetches data beyond the local cache and has much longer
latency tails. The cached hot-set measurement made no object-storage requests;
PostgreSQL and RBD counters confirmed block reads in both modes. Its Ceto p95
query latency was 0.9 ms. These short samples perform different physical IO and
do not establish a general performance advantage for either local path.

### Reference configuration

- One KVM guest with **12 vCPUs and 8 GiB RAM**, on an AMD Ryzen 7 7840U host
  with 8 physical cores and 16 hardware threads.
- Ceph 19.2.3, three 8 GiB BlueStore OSD disks, replicated RBD with three copies.
- **64 MiB payload cache per Ceto OSD**, separate bounded metadata caches,
  1 MiB remote objects and two upload workers per OSD. Write measurements
  used a 512-entry mapping buffer, one write worker and an eight-request queue.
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
