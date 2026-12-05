#!/usr/bin/env python3
"""Bounded, durable full-path comparison on the existing disposable APFS test LUN.

Imports the fail-closed identity guards from run-live-acceptance-suite.py. Only
the exact test target's sequential-write flag is changed. No raw writes, forced
unmounts, global preferences, credentials, network, SMB, TM or SIP changes.
On success leave that target optimized; on failure restore its compatibility
mount and retain all test files and the original failure receipt.
"""
from __future__ import annotations

import argparse
import datetime
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import statistics
import subprocess
import time
import traceback
import uuid

ROOT = Path(__file__).resolve().parent.parent


def load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


m = load("live", ROOT / "scripts/run-live-acceptance-suite.py")
probe = load("probe", ROOT / "benchmarks/results/live-acceptance/independent-apfs-probe.py")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--preflight", type=Path, required=True)
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--file-mib", type=int, default=512)
    args = parser.parse_args()
    if not (1 <= args.rounds <= 3 and 128 <= args.file_mib <= 1024):
        parser.error("bounded run requires 1..3 rounds and 128..1024 MiB per file")
    out = args.output.resolve()
    out.mkdir(mode=0o700, parents=True, exist_ok=False)
    os.chmod(out, 0o700)
    work = m.VOLUME_PATH / (".xvolume-sequential-" + str(uuid.uuid4()))
    preflight = json.loads(args.preflight.read_text())
    results = []
    fresh_manifest = None
    final_lineage = None
    error = None
    restoration_error = None
    post = None

    def save(name, data):
        path = out / name
        temporary = path.with_suffix(path.suffix + ".tmp")
        temporary.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n")
        temporary.replace(path)

    def progress(**fields):
        row = {"at": datetime.datetime.now().astimezone().isoformat(), **fields}
        save("progress.json", row)
        print(json.dumps(row), flush=True)

    def cli(*argv):
        return json.loads(m.run_cmd([m.APP_BIN, "--cli", *argv], timeout=145).stdout)

    initial = m.verify_lineage()
    target_id = initial["targetRecord"]["id"]
    original_record = initial["targetRecord"]

    def set_enabled(enabled):
        m.verify_detached_and_session_cleared()
        cli("set-target-write-optimization", "--id", target_id, "--enabled", str(enabled).lower())
        records = cli("list-targets")
        record = next(x for x in records if x["id"] == target_id)
        assert bool(record.get("optimizeSequentialWrites")) is enabled
        assert {k: v for k, v in record.items() if k != "optimizeSequentialWrites"} == {
            k: v for k, v in original_record.items() if k != "optimizeSequentialWrites"
        }, "Another target property changed"

    def detach():
        mounts = m.run_cmd(["/sbin/mount"]).stdout
        if f" on {m.VOLUME_PATH} (" in mounts:
            m.verify_lineage(require_noatime=False)
            cli("detach-target", "--id", target_id, "--timeout", "90")
        return m.verify_detached_and_session_cleared()

    def unchanged_sandbox_policy(policy):
        actual = m.read_sandbox_scheduler_policy()
        assert actual == policy == "standard", "Refuse to change global/sandbox preferences"
        return actual

    m.safe_detach = detach
    m.set_sandbox_scheduler_policy = unchanged_sandbox_policy

    def mount_mode(mode):
        detach()
        set_enabled(mode == "optimized")
        if mode == "optimized":
            cli("attach-target", "--id", target_id, "--timeout", "120")
            lineage = m.verify_lineage(expected_reads="async", expected_writes="async", expected_sandbox_policy="standard")
            assert lineage["effectiveRuntimeMode"]["frontendVolumeIO"]["kernelDataCache"] in ("readCache", "readcache")
            assert lineage["session"]["maximumWriteCommandBytes"] in (4194304, 8388608)
            assert lineage["session"]["backendSchedulerPolicy"] in (
                "boundedRangeOrdered(maxCmds:2,maxReadCmds:8,maxBytes:25165824,maxCoalesce:4194304)",
                "boundedRangeOrdered(maxCmds:2,maxReadCmds:8,maxBytes:25165824,maxCoalesce:8388608)",
            )
        else:
            lineage = m.safe_attach(query="?reads=async&writes=async&cache=writethrough", expected_reads="async", expected_writes="async")
            assert lineage["effectiveRuntimeMode"]["frontendVolumeIO"]["kernelDataCache"] == "writethrough"
            assert lineage["session"]["backendSchedulerPolicy"] == "standard"
            assert lineage["session"].get("maximumWriteCommandBytes") is None
        assert lineage["session"]["writeThrough"] is True
        return lineage

    def telemetry():
        sessions = cli("list-sessions")
        assert len(sessions) == 1 and sessions[0]["targetIQN"] == m.TARGET_IQN
        report = sessions[0]["backendTelemetry"]
        assert report["persistence"]["nonFuaWriteCount"] == 0
        return report

    def tm_status():
        r = subprocess.run(["tmutil", "status"], text=True, capture_output=True, timeout=15)
        return {"exitCode": r.returncode, "stdout": r.stdout, "stderr": r.stderr}

    def protected_checks():
        hashes = {p: hashlib.sha256(Path(p).read_bytes()).hexdigest() for p in preflight["protectedPreferences"]}
        assert hashes == preflight["protectedPreferences"], "Protected preferences changed"
        mounts = m.run_cmd(["/sbin/mount"]).stdout.splitlines()
        prior_smb = [x for x in preflight["mounts"]["stdout"].splitlines() if "(smbfs," in x]
        assert set(prior_smb).issubset(set(mounts)), "An existing SMB mount disappeared"
        assert "enabled" in m.run_cmd(["csrutil", "status"]).stdout
        return {"protectedPreferencesUnchanged": True, "SMBMountsPreserved": True, "SIPEnabled": True}

    save("method.json", {
        "sourceCommit": m.run_cmd(["git", "-C", str(ROOT), "rev-parse", "HEAD"]).stdout.strip(),
        "filesPerMode": args.rounds, "fileMiB": args.file_mib, "blockBytes": 1048576, "streams": 1,
        "data": "distinct random 1MiB blocks, generated and SHA256-hashed before the timer",
        "timer": "exclusive file creation, ascending F_NOCACHE writes, fsync + F_FULLFSYNC, close, directory fsync + F_FULLFSYNC",
        "baseline": "same installed binary; feature off; hdiutil async read/write + kernel writeThrough grant",
        "optimized": "same installed binary; per-target feature on; canonical AppCLI DiskImages2 async/readCache + decoupled 8-read/2-write scheduler + root up to 8MiB FUA coalescing",
        "order": "alternating B/E, E/B, B/E; clean detach/reattach between every sample",
        "persistence": "FUA true, non-FUA writes zero, local disk cache off in every round",
        "readback": "SHA256 after write and after clean remount; F_NOCACHE does not prove cold NAS reads",
        "boundary": "No physical power loss; no raw writes or changes to SMB, Time Machine, networking, SIP, certificates or keys",
        "helperSourceSHA256": m.file_sha256(ROOT / "scripts/run-live-acceptance-suite.py"),
        "runnerSourceSHA256": m.file_sha256(Path(__file__)),
    })
    try:
        protected_checks()
        assert shutil.disk_usage(m.VOLUME_PATH).free > (args.rounds * 2 * args.file_mib + 1024) * 1048576
        assert probe.verify(json.loads((ROOT / "benchmarks/results/live-acceptance/independent-apfs-manifest.json").read_text()))["passed"]
        progress(phase="new_APFS_compatibility_fixture")
        fresh_manifest = probe.prepare()
        save("new-APFS-fixture-manifest-private.json", fresh_manifest)
        assert probe.verify(fresh_manifest)["passed"]
        work.mkdir(mode=0o700, exist_ok=False)
        for pair in range(args.rounds):
            order = ["baseline", "optimized"] if pair % 2 == 0 else ["optimized", "baseline"]
            for mode in order:
                progress(phase="mounting", pair=pair + 1, mode=mode, completed=len(results))
                lineage = mount_mode(mode)
                blocks = [os.urandom(1048576) for _ in range(args.file_mib)]
                expected = hashlib.sha256()
                for block in blocks:
                    expected.update(block)
                path = work / f"pair-{pair + 1}-{mode}-{args.file_mib}MiB.bin"
                before = telemetry()
                tm_before = tm_status()
                sampler = m.ProcessMetricsSampler(lineage["daemonPID"], lineage["fsextPID"])
                sampler.start()
                progress(phase="writing", pair=pair + 1, mode=mode, MiB=0, totalMiB=args.file_mib)
                latencies = []
                start = time.perf_counter()
                with open(path, "xb", buffering=0) as file:
                    fcntl.fcntl(file.fileno(), m.F_NOCACHE, 1)
                    for index, block in enumerate(blocks):
                        call_start = time.perf_counter()
                        assert file.write(block) == len(block), "Short write"
                        latencies.append((time.perf_counter() - call_start) * 1000)
                        if (index + 1) % 64 == 0:
                            progress(phase="writing", pair=pair + 1, mode=mode, MiB=index + 1, totalMiB=args.file_mib, elapsedSeconds=time.perf_counter() - start)
                    calls_elapsed = time.perf_counter() - start
                    sync_start = time.perf_counter()
                    m.durable_sync(file.fileno())
                    fullfsync_seconds = time.perf_counter() - sync_start
                directory_fullfsync_ms = m.durable_sync_dir(work)
                elapsed = time.perf_counter() - start
                resources = sampler.stop(elapsed)
                after = telemetry()
                actual, _ = m.nocache_sha256(path)
                assert actual == expected.hexdigest(), "Readback SHA256 mismatch"
                result = {
                    "pair": pair + 1, "mode": mode, "file": str(path), "bytes": args.file_mib * 1048576,
                    "sha256": actual, "elapsedSecondsIncludingFileAndDirectoryFullfsync": elapsed,
                    "throughputMiBps": args.file_mib / elapsed, "throughputMBps": args.file_mib * 1048576 / 1000000 / elapsed,
                    "writeCallsElapsedSeconds": calls_elapsed, "fileFullfsyncSeconds": fullfsync_seconds,
                    "directoryFullfsyncMs": directory_fullfsync_ms, "writeCallP50Ms": statistics.median(latencies),
                    "writeCallP99Ms": m.percentile(latencies, 99), "backendTelemetryBefore": before, "backendTelemetryAfter": after,
                    "resources": resources, "timeMachineBefore": tm_before, "timeMachineAfter": tm_status(),
                    "readbackSHA256Verified": True, "lineage": lineage,
                }
                results.append(result)
                save(f"pair-{pair + 1}-{mode}.json", result)
                progress(phase="sample_complete", pair=pair + 1, mode=mode, MiBps=result["throughputMiBps"], MBps=result["throughputMBps"], completed=len(results))
                del blocks
        final_lineage = mount_mode("optimized")
        for result in results:
            actual, _ = m.nocache_sha256(Path(result["file"]))
            assert actual == result["sha256"], "SHA mismatch after clean remount"
            result["readbackSHA256VerifiedAfterCleanRemount"] = True
        assert probe.verify(fresh_manifest)["passed"]
        assert probe.verify(json.loads((ROOT / "benchmarks/results/live-acceptance/independent-apfs-manifest.json").read_text()))["passed"]
        baseline_file_env = os.environ.get("XVOLUME_ACCEPTANCE_BASELINE_FILE")
        baseline_sha_env = os.environ.get("XVOLUME_ACCEPTANCE_BASELINE_SHA256")
        if baseline_file_env and baseline_sha_env:
            old = m.VOLUME_PATH / baseline_file_env
            assert m.nocache_sha256(old)[0] == baseline_sha_env
        progress(phase="read_only_fsck")
        # Derive the device from verified UUID/lineage; never assume disk numbers.
        device = "/dev/" + final_lineage["apfsDevice"]
        m.run_cmd(["diskutil", "unmount", str(m.VOLUME_PATH)], timeout=90)
        fsck = m.run_cmd(["/sbin/fsck_apfs", "-n", device], timeout=180)
        save("read-only-fsck.json", {"device": device, "exitCode": fsck.returncode, "stdout": fsck.stdout, "stderr": fsck.stderr})
        m.run_cmd(["diskutil", "mount", device], timeout=60)
        final_lineage = m.verify_lineage(expected_reads="async", expected_writes="async", expected_sandbox_policy="standard")
        post = {**protected_checks(), "allNewFilesSHA256AfterCleanRemount": True, "newAndOriginalAPFSMetadataPassed": True, "original2GiBSHA256Passed": True, "readOnlyFsckExitCode": 0}
        assert work.parent == m.VOLUME_PATH and work.name.startswith(".xvolume-sequential-")
        shutil.rmtree(work)
        post["ownBenchmarkFilesCleaned"] = True
    except BaseException as exc:
        error = {"error": repr(exc), "traceback": traceback.format_exc()}
    finally:
        if error is not None:
            try:
                progress(phase="failure_restore_compatibility_mount")
                detach()
                set_enabled(False)
                cli("attach-target", "--id", target_id, "--timeout", "120")
                final_lineage = m.verify_lineage()
            except BaseException as exc:
                restoration_error = {"error": repr(exc), "traceback": traceback.format_exc()}
    report = {"passed": error is None and restoration_error is None, "results": results, "error": error, "restorationError": restoration_error, "postChecks": post, "finalLineage": final_lineage, "preservedFailedWorkDirectory": str(work) if work.exists() else None}
    if report["passed"]:
        medians = {mode: statistics.median(r["throughputMiBps"] for r in results if r["mode"] == mode) for mode in ["baseline", "optimized"]}
        report["medianThroughputMiBps"] = medians
        report["medianImprovementPct"] = (medians["optimized"] / medians["baseline"] - 1) * 100
        report["pairedImprovementPct"] = [(next(r["throughputMiBps"] for r in results if r["pair"] == p and r["mode"] == "optimized") / next(r["throughputMiBps"] for r in results if r["pair"] == p and r["mode"] == "baseline") - 1) * 100 for p in range(1, args.rounds + 1)]
    save("sequential-write-results.json", report)
    progress(phase="complete" if report["passed"] else "failed", passed=report["passed"], error=error, restorationError=restoration_error, medianThroughputMiBps=report.get("medianThroughputMiBps"), medianImprovementPct=report.get("medianImprovementPct"))
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
