#!/usr/bin/env python3
"""Seeded RBD integrity workload. This tests the baseline, not ceto durability."""
import argparse
import concurrent.futures
import hashlib
import json
import os
from pathlib import Path
import random
import struct
import threading
import time
import uuid

import rados
import rbd

BLOCK = 4096


def pattern(seed, worker, generation, block):
    header = struct.pack("<QQQQ", seed, worker, generation, block)
    return header + hashlib.shake_256(header).digest(BLOCK - len(header))


def save(path, value):
    temporary = path.with_suffix(".tmp")
    with temporary.open("w") as stream:
        json.dump(value, stream, sort_keys=True, indent=2)
        stream.flush()
        os.fsync(stream.fileno())
    temporary.replace(path)


def verify(image, model, blocks, seed, worker):
    for block in blocks:
        expected = pattern(seed, worker, model[block], block) if block in model else bytes(BLOCK)
        actual = image.read(block * BLOCK, BLOCK)
        if actual != expected:
            raise AssertionError(f"worker={worker} block={block} generation={model.get(block)}: byte mismatch")


def snapshot_check(api, ioctx, image, name, model, total_blocks, seed, worker):
    snapshot = "checkpoint"
    clone = name + "-clone"
    sample = sorted(set([0, total_blocks - 1] + list(model)[-30:]))
    image.flush()
    image.create_snap(snapshot)
    image.protect_snap(snapshot)
    api.clone(ioctx, name, snapshot, ioctx, clone, features=rbd.RBD_FEATURE_LAYERING)
    with rbd.Image(ioctx, clone) as child:
        verify(child, model, sample, seed, worker)
        # Mutate the clone, then prove the parent and snapshot did not change.
        child.write(pattern(seed, worker, 2**64 - 1, 0), 0)
        child.flush()
    verify(image, model, sample, seed, worker)
    image.set_snap(snapshot)
    try:
        verify(image, model, sample, seed, worker)
    finally:
        image.set_snap(None)
    api.remove(ioctx, clone)
    image.unprotect_snap(snapshot)
    image.remove_snap(snapshot)


def worker_run(args, run, worker, ioctx, progress, stop):
    api = rbd.RBD()
    name = f"ceto-stress-{run.name}-{worker}"
    total_blocks = args.image_mib * 1024 * 1024 // BLOCK
    rng = random.Random(args.seed + worker)
    model = {}
    stats = {"image": name, "reads": 0, "writes": 0, "bytes_read": 0,
             "bytes_written": 0, "snapshot_checks": 0, "verified_blocks": 0}
    latencies = []
    error = None
    try:
        api.create(ioctx, name, args.image_mib * 1024 * 1024,
                   old_format=False, features=rbd.RBD_FEATURE_LAYERING)
        with rbd.Image(ioctx, name) as image:
            deadline = time.monotonic() + args.seconds
            generation = 0
            while time.monotonic() < deadline and not stop.is_set():
                started = time.monotonic()
                length = min(rng.choice([1, 4, 16, 64]), total_blocks)
                block = rng.randrange(total_blocks - length + 1)
                if rng.random() < 0.7:
                    generation += 1
                    payload = b"".join(pattern(args.seed, worker, generation, b)
                                       for b in range(block, block + length))
                    written = image.write(payload, block * BLOCK)
                    if written != len(payload):
                        raise AssertionError(f"short write: {written}/{len(payload)}")
                    model.update((b, generation) for b in range(block, block + length))
                    stats["writes"] += 1
                    stats["bytes_written"] += len(payload)
                else:
                    verify(image, model, range(block, block + length), args.seed, worker)
                    stats["reads"] += 1
                    stats["bytes_read"] += length * BLOCK
                # Bound latency samples for arbitrarily long runs; recent 10k ops.
                latencies.append(time.monotonic() - started)
                if len(latencies) > 10000:
                    del latencies[:1000]
                count = stats["reads"] + stats["writes"]
                progress[worker] = count
                if count % args.verify_every == 0:
                    image.flush()
                    selected = rng.sample(range(total_blocks), min(64, total_blocks))
                    verify(image, model, selected, args.seed, worker)
                    stats["verified_blocks"] += len(selected)
                if count % args.snapshot_every == 0:
                    snapshot_check(api, ioctx, image, name, model, total_blocks, args.seed, worker)
                    stats["snapshot_checks"] += 1
            image.flush()
            # Always exercise cloning, including short runs.
            snapshot_check(api, ioctx, image, name, model, total_blocks, args.seed, worker)
            stats["snapshot_checks"] += 1
            verify(image, model, range(total_blocks), args.seed, worker)
            stats["verified_blocks"] += total_blocks
    except Exception as exc:
        stop.set()
        error = repr(exc)
    finally:
        # This is the latest observed model, not an external crash-test oracle.
        save(run / f"worker-{worker}-expected.json",
             {"seed": args.seed, "worker": worker, "image": name,
              "image_mib": args.image_mib, "blocks": model})
    if latencies:
        ordered = sorted(latencies)
        stats["recent_operation_latency_ms"] = {
            "samples": len(ordered),
            **{label: ordered[min(len(ordered) - 1, int((len(ordered) - 1) * fraction))] * 1000
               for label, fraction in [("p50", .5), ("p95", .95), ("p99", .99)]},
        }
    stats["error"] = error
    return stats


def cleanup_run(ioctx, manifest):
    api = rbd.RBD()
    # Exact names from a validated run descriptor; never sweep a pool by prefix.
    for worker in range(manifest["workers"]):
        name = f"ceto-stress-{manifest['run']}-{worker}"
        try:
            api.remove(ioctx, name + "-clone")
        except rbd.ImageNotFound:
            pass
        try:
            with rbd.Image(ioctx, name) as image:
                for snapshot in list(image.list_snaps()):
                    if image.is_protected_snap(snapshot["name"]):
                        image.unprotect_snap(snapshot["name"])
                    image.remove_snap(snapshot["name"])
            api.remove(ioctx, name)
        except rbd.ImageNotFound:
            pass


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seconds", type=int, default=60)
    parser.add_argument("--workers", type=int, default=4)
    parser.add_argument("--image-mib", type=int, default=64)
    parser.add_argument("--seed", type=int, default=20261204)
    parser.add_argument("--verify-every", type=int, default=100)
    parser.add_argument("--snapshot-every", type=int, default=500)
    parser.add_argument("--keep", action="store_true", help="retain successful fixtures too")
    parser.add_argument("--verify-run", help="read-check a completed retained run, including after a restart")
    parser.add_argument("--cleanup-run", help="remove exact fixtures of a previous recorded run")
    args = parser.parse_args()
    if not (1 <= args.workers <= 32 and 1 <= args.image_mib and args.image_mib * args.workers <= 4096
            and args.seconds > 0 and args.verify_every > 0 and args.snapshot_every > 0
            and 0 <= args.seed < 2**64 - 32):
        parser.error("require 1..32 workers, 1..4096 total MiB, positive intervals, and a uint64 seed")
    with rados.Rados(conffile="/state/ceph.conf", name="client.admin") as cluster:
        with cluster.open_ioctx("rbd") as ioctx:
            if args.cleanup_run and args.verify_run:
                parser.error("choose verification or cleanup, not both")
            if args.cleanup_run or args.verify_run:
                requested_run = args.cleanup_run or args.verify_run
                run_id = uuid.UUID(hex=requested_run).hex
                if run_id != requested_run:
                    parser.error("run ID must be the exact 32-character ID")
                manifest = json.loads((Path("/state/stress") / run_id / "run.json").read_text())
                if manifest["run"] != run_id or not 1 <= manifest["workers"] <= 32:
                    raise ValueError("Invalid run descriptor")
                if args.verify_run:
                    directory = Path("/state/stress") / run_id
                    report = json.loads((directory / "results.json").read_text())
                    if not report["passed"]:
                        raise ValueError("Only completed successful runs have a final-state recovery oracle")
                    for worker in range(manifest["workers"]):
                        expected = json.loads((directory / f"worker-{worker}-expected.json").read_text())
                        model = {int(block): generation for block, generation in expected["blocks"].items()}
                        with rbd.Image(ioctx, expected["image"]) as image:
                            verify(image, model, range(expected["image_mib"] * 1024 * 1024 // BLOCK),
                                   expected["seed"], worker)
                    save(directory / "retained-verification.json", {"passed": True, "run": run_id})
                    print(f"PASS: every block of all {manifest['workers']} retained stress images matches", flush=True)
                    return
                cleanup_run(ioctx, manifest)
                print(f"Removed exact RBD fixtures for {run_id}; reports retained", flush=True)
                return
            run = Path("/state/stress") / uuid.uuid4().hex
            run.mkdir(parents=True)
            manifest = {"run": run.name, **vars(args), "scope": "BlueStore sparse-file baseline"}
            save(run / "run.json", manifest)
            print(f"Run {run.name}: seed={args.seed}, {args.workers} workers, {args.seconds}s each", flush=True)
            progress = {}
            stop = threading.Event()
            started = time.monotonic()
            with concurrent.futures.ThreadPoolExecutor(max_workers=args.workers) as executor:
                futures = [executor.submit(worker_run, args, run, worker, ioctx, progress, stop)
                           for worker in range(args.workers)]
                pending = set(futures)
                while pending:
                    _, pending = concurrent.futures.wait(pending, timeout=10)
                    print(f"{time.monotonic() - started:.1f}s: {sum(progress.values())} operations; "
                          f"{len(pending)} workers active/verifying", flush=True)
                results = [future.result() for future in futures]
            passed = all(result["error"] is None for result in results)
            report = {**manifest, "passed": passed, "elapsed_seconds": time.monotonic() - started,
                      "results": results}
            save(run / "results.json", report)
            print(json.dumps(report, indent=2), flush=True)
            if passed and not args.keep:
                cleanup_run(ioctx, manifest)
            print(f"Reports: {run}/results.json; fixtures {'retained' if not passed or args.keep else 'removed'}", flush=True)
            if not passed:
                raise SystemExit(1)


if __name__ == "__main__":
    main()
