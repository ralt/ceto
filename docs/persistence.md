---
---
# Persistence foundation

The `ceto` ASDF system is a Common Lisp library on Linux/SBCL. It includes a
[native Unix-socket NBD server](nbd.md) and [chunk-backed sessions](chunks.md).
A production launcher and Ceph integration remain unfinished.
Run `./scripts/test-lisp.sh` locally; load `ceto.asd` through ASDF
for REPL inspection. NBD requests exercise the session API in userspace; Ceph
writes do not reach this library yet.

Ironclad provides CRC32 and OS random bytes. Lisp-binary declares the binary
layouts, using its Flexi-Streams dependency for bounded in-memory streams. FiveAM provides
the test suite, assertions, expected-condition checks and fixtures; it is a
development dependency. Qlot installs the frozen project-local Quicklisp environment;
the harness loads installed systems through ASDF. Ceto owns the
record schema, persistence ordering and recovery checks, while SBCL supplies
threads and filesystem operations. See the [README](development.md#run-the-persistence-tests)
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

The provider-neutral object interface currently provides:

- `object-read`: return bytes plus an opaque version, or absent; errors propagate.
- `object-replace`: atomically create if absent, or replace if a version matches.
  A lost comparison signals an ownership conflict. A timed-out request has an
  ambiguous outcome; callers must stop and reconcile rather than blindly retry.
- `object-read-range`: return an exact bounded byte range at an expected version.
  Missing objects, failed preconditions and short ranges signal errors, never holes.

The in-memory test backend copies buffers and protects conditional operations
with a mutex. The [S3 backend](s3.md) uses native conditional requests and bounded
version-checked ranges; local HTTP tests exercise claim ambiguity and recovery.
No live cloud durability claim follows from those tests. The
[offset-chunk path](chunks.md) uses these primitives for payload replacement,
remote reads and local journal prefix reclamation.

`create-volume` creates a clean head. `open-volume-session` takes an already-open,
validated journal and returns an inspectable session only after ownership is
established. It checks the remote volume ID, size and sector geometry. Before a
clean-to-dirty conditional update, it persists an `owner` record containing the
volume, cache, journal generation, owner ID, Linux machine ID and canonical cache
path, then syncs the directory. A competing claim loses the comparison.

A same-host restart first acquires the cache lock and validates the journal.
Its owner record must match the machine, path and journal, and the remote dirty
marker must contain the same cache and owner IDs. The owner ID remains stable
through process/machine restart: there is no timed lease or takeover. The original
cache lock excludes a still-running local process. Session writes enforce logical
sector alignment; the raw journal interface remains byte-addressable for component
testing. Session writes/flushes serialize with close and do not contact object
storage again after attachment. Remote unavailability still blocks new attachment.

If the initial claim times out, no session is returned. A retry/reopen reconciles
the existing local owner record: a clean head may be conditionally claimed with
that same ID; a matching dirty head may resume. A foreign dirty owner, missing
owner file, wrong journal or corrupt metadata fails attachment. A provisional
record left before publication is synced again before retry. Closing a session
closes the journal without clearing the marker or implicitly flushing.

**This is a same-host local-cache protocol, not distributed fencing.** It requires
unique, persistent Linux `/etc/machine-id` values and a private local filesystem.
Live cache cloning, restoring stale snapshots, changing machine identity, replacing
directories underneath a running service and shared cache filesystems are outside
the supported model. A copied host with the same machine ID and same cache path
cannot be distinguished by this protocol; cloning must be prevented operationally.
Cache IDs alone cannot prove that a writer on another host stopped. There is no
cross-host takeover, migration, clean-release or forced-attach API. Adding any of
those requires a separate fencing design before another writer can be admitted.

`mark-dirty` remains a low-level clean-claim probe without a local owner record;
its claims cannot be resumed by the session API. New service code should use
`open-volume-session`, `session-write`, `session-read`, `session-flush` and
`close-volume-session`.
The memory backend and static head-oracle crash fixtures do not establish cloud
provider durability or network partition safety.

## Local format, version 1

All integers are unsigned little-endian. Every record has a 16-byte header:
`CETO` (4 bytes), version (u32), kind (u32), payload length (u32). A trailing u32
IEEE CRC-32 covers the header and payload. This detects accidental corruption;
it is not cryptographic authentication. Unknown versions/kinds, invalid lengths
and checksum mismatches fail recovery.

`src/layouts.lisp` declares the envelope and all six payload layouts using
`defbinary`. Frame/file size checks happen before decoding; variable field
lengths must fit both their explicit cap and the remaining input before array
allocation. Decoder errors, including EOF and bad magic, become failed recovery;
no library restart is used to continue with zero-filled data. CRC validation,
identity/sequence checks and persistence ordering remain Ceto's responsibility.
Frozen original fixtures and independent layout vectors protect byte compatibility.

| Kind | Payload fields, in order |
| --- | --- |
| 1: cache identity | volume ID (16), cache ID (16), volume size (u64), logical sector size (u32) |
| 2: remote head | volume ID (16), size (u64), dirty flag (u8), cache ID (16), owner ID (16), logical sector size (u32); clean cache/owner identities are zero |
| 3: journal header | volume ID (16), cache ID (16), journal generation (16), volume size (u64), logical sector size (u32) |
| 4: write | sequence (u64), byte offset (u64), data length (u32), data |
| 5: frontier | volume ID (16), cache ID (16), journal generation (16), durable sequence (u64), durable file end (u64) |
| 6: local owner | volume ID (16), cache ID (16), journal generation (16), owner ID (16), machine ID (16), path byte length (u32), canonical UTF-8 cache path (up to 2,048 bytes) |

Kinds 10 through 14 support [offset chunks and reclaimed prefixes](chunks.md).
Kinds 7/8/9 are retired and must not be reused.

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
replay. The NBD boundary advertises the persisted logical sector size
and enforces aligned offsets and lengths. A request may span many sectors.
GO requires `NBD_INFO_BLOCK_SIZE` negotiation for the minimum, preferred and
1 MiB maximum request sizes.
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
appending; accepted writes can still enter flush. The chunk uploader can reclaim
a published prefix; NBD admission waits and wakes when that capacity is released.
High/low watermarks and physical space reservation remain unfinished.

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
validates every unreclaimed frame up to the durable boundary, including sequence, range,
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

## Read overlay

Each session indexes the newest journal reference for each logical sector in a
Common Lisp hash table. Payloads stay in the local journal. Writes append records
and publish references before returning success. A failure during reference
publication poisons the journal; no subsequent read or flush may use that view.
Raw append/flush operations cannot bypass an attached session. Recovery streams
and checks records rather than building a list of their payloads. The raw replay
API makes a validation pass before streaming callbacks; unaligned records fail
volume attachment.

`session-read` validates range, alignment and the 1 MiB request limit. Under the
session mutex it captures references and contiguous backing gaps, then releases
the mutex before I/O. It reads and CRC-checks one journal record at a time, copying
only requested sectors into a private response buffer. Each referenced record is
read once per request. A concurrent overwrite cannot change this captured view;
the read pins their journal references against reclamation. Disk errors and changed records poison the
journal rather than being masked by RAM copies. Backing I/O does not hold up local
writes/flushes. Close may cause an in-flight local read to fail.

The internal backing interface returns either exactly the requested bytes with
`:data`, or `nil :hole` for a range explicitly known to be unallocated. Missing,
short, malformed or failed reads are errors, never implicit holes. Fully covered
local reads need no backing request. Invalid local cache payloads fail the read
and poison the journal instead of leaving zero-filled bytes in the response.

Sessions without a chunk catalog use an explicitly empty backing. Once the
[offset-chunk uploader](chunks.md) is enabled, attachment validates the persisted
catalog and binds remote reads to its checksums and provider versions. The catalog
is local, streamed metadata; it is required once journal data has been reclaimed.
It does not authorize clean recovery onto a new cache. Publication is excluded
while a remote read uses its captured overlay; local journal reads pin records
against prefix reclamation. Missing committed chunks fail instead of becoming
holes.

RAM budgets are independent of disk capacity. `open-volume-session` defaults to
`:index-entry-limit 65536` and `:read-concurrency 4`. A write needing more index
entries fails before append; overwrites can reuse entries, and accepted writes
can still flush. Recovery that cannot fit the configured index fails attachment
instead of dropping mappings. A read without a buffer permit fails before
allocating a response. These limits do not change when the volume or journal
budget is increased.

The index contains metadata only. Each admitted read has a response of at most
1 MiB, bounded reference metadata, and temporary buffers for one record (also at
most 1 MiB payload). Recovery buffers one frame at a time, regardless of log size.
SBCL heap overhead/GC and the kernel page cache need measurement separately;
these are allocation/cardinality bounds, not a measured hard RSS limit. The current
index stalls new dirty-sector admission when full; publication and reclamation
release covered entries. On-disk index spill remains unfinished. The separate
[clean SSD cache](clean-cache.md) has its own disk and metadata limits. For upload,
an indexed sector may also retain one older locally durable reference while a
newer write is unflushed. Both versions are metadata pointing into the journal, never payload copies or a chain of overwrite history.
The [NBD layer](nbd.md) bounds its pending requests separately.

Buffered reads already benefit from the OS page cache. `mmap` is a possible
future record-access mechanism, not a replacement for the sector/version index.
Evaluate it with real workload measurements and explicit mapping lifetimes before
reclamation; truncating a mapped file can raise `SIGBUS`. See
[Linux mmap](https://man7.org/linux/man-pages/man2/mmap.2.html).

## Remaining before production volumes

Distributed fencing/ownership transfer; live-cloud credential/provider validation;
kernel NBD and Ceph integration; physical space reservation, watermarks, an efficient paged disk catalog, journal rotation and safe clean
detach. Offset-chunk upload, remote reads and sparse-prefix reclamation now have
local test coverage; [the chunk design](chunks.md) records their limits. The dirty
marker stays set and its original private cache remains mandatory.
