---
---
# Native NBD server

The `ceto` library can expose an already claimed volume session through a private
Unix socket. This connects NBD requests to the real local journal and read overlay.
Sessions support memory, S3, Azure and GCS stores. The NBD harness uses memory;
a production launcher and Ceph integration remain unfinished. The [offset-chunk path](chunks.md)
provides upload, remote reads and local journal prefix reclamation.

## Protocol and limits

Fixed-newstyle negotiation supports LIST, INFO, GO and ABORT. Clients must use GO
and request `NBD_INFO_BLOCK_SIZE`; minimum alignment is the persisted logical
sector size, preferred size is at least 4 KiB, and maximum request size is 1 MiB.
EXPORT_NAME cannot negotiate those constraints and closes the connection. Option
payloads over 4 KiB also close it before allocation. Codecs use lisp-binary in
network byte order. See the [NBD protocol](https://github.com/NetworkBlockDevice/nbd/blob/master/doc/proto.md).

One connection serves READ, WRITE, FLUSH and disconnect, using simple replies.
Only HAS_FLAGS and SEND_FLUSH are advertised. FUA, discard, zeroing, structured
replies, multi-connection access, TCP and TLS are unsupported. Unknown options
receive an unsupported reply; malformed supported options receive an error and
may be retried. Invalid WRITE payloads within the request cap are drained using
at most 64 KiB before the error reply, preserving framing for the next request.
Oversized or truncated requests close the connection without acknowledgement.

WRITE success means the session accepted and published the bytes to its overlay.
FLUSH persists previously accepted writes and their recovery frontier locally.
It does not wait for remote upload. A simple READ success header is sent only
after the complete bounded response is available; storage failures return EIO,
never a successful short response or fabricated zeros. A failed journal remains
poisoned until recovery. Reply headers and payloads share one output lock, and
64-bit request cookies are preserved unchanged.

## Scheduling and memory

Each active connection has one reader/control thread, one FIFO write worker and
one FIFO read worker. Queues include their active worker requests:

- At most eight WRITE reservations and 8 MiB of queued WRITE payloads. Reserve
  a slot before receiving the body. An active write also needs bounded session
  copy/codec buffers; disk capacity does not change these request limits.
- At most four READ reservations; one read worker allocates its bounded response
  and reads one journal record at a time. The session's independent read-buffer
  permits and metadata index cap still apply.
- At most 4 KiB per option, 28 bytes per transmission header, and 64 KiB when
  draining a rejected WRITE. Thread counts do not grow with request count.

When either journal capacity or index capacity prevents a write, admission waits
on a condition variable without holding the session mutex. Later eligible reads
and FLUSH requests can proceed. A slow backing read likewise leaves WRITE and
FLUSH available. A full input queue eventually stalls the reader: this does not
guarantee progress past arbitrary amounts of pipelined input. A client that stops
reading replies can also block output. Kernel NBD saturation still needs testing.
These are buffer/cardinality limits, not a measured hard bound on SBCL RSS or GC.

Without an uploader, a full journal stays full until its budget is increased.
With the [offset-chunk uploader](chunks.md), safe prefix reclamation releases
journal/index capacity and automatically wakes attached NBD admission workers.

## REPL operations

Given an already open `session`, start the listener with
`(ceto:start-nbd-server session socket-path)`. The socket path must be absent,
short enough for a Linux Unix socket, and inside a directory owned by the process
user with no group/other access. The socket itself has mode `0600`. Existing paths,
including symlinks, are refused. Stop removes the socket only if its device and
inode still match the path created by this server.

- `(ceto:nbd-server-state server)` returns queue counts, reserved payload bytes,
  peaks, capacity-wait state and failure diagnostics, without payloads.
- `(ceto:set-session-limits session :journal-budget bytes :index-entry-limit entries)`
  changes limits under the session/journal locks. Omitted limits stay unchanged;
  validation completes before either changes. Limits cannot shrink below usage.
- `(ceto:notify-nbd-capacity server)` wakes admission after a synchronized policy
  change; the chunk uploader also calls it after reclamation. A generation
  counter prevents a notification during a failed admission attempt being lost.
- `(ceto:stop-nbd-server server)` interrupts socket I/O, wakes capacity/queue waiters,
  and joins the workers. It retains the session, accepted writes and dirty marker;
  it neither implicitly flushes nor releases volume ownership. In-progress local
  persistence is allowed to finish. Future remote adapters need bounded I/O and
  cancellation so they cannot indefinitely delay a worker join.

## Local validation

After `./scripts/deps.sh install`, run `./scripts/test-lisp.sh` for storage and wire
regressions, then `./scripts/test-nbd.sh`. The NBD harness needs Python 3 and the
libnbd shared library (`libnbd0` on Debian); set `CETO_LIBNBD` to its path if it is
not in the system loader search path. It uses ctypes, with no new Python package.
Only the already approved SBCL `sb-bsd-sockets` contributes runtime socket support.

The harness launches test-only workers, controls their capacity/fault seams over
stdin, and uses libnbd plus an independent Python wire client. Fixtures, expected
byte models, worker logs and reports remain under `artifacts/nbd/`, including failed
runs. Each worker uses a uniquely owned private temporary socket directory; cleanup
is scoped to those exact paths. SIGKILL recovery imports a saved remote-head oracle
into the memory backend, not a cloud provider. No kernel module, host block device,
filesystem mount, Docker container or Ceph OSD is involved. See [validation](validation.md).
