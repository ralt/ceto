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

This is a shared-host lab with a local object-store emulator. Its measurements
illustrate that workload and configuration, rather than a universal speed rating.
Read the hardware, cache budgets and workload settings alongside the results.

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
