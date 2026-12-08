<img src="docs/assets/ceto.svg" width="64" height="64" alt="Ceto logo">

# Ceto

Ceto turns object storage into Linux disks, with a local SSD keeping active data
and incoming writes close to your applications.

A 1 TB volume could use 50 GB of local SSD, with the rest stored in object storage.
The SSD needs enough room for the data you use frequently and writes waiting to
upload; it doesn't need to hold the whole volume.

[Documentation](https://margaine.com/ceto/) · [Architecture](https://margaine.com/ceto/architecture.html) ·
[Try it locally](#try-it-locally) · [Test results](https://margaine.com/ceto/validation.html)

## Why Ceto?

- **Keep your existing storage stack.** Applications see a block device and keep
  using their usual filesystems and tools. With Ceph, RBD, snapshots, clones and
  replication stay in place.
- **Write locally, upload in the background.** Flushing a write persists it on
  the local SSD without waiting for an object-storage round trip. Repeated writes
  are combined locally before upload.
- **Choose your object store.** Adapters support Amazon S3, Azure Blob Storage
  and Google Cloud Storage, with local emulator tests for each.

The Linux frontend uses ublk to connect Ceto directly to the kernel block layer.

## How it works

Ceto writes directly into a local SSD cache and uploads changes as fixed chunks
in object storage. Reads use the newest local data or fetch missing chunks.
A bounded SSD cache keeps frequently used chunks nearby. Memory has its own
limits, independent of volume size and SSD capacity.

**A successful flush means the data is safe on the local SSD.** Until upload
finishes, that SSD is essential. If it is lost, Ceto refuses to attach an older
remote copy. With Ceph, replication provides the surviving copies needed to
recover from a failed disk. Other users need their own redundancy.

Read [the architecture and tradeoffs](https://margaine.com/ceto/architecture.html) for the full design.

## Project status

Ceto is a development prototype. The block-device cache, background uploader,
cloud adapters and native ublk frontend are implemented. The local integration lab
runs real Ceph OSDs and PostgreSQL on RBD through Ceto.

Production deployment, clean detach and attachment on another machine remain
unfinished. Tests currently use local emulators; see the
[validation record](https://margaine.com/ceto/validation.html) for what has actually been checked.

## Try it locally

Follow the [development guide](https://github.com/ralt/ceto/blob/main/docs/development.md) to install the prerequisites,
then run the local persistence and crash tests:

```sh
./scripts/deps.sh install
./scripts/test-lisp.sh
```

Dependencies stay inside the project. These tests need no Docker or host block
devices. The development guide covers configuration and the other test suites.

To try the complete storage path, follow the
[PostgreSQL integration guide](https://github.com/ralt/ceto/blob/main/docs/integration.md). It compares ordinary Ceph
OSD disks with Ceto-backed OSDs inside a private VM.

## Documentation

- [Architecture and tradeoffs](https://margaine.com/ceto/architecture.html)
- [Development and local tests](https://github.com/ralt/ceto/blob/main/docs/development.md)
- [Operations and cost estimates](https://github.com/ralt/ceto/blob/main/docs/operations.md)
- [Benchmarks](https://margaine.com/ceto/benchmarks.html)
- [Reproduce the PostgreSQL lab](https://github.com/ralt/ceto/blob/main/docs/integration.md)
- [Test results and limitations](https://margaine.com/ceto/validation.html)
- [Comparison with existing projects](https://github.com/ralt/ceto/blob/main/docs/alternatives.md)

## License

GNU GPL version 3 only. See [LICENSE](LICENSE).
