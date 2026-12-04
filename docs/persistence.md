# Persistence foundation

The `ceto` ASDF system is a Common Lisp library on Linux/SBCL. It is not yet a
volume service. Run `./scripts/test-lisp.sh` locally; load `ceto.asd` through ASDF
for REPL inspection. No NBD requests or Ceph writes reach this library yet.

Ironclad provides CRC32, OS random bytes and binary integer access. FiveAM provides
the test suite, assertions, expected-condition checks and fixtures; it is a
development dependency. Quicklisp loads them for the local harness. Ceto owns the
record schema, persistence ordering and recovery checks, while SBCL supplies
threads and filesystem operations. See the [README](../README.md#run-the-persistence-tests)
for setup and REPL commands.

## Identity and ownership

The caller supplies a durable, existing cache directory. Creation assigns a
random 128-bit cache incarnation and persists the volume ID, incarnation,
volume size and logical sector size in `identity`. A volume ID is also 128 random bits. Disk identity
files are binary records; they are never read using the Lisp reader.

Opening the cache holds a nonblocking Linux `flock(LOCK_EX)` on its `lock` file
for the lifetime of the cache object. Competing opens fail, including within one
process. Close the journal before closing the cache. Lifecycle operations
(open/create/close) must be externally serialized; append, flush and replay on
one journal are serialized internally. The cache directory is private service
state: do not unlink/replace its lock file, clone a mounted cache or modify files
behind an open journal. This is a local-filesystem lock, not a distributed fence.

The provider-neutral object interface has two operations so far:

- `object-read`: return bytes plus an opaque version, or absent; errors propagate.
- `object-replace`: atomically create if absent, or replace if a version matches.
  A lost comparison signals an ownership conflict. A timed-out request has an
  ambiguous outcome; callers must stop and reconcile rather than blindly retry.

Only an in-memory backend exists, for tests. Reads/writes copy buffers and its
conditional updates are mutex-protected. It supplies no durability or network
failure evidence. Cloud range reads, immutable payloads and deletion come later.

`create-volume` creates a clean head. `mark-dirty` checks its volume ID, size and
sector geometry,
then conditionally publishes the cache ID and a fresh owner ID before any future
local-only durable writes. A competing transition loses the comparison. The
marker is not cleared by closing a cache or flushing a journal.

**All dirty attachment is currently refused, even for the same cache.** There
is no expiration, takeover or clean-release API. A cache ID is not proof that
another process on another host stopped. Before serving I/O, we still need a
recovery protocol that fences a previous writer, binds its owner epoch to local
recovery state, and resolves ambiguous remote updates. Remote publication CAS
alone cannot fence a stale process acknowledging local flushes. Local journal
recovery tests below exercise the component directly, not a dirty volume attach.

## Local format, version 1

All integers are unsigned little-endian. Every record has a 16-byte header:
`CETO` (4 bytes), version (u32), kind (u32), payload length (u32). A trailing u32
IEEE CRC-32 covers the header and payload. This detects accidental corruption;
it is not cryptographic authentication. Unknown versions/kinds, invalid lengths
and checksum mismatches fail recovery.

| Kind | Payload fields, in order |
| --- | --- |
| 1: cache identity | volume ID (16), cache ID (16), volume size (u64), logical sector size (u32) |
| 2: remote head | volume ID (16), size (u64), dirty flag (u8), cache ID (16), owner ID (16), logical sector size (u32); clean cache/owner identities are zero |
| 3: journal header | volume ID (16), cache ID (16), journal generation (16), volume size (u64), logical sector size (u32) |
| 4: write | sequence (u64), byte offset (u64), data length (u32), data |
| 5: frontier | volume ID (16), cache ID (16), journal generation (16), durable sequence (u64), durable file end (u64) |

The journal generation identifies one journal file, not a distributed writer
epoch. Sequences start at 1 and must be contiguous. Writes are 1 byte to 1 MiB
and must fit the volume; no block alignment is required by this component.
Records inherit identity from the checksummed journal header and frontier.
Metadata files are capped at 4 KiB before allocation. Journal frame allocations
are bounded before their untrusted length is read.

Logical sectors and request limits are separate. A volume has immutable logical
sector geometry: a power of two from 512 to 65,536 bytes, with byte capacity an
exact multiple. The default is 4 KiB, matching the inspected Ceph kernel
backend's default `bdev_block_size`. A 512-byte volume is supported too. Cache,
remote head and journal geometry must agree; reopen cannot silently change it.
This is a per-volume block-device property, not a Ceph object size or a remote
chunk size.

The 1 MiB write-record limit bounds allocations and journal framing. It does not
mean that writes consume 1 MiB, or that a sector is 1 MiB. The journal remains
byte-addressable internally; small unaligned test writes verify overlapping
replay. At the future NBD boundary, advertise the persisted logical sector size
and enforce aligned offsets and lengths. A request may span many sectors.
Negotiate minimum, preferred and maximum sizes through `NBD_INFO_BLOCK_SIZE`;
if retaining a 1 MiB request cap, do not silently assume it is NBD's default.
See the [NBD size constraints](https://github.com/NetworkBlockDevice/nbd/blob/master/doc/proto.md#size-constraints)
and the inspected Ceph `KernelDevice::open` / `BlockDevice::is_valid_io`.

`open-journal :create t` explicitly creates the journal and empty frontier. It
never overwrites existing state. Each initial file is fsynced, then the directory
is fsynced. Partial creation leaves a fixture that fails open rather than being
silently repaired. Creating and persisting the parent cache directory is the
caller's responsibility.

## Append, flush and recovery

Append reserves the entire frame cost under the journal mutex: data plus 40
bytes, including repeated overwrites. The configured budget includes the 80-byte
journal header. A write that does not fit fails with `capacity-exhausted` before
appending; accepted writes can still enter flush. There is no reclamation,
waiting admission queue or high/low watermark controller yet.

Flush holds the same mutex and performs:

1. Finish buffered journal output, then fsync the journal file.
2. Write the new frontier to a unique file in the same directory and fsync it.
3. Atomically rename it over `frontier`, then fsync the directory.
4. Update the in-memory durable boundary and return the durable sequence.

A persistence failure poisons the journal object. Further writes/flushes fail
until it is closed and reopened. Errors are not translated into success. Close
does not imply flush. Frontiers and temporary files need filesystem headroom
outside the journal budget. Logical accounting does not preallocate disk blocks
or guarantee flush under physical ENOSPC; real space reservation is unfinished.

Recovery requires the identity, journal header and frontier to agree. It first
validates every frame up to the durable boundary, including sequence, range,
checksum and final byte position. Only then may replay callbacks apply bytes.
A missing frontier, truncated committed prefix or corrupt committed record fails
open. There is no fallback to an older frontier and no corrupt-record skipping.
The file may contain an uncommitted tail; after validating the committed prefix,
recovery truncates that tail before new appends. A failed or interrupted flush
may recover either whole boundary, depending on whether its rename happened.

The protocol relies on the filesystem's atomic same-directory rename and
file/directory fsync guarantees. It assumes no atomic sector-write size and
fails closed if surviving metadata is torn. SIGKILL tests exercise process
failure on the current filesystem, not torn device writes or loss of volatile
device caches. Power-loss validation remains separate work.

## Remaining before writable volumes

Distributed fencing and dirty restart; owner-epoch binding; durable cloud
adapters and ambiguous-request reconciliation; coherent read overlay and NBD;
physical space reservation, reclamation and watermarks; asynchronous upload and
safe clean detach. The journal currently grows until its budget is exhausted.
These are prerequisites for integrating it beneath BlueStore.
