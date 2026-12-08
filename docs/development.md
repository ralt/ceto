---
---
# Development

## Connect from Emacs

Run `./scripts/deps.sh install`, then `./scripts/repl.sh`. Connect with
`M-x slime-connect` to `127.0.0.1:4005` (SLIME 2.30). This starts a live Lisp
environment; volume attachment is still configured through the library API.
See [live operations](operations.md) for SSH forwarding, statistics and
cost estimates.

## Run the persistence tests

Requires Linux, SBCL (tested with 2.5.2), Python 3, Git, curl, tar, sha256sum
and the system OpenSSL runtime libraries. The native frontend also needs the
Debian amd64 build tools: C/C++ compilers, make, autoconf, automake, libtool,
pkg-config, apt-get and dpkg-deb. `scripts/deps.sh install` builds pinned
libublksrv/liburing and Ceto's bridge under `artifacts/.native/`; it does not
install system packages. The main ASDF system loads that bridge, including when
saving an application image. Keep the adjacent shared libraries with the image
and set `CETO_NATIVE_LIBRARY` when relocating the bridge.
Dependencies are installed project-locally with Qlot; no global Quicklisp install
is needed. Docker and a kernel NBD device are not needed.

```sh
./scripts/deps.sh install
./scripts/test-lisp.sh
```

This runs seeded byte-model, corruption, capacity and ownership tests, followed
by separate-process SIGKILL tests at persistence boundaries. Fixtures and reports
are retained under `artifacts/persistence/` and `artifacts/crash/`, including
failed runs. Compilation caches default to `/tmp/ceto-lisp-cache` (override with
`CETO_LISP_CACHE`). Tests use the installed `.qlot/` environment through ASDF;
they do not install or update dependencies. FiveAM is only a test dependency.

`scripts/deps.sh` bootstraps checksum-pinned Qlot 1.8.4 under ignored
`artifacts/.tools/`; its bundled Quicklisp client is version `2021-02-13`.
`qlfile` selects the Quicklisp `2024-10-12` distribution, and the committed
`qlfile.lock` freezes that complete distribution, including transitive libraries.
YASON, used for GCS JSON metadata, comes from that same pinned distribution.
ZS3 is pinned separately to a Git revision, with a reviewed project-local patch
applied by `scripts/deps.sh`. The main `ceto` ASDF system preloads every runtime
dependency for a future application image; FiveAM remains test-only.
Installed libraries live in ignored `.qlot/`. Your global Quicklisp is untouched.

For a full snapshot update, change the date in `qlfile`, then run:

```sh
./scripts/deps.sh update
./scripts/test-lisp.sh
git diff -- qlfile qlfile.lock
```

Qlot also supports per-library overrides in `qlfile`, such as
`ql ironclad :latest`, followed by `./scripts/deps.sh update ironclad`.
Review and commit updates after the Ceto suite passes. SBCL and system libraries
are outside this Lisp dependency lock.

Start a project-local REPL:

```sh
./scripts/deps.sh exec sbcl --no-sysinit --no-userinit
```

Then, from the repository root:

```lisp
(asdf:load-asd (truename "ceto.asd"))
(asdf:load-system :ceto/tests)
(asdf:test-system :ceto)
(fiveam:run! 'ceto/tests::geometry) ; or any named test, with fresh retained fixtures
```

The ASDF test operation runs the FiveAM suite. The shell command also runs the
separate Python-controlled SIGKILL tests.

Run the separate userspace NBD harness with libnbd installed (`libnbd0` on Debian):

```sh
./scripts/test-nbd.sh
```

This exercises the actual cache/session implementation through a private Unix
socket, including write backpressure, protocol errors and crash recovery. It does
not attach host block devices. See [NBD operations and limits](nbd.md).

For the S3 adapter tests, start only the existing S3 emulator:

```sh
docker compose up -d s3mock
./scripts/test-s3.sh
```

These exercise object operations, dirty-session claims, offset-chunk publication
and remote reads over HTTP. Azure/GCS have their own
[local adapter harness](cloud-adapters.md#local-verification-and-dependency-choices). See [S3 operations](s3.md).


## Build the documentation

GitHub Pages publishes the Markdown under `docs/` using its built-in Jekyll
build. The site lives at `https://margaine.com/ceto/`, inheriting the domain from
`ralt/ralt.github.com`, just like `ralt/braindump`. Ceto has no CNAME file or DNS
record of its own. The repository uses branch publishing from `main:/docs`, with
no custom Actions workflow or remote test runs.

To render locally with Docker and the locked GitHub Pages 232 dependencies:

```sh
./scripts/docs.sh
python3 -m http.server 18766 --bind 127.0.0.1 --directory artifacts/docs-preview
```

Open `http://127.0.0.1:18766/ceto/`. The Ruby build image is digest pinned, gems stay in
`artifacts/.docs-container-gems/`, and generated output stays in ignored
`artifacts/docs-site/`. No global Ruby packages are changed. Static output is made
readable so the preview server can serve CSS copied from private source files.

For a toolchain update, change `docs/Gemfile`, resolve `docs/Gemfile.lock` with
Bundler and rebuild locally before committing. The hosted Pages service controls
its own toolchain; the local lock is for reproducible previews.

## Native Linux block frontend

`start-ublk-server` exports an attached session as `/dev/ublkbN`. It requires
Linux with `ublk_drv`, io_uring support and permission to create/control devices.
The local integration lab loads modules only inside its private VM.

```sh
./scripts/test-ublk.sh --transport
./scripts/benchmark.sh --duration 30 --scales 1 10 --vcpus 12 --frontend ublk
```

The first command tests real kernel IO and crash recovery for both sector sizes,
then runs alternating NBD/ublk component controls. Reports, source snapshots and
failed fixtures are retained under `artifacts/integration/`. `--fixture PATH`
resumes a stopped test VM with a new source snapshot and new test directories.
The PostgreSQL benchmark always starts a fresh VM; `--frontend nbd` selects the
reference frontend. Run timing workloads sequentially to avoid competing VMs.

Native library updates require stopping exports and restarting the process;
rebuilding a shared object is not a supported live upgrade. Lisp inspection
and runtime policy changes remain available through Swank.

See [the internal architecture decision](../notes/architecture-decisions.md) for
queue budgets, buffer ownership and shutdown rules.
