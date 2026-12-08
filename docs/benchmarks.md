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

The workload is a seeded TPC-B-style SQL transaction with Zipf locality and one
client. It is not a certified TPC result. A smaller database fits below the
64 MiB payload cache per OSD; a larger database exceeds that size. Separate SQL
range queries exercise reads through PostgreSQL and kernel RBD, including a
primed hot set after dropping the guest OS page cache.

## Reference results

Measured on 2026-12-08 using native ublk, with uploads enabled in every Ceto
transaction phase.
Each phase lasted 30 seconds; cold runs followed a stack restart and cache reset,
and warm runs followed immediately. Warm describes the order; it does not
guarantee that every read hits SSD or that uploads are idle. SQL balance/history checks and database
restart checks passed for all four cases. Throughput is shown in transactions
per second (TPS).

| Database | Phase | Local OSDs | Ceto |
| --- | --- | ---: | ---: |
| 22 MiB | Cold | 382 | 151 |
| 22 MiB | Warm | 479 | 143 |
| 157 MiB | Cold | 451 | 75 |
| 157 MiB | Warm | 360 | 99 |

Warm p95 transaction latency was 2.7 ms and 4.1 ms on local OSD disks, versus
14 ms and 17 ms with Ceto, for the smaller and larger databases respectively.
The larger Ceto workload also had longer tail latency: warm p99 was 136 ms.

These results describe the current implementation in a small-cache lab. They
are not a fixed slowdown ratio for other workloads. Both paths retain BlueStore
and replicated RBD; Ceto adds a cache, block-device service and background upload
work beneath that stack.

### SQL read queries

A separate test runs 200 seeded range-aggregate queries with the same database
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
  1 MiB remote objects and two upload workers per OSD.
- PostgreSQL 16, 4 MiB shared buffers, a 128 MiB container memory limit, one
  client and Zipf locality. Fsync, synchronous commit, full-page writes and
  data checksums were enabled.
- Azurite supplied the object-store API. The emulator and all VM disks shared
  the same physical host and storage.

Ceto phases averaged 38–43% guest CPU busy time and 22–34% idle time, with under
0.42% steal time. CPU was available during these measurements; local IO was
still shared by the database, OSDs, cache and object-store emulator. A cloud
object store would change that resource-sharing pattern as well as network
latency and service limits.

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
