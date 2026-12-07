# Project context

Read `docs/architecture.md` and `README.md`. Consult
`docs/design-notes.md` when implementing a protocol and `docs/validation.md` for
actual evidence.

- Preserve Ceph RBD features and replication; work outside the Ceph source tree.
- Optimize for Ceph BlueStore as the primary consumer. General-purpose support
  must not add unnecessary work to the Ceph data path. Keep application payload
  integrity separate from Ceto's own journal and recovery-metadata correctness.
- Use Common Lisp on SBCL for the native NBD service and provider-neutral
  object-storage adapters. Support live inspection and operational changes.
- Rely on the ecosystem: look for established libraries and existing tools
  before writing supporting infrastructure ourselves. Prefer reuse when it
  fits the required behaviour; own Ceto's storage protocol and durability rules.
- Ask the user before adding a runtime library. Explain what it replaces, the
  practical benefit and relevant transitive dependencies or operational costs.
  Do not add it until approved. Test-only dependencies may be added without
  asking; prefer established tools and pin their versions.
- Approved Lisp libraries: Ironclad and lisp-binary at runtime, FiveAM for tests,
  loaded through Quicklisp. Use lisp-binary's Flexi-Streams dependency for bounded
  in-memory codec streams. Keep test dependencies out of runtime dependencies.
- Use package-local nicknames in Lisp code: `bin` for lisp-binary, `ic` for
  Ironclad and `fs` for Flexi-Streams. Keep dependency names explicit in ASDF.
- Use Qlot with the committed `qlfile` and `qlfile.lock`. Install/update through
  `scripts/deps.sh`; tests use the project-local `.qlot/` environment. Do not
  modify the user's global Quicklisp or add tests for Qlot itself. Keep caches
  containing dependency sources under hidden directories so project discovery
  cannot mistake evaluation copies for application dependencies.
- Drakma and pinned, patched ZS3 are approved for the cloud adapters. Keep
  the SDK patch reviewed and project-local; do not modify shared caches. Target
  Amazon S3, Azure Blob Storage and Google Cloud Storage (GCS).
- YASON is approved at runtime for GCS JSON responses. Use the existing
  cl-base64 dependency for Azure Shared Key encoding. fake-gcs-server is approved
  as a pinned, local test emulator.
- Swank is approved as a runtime dependency for Emacs inspection. Keep its
  listener opt-in and bound to loopback; remote access uses SSH forwarding.
- SBCL's bundled `sb-bsd-sockets` is approved for the native Unix-socket NBD layer.
- Match LOCAL-DISK durability. Flush to the local journal; upload asynchronously.
- Do not build Ceto-to-Ceto journal replication. Redundancy and disk-loss
  recovery belong to the consumer, initially Ceph.
- Losing a dirty cache must fail attachment, never silently roll the OSD back
  to an older remote disk image. Design dirty identity/ownership before the data path.
- Store remote payloads as fixed chunks keyed by disk offset. Compact pending
  writes locally before conditional replacement; do not upload journal segments.
  Bound upload concurrency and prepared jobs. Prefer aging LFU with probation
  for the clean SSD payload cache; never evict unpublished dirty data.
- Protect disk formats and acknowledged writes before optimizing throughput.
- Bound dirty data and verify crash recovery; never hide corruption as zeros.
- Do not use in-memory upload queues. Derive pending uploads from the durable
  journal and persisted publication progress; keep only the active bounded batch
  in memory. A restart must recover pending work from disk.
- RAM must have its own budget, independent of logical volume size and local
  SSD/journal capacity. Never retain the whole journal/SSD payload set in RAM. Bound indexes, cached
  payloads, recovery buffers and pending requests separately; stream recovery
  instead of loading the journal into memory. Validate these bounds before
  increasing disk capacity or adding the NBD data path.
- Keep operational statistics bounded and inspectable from Lisp. Distinguish
  API calls, dispatched requests, successful payload bytes and externally measured
  storage/egress; cost estimates must expose missing rates or usage.
- Use seeded stress tests, byte models and meaningful fault tests. Preserve
  failed fixtures. Containers on one host do not prove machine-loss tolerance.
- Run the harness and stress tests locally. Do not configure GitHub Actions.
- The current lab uses sparse files directly. The Lisp persistence library has
  a journal, coherent sector overlay, same-host dirty-session recovery and an
  in-memory object-store test backend plus bounded S3/Azure/GCS object primitives.
  A native Unix-socket NBD server exercises that library. An offset-based
  chunk uploader merges durable writes locally and conditionally replaces
  offset-based objects with bounded concurrency and disk-prepared jobs. The
  journal-segment uploader was removed. See docs/chunks.md for the protocol and
  current limits. An optional clean SSD cache uses aging LFU with probation and
  separate disk/metadata limits; see docs/clean-cache.md. A bounded, discardable
  RAM catalog cache verifies selected metadata on disk; see docs/catalog-cache.md.
  The private KVM lab compares direct and Ceto-backed Ceph OSDs with PostgreSQL
  on real RBD; see docs/integration.md and docs/postgresql-findings.md. Keep all
  module loading, device formatting and mounts inside its guarded guest. Clean
  detach and distributed fencing remain unfinished.
  Recovery requires a unique Linux machine ID and the original private cache path;
  never treat copied caches or shared filesystems as fenced. See `docs/persistence.md`.
- `scripts/lab.sh down` preserves lab state. Never remove unrelated resources;
  scope fixture cleanup to exact IDs created by the test.
- Work directly on `main` for now; do not create development branches unless the
  user asks. Use small, coherent, tested commits with motivation in their bodies
  and push as work proceeds, as authorized by the user.
- The main `ceto` ASDF system loads every runtime dependency so it can be saved
  as an application image. Keep only development/test libraries in test systems.
