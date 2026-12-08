# Project context

Read `docs/architecture.md` and `README.md`. Consult
`docs/design-notes.md` when implementing a protocol and
`notes/validation-evidence.md` for actual evidence.

- Preserve Ceph RBD features and replication; work outside the Ceph source tree.
- Optimize for Ceph BlueStore as the primary consumer. General-purpose support
  must not add unnecessary work to the Ceph data path. Keep application payload
  integrity separate from Ceto's own mapping and recovery-metadata correctness.
- Use Common Lisp on SBCL for the native ublk block service and provider-neutral object-storage adapters. Support live inspection
  and operational changes.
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
- Native ublk uses approved libublksrv/liburing through bundled `sb-alien`.
  Build pinned project-local native dependencies with `scripts/native-build.sh`.
- SBCL's bundled `sb-bsd-sockets` supplies Swank administration sockets; block IO
  uses ublk. Do not retain a second block frontend or compatibility layer.
- Match the normal disk contract used by BlueStore: ordinary WRITE completion
  may be volatile; a completed FLUSH must persist preceding writes and required
  local mappings. Flush the local cache block device; upload asynchronously.
- Do not build a second replication system in Ceto. Redundancy and disk-loss
  recovery belong to the consumer, initially Ceph.
- Losing a dirty cache must fail attachment, never silently roll the OSD back
  to an older remote disk image. Design dirty identity/ownership before the data path.
- Store remote payloads as fixed chunks keyed by disk offset. Combine current
  local sectors before conditional replacement; upload current chunks.
  Bound upload concurrency and prepared jobs. Prefer aging LFU with probation
  for the clean SSD payload cache; never evict unpublished dirty data.
- Protect disk formats and acknowledged writes before optimizing throughput.
- Bound dirty data and verify crash recovery; never hide corruption as zeros.
- Do not use in-memory upload queues. Derive pending uploads from persisted
  cache-slot maps and the durable publication catalog. Unflushed mapping updates
  may use a separately bounded metadata write cache, like a normal volatile disk
  cache; every successful FLUSH must persist them. A restart must recover all
  flushed pending work from disk. Payloads remain bounded per active request/job.
- There is no payload journal or commit log. Write directly into the cache
  block device and flush its data and mapping metadata together. Sparse regular
  files are test devices. No legacy-format compatibility or migration is needed.
- RAM must have its own budget, independent of logical volume size and local
  SSD capacity. Never retain the whole SSD payload set in RAM. Bound indexes, cached
  payloads, recovery buffers and pending requests separately; stream slot metadata
  instead of loading cache payloads into memory. Validate these bounds before
  increasing disk capacity or expanding the block data path.
- Keep operational statistics bounded and inspectable from Lisp. Distinguish
  API calls, dispatched requests, successful payload bytes and externally measured
  storage/egress; cost estimates must expose missing rates or usage.
- Use seeded stress tests, byte models and meaningful fault tests. Preserve
  failed fixtures. Containers on one host do not prove machine-loss tolerance.
- Run the harness and stress tests locally. Do not configure GitHub Actions.
- The persistence engine uses a fixed-capacity SSD block device with bounded
  slot mappings, in-place sector writes and a single device flush. Ownership and
  the remote publication catalog remain in the original private metadata
  directory. Recovery requires the original device, directory and Linux machine
  identity; copied devices/directories and shared filesystems are not fenced.
  Unflushed writes may survive a restart, as on a normal disk. Recovered dirty
  bytes get a fresh sequence above pending upload snapshots; disposable clean
  copies are invalidated on restart. See docs/persistence.md.
- The bounded offset-chunk uploader and S3/Azure/GCS adapters retain conditional
  publication and disk-prepared active jobs. Published sectors become clean only
  after durable catalog replacement; newer in-place writes remain dirty. Cache
  policy is aging LFU with probation; dirty slots cannot be evicted.
- Keep consumer RAM caches enabled in representative application benchmarks.
  Runs that force backend IO are separate controls. Record IO at the relevant
  layers rather than requiring every application read to reach Ceto.
- The private KVM lab compares direct and Ceto-backed Ceph OSDs with PostgreSQL
  on RBD. Use loop block devices for Ceto's caches, backed by fresh sparse test
  files. Keep module loading, device formatting and mounts inside its guarded
  guest. Preserve exact fixture ownership and failed evidence. Clean detach and
  distributed fencing remain unfinished.
- `scripts/lab.sh down` preserves lab state. Never remove unrelated resources;
  scope fixture cleanup to exact IDs created by the test.
- Work directly on `main` for now; do not create development branches unless the
  user asks. Use small, coherent, tested commits with motivation in their bodies
  and push as work proceeds, as authorized by the user.
- The main `ceto` ASDF system loads every runtime dependency so it can be saved
  as an application image. Keep only development/test libraries in test systems.

- Treat the GitHub Pages site as product material. Publish only visitor-facing
  overviews, design tradeoffs, benchmark expectations and reliability scope.
  Keep profiles, fixture IDs, optimization reports and technology evaluations in
  `notes/` or excluded engineering Markdown files. Do not market the Lisp runtime.
  Check the built HTML and static files so internal notes cannot leak through
  unlinked pages. Benchmarks must disclose resources and measured CPU headroom;
  a larger vCPU count alone does not establish a CPU-unconstrained result.
