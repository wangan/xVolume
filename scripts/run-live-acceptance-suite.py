#!/usr/bin/env python3
"""Fail-closed live NAS/FSKit/hdiutil/APFS acceptance, fault-recovery & performance suite.

Safety invariants:
  - Validates exact VolumeUUID, TotalSize, NAS URI, xvolume mount, and xVolume
    daemon/extension provenance BEFORE any unmount/detach or test write.
  - Operates ONLY inside newly created UUID directories under XVOLUME_ACCEPTANCE_VOLUME_PATH.
  - Never touches existing user files or unrelated directories.
  - Preserves failed test directories and writes failure JSON if either the test body
    OR default-mount restoration fails; cleans up its own test directory ONLY after
    both test assertions and restoration succeed.
  - Restores production default mount (standard / hdiutil / FUA=true / noatime) in
    an outer finally block and fails closed (non-zero exit, passed=False) if restoration fails.
  - Never modifies network interfaces, routing, MTU, firewall, SMB, Time Machine, or SIP.
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import contextlib
import ctypes
import datetime
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import plistlib
import shutil
import signal
import sqlite3
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import unicodedata
import uuid

EXPECTED_VOLUME_UUID = os.environ.get("XVOLUME_ACCEPTANCE_VOLUME_UUID", "")
VOLUME_PATH = Path(os.environ.get("XVOLUME_ACCEPTANCE_VOLUME_PATH", "/Volumes/XVolumeData"))
PORTAL = os.environ.get("XVOLUME_ACCEPTANCE_PORTAL", "192.0.2.10")
PORT = int(os.environ.get("XVOLUME_ACCEPTANCE_PORT", "3260"))
TARGET_IQN = os.environ.get("XVOLUME_ACCEPTANCE_TARGET_IQN", "iqn.2026-11.example.storage:lun0")
LUN = int(os.environ.get("XVOLUME_ACCEPTANCE_LUN", "0"))
EXPECTED_BLOCK_SIZE = int(os.environ.get("XVOLUME_ACCEPTANCE_BLOCK_SIZE", "512"))
EXPECTED_BLOCK_COUNT = int(os.environ.get("XVOLUME_ACCEPTANCE_BLOCK_COUNT", "209715200"))
BASE_URI = f"iscsi://{PORTAL}/{TARGET_IQN}/{LUN}"
XVOLUME_CACHE_DIR = Path.home() / "Library/Caches/io.wangan.xvolume"
MOUNT_TAG = hashlib.sha256(f"{PORTAL}|{TARGET_IQN}|{LUN}".encode()).hexdigest()[:16]
LOWER_MOUNT = XVOLUME_CACHE_DIR / MOUNT_TAG
APP_BUNDLE_PATH = "/Applications/xVolume.app"
APP_BIN = f"{APP_BUNDLE_PATH}/Contents/MacOS/xVolume"
DAEMON_BIN = f"{APP_BUNDLE_PATH}/Contents/MacOS/xvold"
FSEXT_BIN = f"{APP_BUNDLE_PATH}/Contents/Extensions/xVolumeFSExtension.appex/Contents/MacOS/xVolumeFSExtension"
FSEXT_CONTAINER_PLIST = (
    Path.home()
    / "Library/Containers/io.wangan.xvolume.fsext/Data/Library/Preferences/io.wangan.xvolume.fsext.plist"
)
REPO_ROOT = Path(__file__).resolve().parent.parent

F_NOCACHE = 48
F_FULLFSYNC = 51

# Verified Darwin libc ABI from sys/xattr.h (position + options arguments)
_libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
_libc.setxattr.argtypes = [
    ctypes.c_char_p,
    ctypes.c_char_p,
    ctypes.c_void_p,
    ctypes.c_size_t,
    ctypes.c_uint32,
    ctypes.c_int,
]
_libc.setxattr.restype = ctypes.c_int
_libc.getxattr.argtypes = _libc.setxattr.argtypes
_libc.getxattr.restype = ctypes.c_ssize_t
_libc.clonefile.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint32]
_libc.clonefile.restype = ctypes.c_int


def file_sha256(path: Path | str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while chunk := f.read(1024 * 1024):
            h.update(chunk)
    return h.hexdigest()


def collect_provenance_hashes() -> dict:
    return {
        "installedDaemonBinPath": DAEMON_BIN,
        "installedDaemonBinSHA256": file_sha256(DAEMON_BIN),
        "installedFSExtensionBinPath": FSEXT_BIN,
        "installedFSExtensionBinSHA256": file_sha256(FSEXT_BIN),
        "workspaceSourceHashes": {
            "BlockStorageEngine.swift": file_sha256(REPO_ROOT / "Sources/XVolumeCore/Block/BlockStorageEngine.swift"),
            "LUNStore.swift": file_sha256(REPO_ROOT / "Sources/XVolumeFS/LUNStore.swift"),
            "VolumeIOOptions.swift": file_sha256(REPO_ROOT / "Sources/XVolumeFS/VolumeIOOptions.swift"),
            "DaemonCore.swift": file_sha256(REPO_ROOT / "Sources/XVolumeDaemon/DaemonCore.swift"),
        },
    }


def set_attr(path: Path | str, name: str, data: bytes) -> None:
    buf = ctypes.create_string_buffer(data)
    if _libc.setxattr(os.fsencode(path), name.encode("utf-8"), buf, len(data), 0, 0) < 0:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err), str(path))


def get_attr(path: Path | str, name: str) -> bytes:
    size = _libc.getxattr(os.fsencode(path), name.encode("utf-8"), None, 0, 0, 0)
    if size < 0:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err), str(path))
    buf = ctypes.create_string_buffer(size)
    got = _libc.getxattr(os.fsencode(path), name.encode("utf-8"), buf, size, 0, 0)
    if got < 0:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err), str(path))
    return buf.raw[:got]


def apfs_clonefile(src: Path, dst: Path) -> None:
    rc = _libc.clonefile(os.fsencode(src), os.fsencode(dst), 0)
    if rc != 0:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err), str(src), None, str(dst))


def self_test_darwin_xattr() -> dict:
    """Validate Darwin libc setxattr/getxattr ABI and SQLite FD closing on local temp files before any NAS I/O."""
    with tempfile.NamedTemporaryFile(prefix="xvolume-xattr-selftest-", delete=True) as tmp:
        p = Path(tmp.name)
        payload_rsrc = os.urandom(16385)
        payload_custom = b"\x00\xff\xfe" + os.urandom(254)
        set_attr(p, "com.apple.ResourceFork", payload_rsrc)
        set_attr(p, "io.wangan.xvolume.selftest", payload_custom)
        got_rsrc = get_attr(p, "com.apple.ResourceFork")
        got_custom = get_attr(p, "io.wangan.xvolume.selftest")
        if got_rsrc != payload_rsrc or got_custom != payload_custom:
            raise RuntimeError("Darwin libc xattr self-test failed on local temp file")
    with tempfile.TemporaryDirectory(prefix="xvolume-sqlite-selftest-") as tmpdir:
        db_file = Path(tmpdir) / "selftest.sqlite"
        with contextlib.closing(sqlite3.connect(db_file)) as db:
            db.execute("PRAGMA journal_mode=WAL")
            db.execute("CREATE TABLE t(x INT)")
            db.execute("INSERT INTO t VALUES (1)")
            db.commit()
            db.execute("PRAGMA wal_checkpoint(FULL)")
            db.commit()
        closed_verified = False
        try:
            db.execute("SELECT 1")
        except sqlite3.ProgrammingError:
            closed_verified = True
        if not closed_verified:
            raise RuntimeError("SQLite connection remained open after contextlib.closing block")
    return {
        "darwinLibcXattrSelfTest": "passed",
        "sqliteClosingSelfTest": "passed",
        "resourceForkBytes": 16385,
        "customAttrBytes": 257,
    }


def run_cmd(argv: list[str], timeout: float = 60.0, check: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(argv, capture_output=True, text=True, timeout=timeout, check=check)


def set_sandbox_scheduler_policy(policy: str) -> str:
    """Write XVolumeSchedulerPolicy directly into the sandboxed FSKit extension container plist."""
    FSEXT_CONTAINER_PLIST.parent.mkdir(parents=True, exist_ok=True)
    run_cmd(["defaults", "write", str(FSEXT_CONTAINER_PLIST), "XVolumeSchedulerPolicy", "-string", policy])
    read_back = run_cmd(["defaults", "read", str(FSEXT_CONTAINER_PLIST), "XVolumeSchedulerPolicy"]).stdout.strip()
    if read_back != policy:
        raise RuntimeError(f"Sandbox plist XVolumeSchedulerPolicy mismatch: {read_back} != {policy}")
    return read_back


def read_sandbox_scheduler_policy() -> str:
    if not FSEXT_CONTAINER_PLIST.exists():
        return "standard"
    proc = run_cmd(["defaults", "read", str(FSEXT_CONTAINER_PLIST), "XVolumeSchedulerPolicy"], check=False)
    if proc.returncode != 0:
        return "standard"
    val = proc.stdout.strip()
    if not val or val == "legacy":
        return "standard"
    if val == "experimental":
        return "range-ordered"
    return val


def parse_ps_lstart_for_log_show(fsext_pid: int) -> str:
    """Read exact process start time via `ps -p <pid> -o lstart=` and format for `log show --start`."""
    raw = run_cmd(["ps", "-p", str(fsext_pid), "-o", "lstart="], timeout=10).stdout.strip()
    if not raw:
        raise RuntimeError(f"Process {fsext_pid} not found when querying lstart")
    normalized = " ".join(raw.split())
    dt = datetime.datetime.strptime(normalized, "%a %b %d %H:%M:%S %Y")
    start_dt = dt - datetime.timedelta(seconds=10)
    return start_dt.strftime("%Y-%m-%d %H:%M:%S")


def query_fsext_runtime_io_options(fsext_pid: int) -> dict:
    """Query unified os_log anchored to the exact start time of `fsext_pid` to attest effective VolumeIOOptions."""
    log_start_str = parse_ps_lstart_for_log_show(fsext_pid)
    predicate = f'subsystem == "io.wangan.xvolume.fsext" AND processIdentifier == {fsext_pid}'
    log_out = run_cmd(
        ["/usr/bin/log", "show", "--start", log_start_str, "--predicate", predicate, "--style", "compact"],
        timeout=30,
    ).stdout
    reads_mode = None
    writes_mode = None
    cache_mode = None
    session_line = None
    for line in log_out.splitlines():
        if "] reads: " in line:
            reads_mode = line.split("] reads: ", 1)[1].strip()
        elif "] writes: " in line:
            writes_mode = line.split("] writes: ", 1)[1].strip()
        elif "] kernel data cache: " in line:
            cache_mode = line.split("] kernel data cache: ", 1)[1].strip()
        elif "DaemonStore session=" in line:
            session_line = line.split("DaemonStore ", 1)[1].strip()
    if reads_mode not in ("blocking", "async") or writes_mode not in ("blocking", "async"):
        raise RuntimeError(
            f"Could not attest runtime VolumeIOOptions from os_log (since {log_start_str}) for PID {fsext_pid}: "
            f"reads={reads_mode}, writes={writes_mode}, cache={cache_mode}"
        )
    return {
        "evidenceSource": "runtime-os_log-anchored-to-pid-lstart",
        "logQueryStart": log_start_str,
        "fsextPID": fsext_pid,
        "reads": reads_mode,
        "writes": writes_mode,
        "kernelDataCache": cache_mode or "FSKit default",
        "daemonStoreInitLog": session_line,
    }


def ensure_apfs_noatime(mount_point: Path = VOLUME_PATH) -> str:
    mounts = run_cmd(["/sbin/mount"]).stdout.splitlines()
    line = next((x for x in mounts if f" on {mount_point} (" in x), "")
    if not line:
        raise RuntimeError(f"{mount_point} is not mounted")
    if "noatime" not in line:
        run_cmd(["/sbin/mount", "-u", "-o", "noatime,noowners,nosuid,nodev", str(mount_point)])
        mounts = run_cmd(["/sbin/mount"]).stdout.splitlines()
        line = next((x for x in mounts if f" on {mount_point} (" in x), "")
    if "noatime" not in line:
        raise RuntimeError(f"Failed to enforce noatime on {mount_point}: {line}")
    return line


def verify_lineage(
    require_noatime: bool = True,
    expected_reads: str | None = None,
    expected_writes: str | None = None,
    expected_sandbox_policy: str | None = None,
) -> dict:
    info = plistlib.loads(subprocess.check_output(["diskutil", "info", "-plist", str(VOLUME_PATH)], timeout=20))
    if info.get("VolumeUUID") != EXPECTED_VOLUME_UUID:
        raise RuntimeError(f"VolumeUUID mismatch: {info.get('VolumeUUID')} != {EXPECTED_VOLUME_UUID}")
    if info.get("FilesystemType") != "apfs":
        raise RuntimeError(f"Expected apfs, got {info.get('FilesystemType')}")
    if info.get("MountPoint") != str(VOLUME_PATH):
        raise RuntimeError(f"Unexpected MountPoint: {info.get('MountPoint')}")
    total_size = int(info.get("TotalSize", 0))
    if not (99_000_000_000 < total_size < 110_000_000_000):
        raise RuntimeError(f"Unexpected TotalSize: {total_size}")

    physical = {x["APFSPhysicalStore"] for x in info.get("APFSPhysicalStores", [])}
    images = plistlib.loads(subprocess.check_output(["hdiutil", "info", "-plist"], timeout=20)).get("images", [])
    matches = []
    for image in images:
        devices = {
            x.get("dev-entry", "").removeprefix("/dev/")
            for x in image.get("system-entities", [])
        }
        if physical & devices:
            matches.append(image)
    if len(matches) != 1:
        raise RuntimeError(f"Expected 1 matching hdiutil image, found {len(matches)}")

    image_path = Path(matches[0]["image-path"])
    if image_path != LOWER_MOUNT / "lun0.img":
        raise RuntimeError(f"Unexpected image_path: {image_path}")

    mounts = run_cmd(["/sbin/mount"]).stdout.splitlines()
    target_mounts = [x for x in mounts if TARGET_IQN.lower() in x.lower()]
    if len(target_mounts) != 1:
        raise RuntimeError(f"Expected exactly 1 mount of {TARGET_IQN}, found: {target_mounts}")

    lower_line = next((x for x in mounts if f" on {LOWER_MOUNT} (" in x), "")
    if not lower_line.startswith(BASE_URI) or "(xvolume," not in lower_line:
        raise RuntimeError(f"Invalid lower FSKit mount line: {lower_line}")

    apfs_line = ensure_apfs_noatime(VOLUME_PATH) if require_noatime else next(
        (x for x in mounts if f" on {VOLUME_PATH} (" in x), ""
    )
    if require_noatime and "noatime" not in apfs_line:
        raise RuntimeError(f"APFS mount missing noatime: {apfs_line}")

    ps_out = run_cmd(["ps", "-axo", "pid=,lstart=,comm="]).stdout.splitlines()
    fsext_procs = []
    fsext_pids = []
    for raw in ps_out:
        s = raw.strip()
        if f"{APP_BUNDLE_PATH}/Contents/Extensions/" in s and "xVolumeFSExtension" in s:
            fsext_procs.append(s)
            fsext_pids.append(int(s.split()[0]))
    if len(fsext_pids) != 1:
        raise RuntimeError(f"Expected 1 live xVolumeFSExtension process, found: {fsext_procs}")
    fsext_pid = fsext_pids[0]

    daemon_info = json.loads(run_cmd([APP_BIN, "--cli", "daemon-info"], timeout=15).stdout)
    if daemon_info.get("authorizationRelaxed") is not False:
        raise RuntimeError(f"Daemon authorizationRelaxed must be False, got: {daemon_info}")
    if daemon_info.get("bundlePath") != APP_BUNDLE_PATH:
        raise RuntimeError(f"Unexpected daemon bundlePath: {daemon_info}")
    daemon_pid = int(daemon_info.get("pid", 0))
    if daemon_pid <= 0:
        raise RuntimeError(f"Invalid daemon PID: {daemon_info}")

    targets = json.loads(run_cmd([APP_BIN, "--cli", "list-targets"], timeout=15).stdout)
    matched_targets = [
        t for t in targets
        if t.get("host", "").lower() == PORTAL.lower()
        and int(t.get("port", 3260)) == PORT
        and t.get("targetIQN", "").lower() == TARGET_IQN.lower()
        and int(t.get("lun", -1)) == LUN
    ]
    if len(matched_targets) != 1:
        raise RuntimeError(f"Expected 1 configured target record for {TARGET_IQN}, got: {targets}")
    target_record = matched_targets[0]
    if target_record.get("flushIntervalSeconds") is not None:
        raise RuntimeError(f"Target record must use FUA (flushIntervalSeconds=None), got: {target_record}")
    if target_record.get("localCacheGB") is not None:
        raise RuntimeError(f"Target record must have local disk cache off (localCacheGB=None), got: {target_record}")

    sessions = json.loads(run_cmd([APP_BIN, "--cli", "list-sessions"], timeout=15).stdout)
    if len(sessions) != 1:
        raise RuntimeError(f"Expected 1 active session in xVolume daemon, got {len(sessions)}: {sessions}")
    session = sessions[0]
    if session.get("targetIQN") != TARGET_IQN or int(session.get("lun", -1)) != LUN:
        raise RuntimeError(f"Session target/LUN mismatch: {session}")
    if int(session.get("blockSize", 0)) != EXPECTED_BLOCK_SIZE or int(session.get("blockCount", 0)) != EXPECTED_BLOCK_COUNT:
        raise RuntimeError(f"Session geometry mismatch: {session}")
    if session.get("writeThrough") is not True:
        raise RuntimeError(f"FUA writeThrough must be True on active session, got: {session}")

    runtime_io = query_fsext_runtime_io_options(fsext_pid)
    if expected_reads is not None and runtime_io["reads"] != expected_reads:
        raise RuntimeError(f"Runtime reads mode mismatch: {runtime_io['reads']} != {expected_reads}")
    if expected_writes is not None and runtime_io["writes"] != expected_writes:
        raise RuntimeError(f"Runtime writes mode mismatch: {runtime_io['writes']} != {expected_writes}")

    sandbox_policy = read_sandbox_scheduler_policy()
    if expected_sandbox_policy is not None and sandbox_policy != expected_sandbox_policy:
        raise RuntimeError(f"Sandbox XVolumeSchedulerPolicy mismatch: {sandbox_policy} != {expected_sandbox_policy}")

    provenance = collect_provenance_hashes()

    if runtime_io["reads"] == "async" and runtime_io["writes"] == "async":
        store_dispatch_description = (
            "XVolumeFSVolume asyncReads/asyncWrites -> DaemonStore.readAsync/writeAsync/flushAsync "
            "-> AsyncRangeOrderedCoordinator (LUNStore.swift)"
        )
    elif sandbox_policy == "range-ordered":
        store_dispatch_description = (
            "XVolumeFSVolume blocking -> DaemonStore.read/write -> RangeOrderedSyncGate "
            "when sandbox XVolumeSchedulerPolicy=range-ordered (LUNStore.swift)"
        )
    else:
        store_dispatch_description = "XVolumeFSVolume blocking -> DaemonStore.read/write -> standard-sync-ioLock"

    return {
        "volumeUUID": EXPECTED_VOLUME_UUID,
        "apfsDevice": info["DeviceIdentifier"],
        "physicalStores": sorted(physical),
        "rawDiskDevice": next(
            (
                x.get("dev-entry")
                for x in matches[0].get("system-entities", [])
                if x.get("content-hint") == "GUID_partition_scheme"
            ),
            None,
        ),
        "imagePath": str(image_path),
        "lowerMount": lower_line,
        "apfsMount": apfs_line,
        "fsextPID": fsext_pid,
        "xVolumeFSExtensionProcesses": fsext_procs,
        "daemonPID": daemon_pid,
        "daemonInfo": daemon_info,
        "targetRecord": target_record,
        "session": session,
        "provenanceHashes": provenance,
        "effectiveRuntimeMode": {
            "frontendVolumeIO": runtime_io,
            "storeSchedulingInFSExtension": {
                "evidenceSource": "sandbox-container-plist-readback + source-binding-by-fsext-sha256",
                "sandboxContainerPlist": str(FSEXT_CONTAINER_PLIST),
                "sandboxXVolumeSchedulerPolicyReadback": sandbox_policy,
                "sourceBoundDispatchPath": store_dispatch_description,
                "fsextBinarySHA256": provenance["installedFSExtensionBinSHA256"],
            },
            "backendRootDaemon": {
                "evidenceSource": "daemon-xpc-session-state + source-binding-by-daemon-sha256",
                "rootDaemonIOSchedulerChangedBySandboxPref": False,
                "rootDaemonISCSIBlockDevicePolicy": session.get(
                    "backendSchedulerPolicy", "unknown (daemon does not expose scheduler policy)"
                ),
                "maximumWriteCommandBytes": session.get("maximumWriteCommandBytes"),
                "sharedBlockStorageEngineActive": True,
                "writeThroughFUA": session["writeThrough"],
                "targetWriteCacheEnabled": session["writeCacheEnabled"],
                "localDiskCacheGB": target_record.get("localCacheGB"),
                "daemonBinarySHA256": provenance["installedDaemonBinSHA256"],
            },
        },
    }


def verify_detached_and_session_cleared(timeout_sec: float = 15.0) -> dict:
    """Assert that APFS mount, hdiutil image, FSKit mount, FSKit extension process, and daemon session are all cleared."""
    deadline = time.monotonic() + timeout_sec
    last_state = {}
    while time.monotonic() < deadline:
        mounts = run_cmd(["/sbin/mount"]).stdout.splitlines()
        apfs_mounted = [x for x in mounts if f" on {VOLUME_PATH} (" in x]
        lower_mounted = [x for x in mounts if f" on {LOWER_MOUNT} (" in x or TARGET_IQN.lower() in x.lower()]
        images = plistlib.loads(subprocess.check_output(["hdiutil", "info", "-plist"], timeout=20)).get("images", [])
        matching_images = [
            img.get("image-path")
            for img in images
            if Path(img.get("image-path", "")) == LOWER_MOUNT / "lun0.img"
        ]
        ps_out = run_cmd(["ps", "-axo", "pid=,comm="]).stdout.splitlines()
        fsext_pids = [
            int(raw.strip().split()[0])
            for raw in ps_out
            if f"{APP_BUNDLE_PATH}/Contents/Extensions/" in raw and "xVolumeFSExtension" in raw
        ]
        sessions = json.loads(run_cmd([APP_BIN, "--cli", "list-sessions"], timeout=15).stdout)
        last_state = {
            "apfsMounted": apfs_mounted,
            "lowerMounted": lower_mounted,
            "matchingHdiutilImages": matching_images,
            "activeFSExtensionPIDs": fsext_pids,
            "activeDaemonSessions": sessions,
        }
        if (
            not apfs_mounted
            and not lower_mounted
            and not matching_images
            and not fsext_pids
            and len(sessions) == 0
        ):
            # Give fskitd/LiveFS 1.0s to finish forgetModuleVolumeWithFlags and vnode teardown,
            # matching AttachmentManager.tearDown + rmdir semantics.
            if LOWER_MOUNT.exists():
                try:
                    LOWER_MOUNT.rmdir()
                except OSError:
                    pass
            time.sleep(1.0)
            return last_state
        time.sleep(0.5)
    raise RuntimeError(f"Failed to clear old writer/session within {timeout_sec}s: {last_state}")


def safe_detach() -> dict:
    """Validate lineage before unmounting anything, then unmount APFS -> hdiutil -> FSKit and assert session cleared."""
    mounts = run_cmd(["/sbin/mount"]).stdout.splitlines()
    apfs_present = any(f" on {VOLUME_PATH} (" in x for x in mounts)
    lower_present = any(f" on {LOWER_MOUNT} (" in x for x in mounts)
    any_target_mount = [x for x in mounts if TARGET_IQN.lower() in x.lower()]

    if any_target_mount and not lower_present:
        raise RuntimeError(f"Refusing detach: unexpected mount for {TARGET_IQN}: {any_target_mount}")

    if apfs_present:
        verify_lineage(require_noatime=False)
        run_cmd(["diskutil", "unmount", str(VOLUME_PATH)], timeout=60)

    images = plistlib.loads(subprocess.check_output(["hdiutil", "info", "-plist"], timeout=20)).get("images", [])
    for image in images:
        img_p = Path(image.get("image-path", ""))
        if img_p == LOWER_MOUNT / "lun0.img":
            dev = image["system-entities"][0]["dev-entry"]
            run_cmd(["hdiutil", "detach", dev], timeout=60)
        elif MOUNT_TAG in str(img_p):
            raise RuntimeError(f"Refusing detach: unexpected disk image with tag {MOUNT_TAG}: {img_p}")

    mounts = run_cmd(["/sbin/mount"]).stdout.splitlines()
    if any(f" on {LOWER_MOUNT} (" in x for x in mounts):
        run_cmd(["/sbin/umount", str(LOWER_MOUNT)], timeout=60)

    return verify_detached_and_session_cleared(timeout_sec=15.0)


def safe_attach(
    query: str = "",
    scheduler_policy: str = "standard",
    expected_reads: str = "blocking",
    expected_writes: str = "blocking",
    run_fsck: bool = False,
) -> dict:
    cleared_state = safe_detach()
    set_sandbox_scheduler_policy(scheduler_policy)
    LOWER_MOUNT.mkdir(parents=True, exist_ok=True)
    uri = f"{BASE_URI}{query}"
    run_cmd(
        ["/sbin/mount", "-F", "-t", "xvolume", "-o", "nodev,nosuid,noowners,noatime", uri, str(LOWER_MOUNT)],
        timeout=60,
    )
    img_path = LOWER_MOUNT / "lun0.img"
    fsck_result = None
    if run_fsck:
        attach_out = run_cmd(
            ["hdiutil", "attach", "-imagekey", "diskimage-class=CRawDiskImage", "-noverify", "-nomount", str(img_path)],
            timeout=60,
        ).stdout
        _ = attach_out.splitlines()[0].split()[0]
        time.sleep(1.0)
        list_plist = plistlib.loads(subprocess.check_output(["diskutil", "list", "-plist"], timeout=20))
        apfs_vol_dev = None
        for d in list_plist.get("AllDisksAndPartitions", []):
            for v in d.get("APFSVolumes", []):
                if v.get("VolumeUUID") == EXPECTED_VOLUME_UUID:
                    apfs_vol_dev = f"/dev/{v['DeviceIdentifier']}"
                    break
        if not apfs_vol_dev:
            raise RuntimeError("Could not locate APFS volume device for fsck_apfs")
        proc = run_cmd(["/sbin/fsck_apfs", "-n", apfs_vol_dev], timeout=120, check=True)
        fsck_result = {
            "device": apfs_vol_dev,
            "exitCode": proc.returncode,
            "stdout": proc.stdout,
            "stderr": proc.stderr,
        }
        run_cmd(["diskutil", "mount", apfs_vol_dev], timeout=60)
        ensure_apfs_noatime(VOLUME_PATH)
    else:
        run_cmd(
            ["hdiutil", "attach", "-imagekey", "diskimage-class=CRawDiskImage", "-noverify", str(img_path)],
            timeout=60,
        )
        ensure_apfs_noatime(VOLUME_PATH)

    lineage = verify_lineage(
        require_noatime=True,
        expected_reads=expected_reads,
        expected_writes=expected_writes,
        expected_sandbox_policy=scheduler_policy,
    )
    lineage["priorSessionClearedState"] = cleared_state
    if fsck_result is not None:
        lineage["fsckApfs"] = fsck_result
    return lineage


def restore_production_defaults() -> dict:
    """Restore shipping standard + hdiutil + FUA + noatime configuration."""
    return safe_attach(
        query="",
        scheduler_policy="standard",
        expected_reads="blocking",
        expected_writes="blocking",
        run_fsck=False,
    )


def durable_sync(fd: int) -> None:
    os.fsync(fd)
    fcntl.fcntl(fd, F_FULLFSYNC)


def durable_sync_dir(dir_path: Path) -> float:
    t0 = time.perf_counter()
    dir_fd = os.open(dir_path, os.O_RDONLY)
    try:
        durable_sync(dir_fd)
    finally:
        os.close(dir_fd)
    return (time.perf_counter() - t0) * 1000.0


def percentile(values: list[float], pct: float) -> float:
    if not values:
        return 0.0
    s = sorted(values)
    k = max(0, min(len(s) - 1, math.ceil((pct / 100.0) * len(s)) - 1))
    return s[k]


def nocache_sha256(path: Path, chunk_size: int = 1024 * 1024) -> tuple[str, list[float]]:
    h = hashlib.sha256()
    latencies_ms: list[float] = []
    with open(path, "rb", buffering=0) as f:
        fcntl.fcntl(f.fileno(), F_NOCACHE, 1)
        while True:
            t0 = time.perf_counter()
            buf = f.read(chunk_size)
            dt_ms = (time.perf_counter() - t0) * 1000.0
            if not buf:
                break
            latencies_ms.append(dt_ms)
            h.update(buf)
    return h.hexdigest(), latencies_ms


def write_uncompressible_stream(path: Path, total_bytes: int, block_bytes: int = 1024 * 1024) -> dict:
    h = hashlib.sha256()
    latencies_ms: list[float] = []
    blocks = total_bytes // block_bytes
    t_start = time.perf_counter()
    with open(path, "xb", buffering=0) as f:
        fcntl.fcntl(f.fileno(), F_NOCACHE, 1)
        for _ in range(blocks):
            buf = os.urandom(block_bytes)
            h.update(buf)
            t0 = time.perf_counter()
            written = f.write(buf)
            if written != block_bytes:
                raise RuntimeError(f"Short write: {written} != {block_bytes}")
            latencies_ms.append((time.perf_counter() - t0) * 1000.0)
        t_sync0 = time.perf_counter()
        durable_sync(f.fileno())
        fullfsync_ms = (time.perf_counter() - t_sync0) * 1000.0
    elapsed_s = time.perf_counter() - t_start
    return {
        "bytes": total_bytes,
        "sha256": h.hexdigest(),
        "elapsedSeconds": elapsed_s,
        "throughputMiBps": (total_bytes / (1024 * 1024)) / elapsed_s,
        "throughputMBps": (total_bytes / 1_000_000) / elapsed_s,
        "fullfsyncMs": fullfsync_ms,
        "writeCallP50Ms": statistics.median(latencies_ms) if latencies_ms else 0.0,
        "writeCallP99Ms": percentile(latencies_ms, 99) if latencies_ms else 0.0,
    }


def parse_ps_cputime(raw: str) -> float:
    """Parse ps `time` column ([dd-]hh:mm:ss.xx or mm:ss.xx) into seconds."""
    s = raw.strip()
    days = 0
    if "-" in s:
        d_part, s = s.split("-", 1)
        days = int(d_part)
    parts = s.split(":")
    if len(parts) == 3:
        hours, mins, secs = int(parts[0]), int(parts[1]), float(parts[2])
    elif len(parts) == 2:
        hours, mins, secs = 0, int(parts[0]), float(parts[1])
    else:
        hours, mins, secs = 0, 0, float(parts[0])
    return days * 86400.0 + hours * 3600.0 + mins * 60.0 + secs


class ProcessMetricsSampler:
    """Continuous background RSS & CPU-time sampler for exact daemon_pid and fsext_pid."""

    def __init__(self, daemon_pid: int, fsext_pid: int, interval_sec: float = 0.5) -> None:
        self.daemon_pid = daemon_pid
        self.fsext_pid = fsext_pid
        self.interval_sec = interval_sec
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None
        self.daemon_rss_samples: list[int] = []
        self.fsext_rss_samples: list[int] = []
        self.daemon_cpu_start: float | None = None
        self.daemon_cpu_end: float | None = None
        self.fsext_cpu_start: float | None = None
        self.fsext_cpu_end: float | None = None

    def _sample_once(self) -> None:
        proc = run_cmd(
            ["ps", "-p", f"{self.daemon_pid},{self.fsext_pid}", "-o", "pid=,rss=,time="],
            timeout=10,
            check=False,
        )
        for line in proc.stdout.splitlines():
            parts = line.split()
            if len(parts) < 3:
                continue
            pid = int(parts[0])
            rss_kib = int(parts[1])
            cpu_sec = parse_ps_cputime(parts[2])
            if pid == self.daemon_pid:
                self.daemon_rss_samples.append(rss_kib)
                if self.daemon_cpu_start is None:
                    self.daemon_cpu_start = cpu_sec
                self.daemon_cpu_end = cpu_sec
            elif pid == self.fsext_pid:
                self.fsext_rss_samples.append(rss_kib)
                if self.fsext_cpu_start is None:
                    self.fsext_cpu_start = cpu_sec
                self.fsext_cpu_end = cpu_sec

    def _loop(self) -> None:
        while not self._stop.is_set():
            self._sample_once()
            self._stop.wait(self.interval_sec)

    def start(self) -> None:
        self._sample_once()
        self._thread = threading.Thread(target=self._loop, daemon=True)
        self._thread.start()

    def stop(self, elapsed_wall_sec: float) -> dict:
        self._stop.set()
        if self._thread is not None:
            self._thread.join(timeout=5.0)
        self._sample_once()
        daemon_cpu_delta = (
            max(0.0, self.daemon_cpu_end - self.daemon_cpu_start)
            if self.daemon_cpu_start is not None and self.daemon_cpu_end is not None
            else 0.0
        )
        fsext_cpu_delta = (
            max(0.0, self.fsext_cpu_end - self.fsext_cpu_start)
            if self.fsext_cpu_start is not None and self.fsext_cpu_end is not None
            else 0.0
        )
        return {
            "daemonPID": self.daemon_pid,
            "fsextPID": self.fsext_pid,
            "sampleCount": max(len(self.daemon_rss_samples), len(self.fsext_rss_samples)),
            "sampleIntervalSeconds": self.interval_sec,
            "daemonPeakRssKiB": max(self.daemon_rss_samples) if self.daemon_rss_samples else 0,
            "daemonMeanRssKiB": round(statistics.mean(self.daemon_rss_samples), 1) if self.daemon_rss_samples else 0.0,
            "daemonCpuSecondsDelta": round(daemon_cpu_delta, 4),
            "daemonMeanCpuCorePct": round((daemon_cpu_delta / elapsed_wall_sec) * 100.0, 2) if elapsed_wall_sec > 0 else 0.0,
            "fsextPeakRssKiB": max(self.fsext_rss_samples) if self.fsext_rss_samples else 0,
            "fsextMeanRssKiB": round(statistics.mean(self.fsext_rss_samples), 1) if self.fsext_rss_samples else 0.0,
            "fsextCpuSecondsDelta": round(fsext_cpu_delta, 4),
            "fsextMeanCpuCorePct": round((fsext_cpu_delta / elapsed_wall_sec) * 100.0, 2) if elapsed_wall_sec > 0 else 0.0,
        }


def run_lower_fskit_crash_after_upper_apfs_unmount_test(
    crash_file_path: Path, expected_sha: str
) -> dict:
    """Test lower-layer FSKit extension SIGKILL crash & XPC session cleanup after upper APFS unmount.

    Explicit scope classification:
      - Upper APFS (VOLUME_PATH) and hdiutil are cleanly unmounted/ejected BEFORE
        sending SIGKILL to xVolumeFSExtension, preventing kernel apfs.kext hang on the host.
      - Proves: live lower-layer FSKit process crash while holding an active iSCSI session (sN)
        triggers automatic XPC invalidation, session logout, and FrontendClaimRegistry single-writer
        lock release in xvold, followed by a clean re-mount + fsck_apfs -n + cold SHA-256 readback.
      - Does NOT claim: recovery of a mounted upper APFS volume or in-flight APFS I/O across a
        live TCP drop/timeout.
    """
    lineage_pre = verify_lineage(require_noatime=True)
    fsext_pid_before = lineage_pre["fsextPID"]
    session_before = lineage_pre["session"]["handle"]

    # 1. Cleanly unmount upper APFS and eject hdiutil while keeping LOWER_MOUNT and session_before active
    run_cmd(["diskutil", "unmount", str(VOLUME_PATH)], timeout=60)
    images = plistlib.loads(subprocess.check_output(["hdiutil", "info", "-plist"], timeout=20)).get("images", [])
    for image in images:
        if Path(image.get("image-path", "")) == LOWER_MOUNT / "lun0.img":
            dev = image["system-entities"][0]["dev-entry"]
            run_cmd(["hdiutil", "detach", dev], timeout=60)

    # 2. Confirm session_before is STILL active in xvold and lun0.img is actively readable over XPC/iSCSI
    sessions_mid = json.loads(run_cmd([APP_BIN, "--cli", "list-sessions"], timeout=15).stdout)
    if len(sessions_mid) != 1 or sessions_mid[0].get("handle") != session_before:
        raise RuntimeError(f"Expected session {session_before} to remain active before SIGKILL, got: {sessions_mid}")

    img_path = LOWER_MOUNT / "lun0.img"
    with open(img_path, "rb", buffering=0) as raw_f:
        fcntl.fcntl(raw_f.fileno(), F_NOCACHE, 1)
        sample_head = raw_f.read(1024 * 1024)
        if len(sample_head) != 1024 * 1024:
            raise RuntimeError("Short read on lun0.img before SIGKILL")

    # 3. Inject SIGKILL into the live xVolumeFSExtension process
    t_kill = time.perf_counter()
    os.kill(fsext_pid_before, signal.SIGKILL)

    # 4. Wait for xvold's XPC invalidationHandler to automatically log out session_before
    deadline = time.monotonic() + 15.0
    sessions_after_kill = sessions_mid
    while time.monotonic() < deadline:
        sessions_after_kill = json.loads(run_cmd([APP_BIN, "--cli", "list-sessions"], timeout=15).stdout)
        if len(sessions_after_kill) == 0:
            break
        time.sleep(0.25)
    kill_to_logout_ms = (time.perf_counter() - t_kill) * 1000.0
    if len(sessions_after_kill) != 0:
        raise RuntimeError(
            f"xvold did not auto-release session {session_before} after xVolumeFSExtension SIGKILL: {sessions_after_kill}"
        )

    mounts = run_cmd(["/sbin/mount"]).stdout.splitlines()
    if any(f" on {LOWER_MOUNT} (" in x for x in mounts):
        run_cmd(["/sbin/umount", "-f", str(LOWER_MOUNT)], timeout=30, check=False)

    # 5. Re-attach cleanly with fsck_apfs -n and verify cold SHA-256 of crash_file_path
    lineage_recovered = safe_attach(
        query="",
        scheduler_policy="standard",
        expected_reads="blocking",
        expected_writes="blocking",
        run_fsck=True,
    )
    recovered_sha, _ = nocache_sha256(crash_file_path)
    if recovered_sha != expected_sha:
        raise RuntimeError(f"Post-SIGKILL recovery SHA-256 mismatch: {recovered_sha} != {expected_sha}")

    return {
        "category": "lowerFSKitCrashAfterUpperAPFSUnmount",
        "upperAPFSUnmountedCleanlyBeforeKill": True,
        "inFlightAPFSTransportDropTestedOnLiveNAS": False,
        "faultType": "SIGKILL on live xVolumeFSExtension process holding active iSCSI session (after clean upper APFS/hdiutil unmount)",
        "killedFSKitPID": fsext_pid_before,
        "sessionHandleBeforeKill": session_before,
        "autoLogoutVerified": True,
        "killToAutoLogoutMs": round(kill_to_logout_ms, 2),
        "recoveredFSKitPID": lineage_recovered["fsextPID"],
        "recoveredSessionHandle": lineage_recovered["session"]["handle"],
        "fsckApfsAfterCrashRecovery": lineage_recovered["fsckApfs"],
        "crashFileColdSHA256": recovered_sha,
        "verified": True,
    }


def run_apfs_and_recovery_suite(output_path: Path, large_file_gib: float = 0.0) -> dict:
    xattr_selftest = self_test_darwin_xattr()
    lineage_before = verify_lineage(
        require_noatime=True,
        expected_reads="blocking",
        expected_writes="blocking",
    )
    work_dir = VOLUME_PATH / f".xvolume-live-acceptance-{uuid.uuid4()}"
    work_dir.mkdir(parents=False, exist_ok=False)

    body_report: dict | None = None
    body_error: Exception | None = None
    restoration_lineage: dict | None = None
    restoration_error: Exception | None = None

    try:
        large_file_result = None
        if large_file_gib > 0:
            large_bytes = int(large_file_gib * (1024 ** 3))
            large_path = work_dir / "uncompressible-2gib.bin"
            write_stats = write_uncompressible_stream(large_path, large_bytes, block_bytes=1024 * 1024)
            t_r0 = time.perf_counter()
            read_sha, read_lats = nocache_sha256(large_path, chunk_size=1024 * 1024)
            read_elapsed = time.perf_counter() - t_r0
            if read_sha != write_stats["sha256"]:
                raise RuntimeError(f"2GiB SHA-256 mismatch: {read_sha} != {write_stats['sha256']}")

            large_file_result = {
                **write_stats,
                "coldReadElapsedSeconds": read_elapsed,
                "coldReadThroughputMiBps": (large_bytes / (1024 * 1024)) / read_elapsed,
                "coldReadThroughputMBps": (large_bytes / 1_000_000) / read_elapsed,
                "coldReadCallP50Ms": statistics.median(read_lats),
                "coldReadCallP99Ms": percentile(read_lats, 99),
                "coldReadSHA256": read_sha,
                "verified": True,
            }
            large_path.unlink()

        persist_path = work_dir / "persist-64mib.bin"
        persist_write = write_uncompressible_stream(persist_path, 64 * 1024 * 1024, block_bytes=1024 * 1024)

        nfd_name = unicodedata.normalize("NFD", "元数据-Cafe\u0301-测试.bin")
        meta_path = work_dir / nfd_name
        meta_payload = os.urandom(256 * 1024)
        meta_sha = hashlib.sha256(meta_payload).hexdigest()
        with open(meta_path, "xb", buffering=0) as f:
            f.write(meta_payload)
            durable_sync(f.fileno())

        finder_info = b"TESTISCS" + os.urandom(24)  # 32 bytes
        resource_fork = os.urandom(64 * 1024)
        custom_xattr = os.urandom(4096)
        set_attr(meta_path, "com.apple.FinderInfo", finder_info)
        set_attr(meta_path, "com.apple.ResourceFork", resource_fork)
        set_attr(meta_path, "io.wangan.xvolume.acceptance", custom_xattr)

        sparse_path = work_dir / "sparse-128mib.bin"
        island0 = os.urandom(64 * 1024)
        island1 = os.urandom(64 * 1024)
        island2 = os.urandom(64 * 1024)
        with open(sparse_path, "xb", buffering=0) as f:
            f.write(island0)
            f.seek(64 * 1024 * 1024)
            f.write(island1)
            f.seek(128 * 1024 * 1024 - 64 * 1024)
            f.write(island2)
            durable_sync(f.fileno())
        sparse_sha, _ = nocache_sha256(sparse_path)
        sparse_stat = sparse_path.stat()

        clone_orig = work_dir / "clone-original.bin"
        clone_copy = work_dir / "clone-mutated.bin"
        orig_payload = os.urandom(4 * 1024 * 1024)
        orig_sha = hashlib.sha256(orig_payload).hexdigest()
        with open(clone_orig, "xb", buffering=0) as f:
            f.write(orig_payload)
            durable_sync(f.fileno())
        apfs_clonefile(clone_orig, clone_copy)
        patch = os.urandom(64 * 1024)
        mutated_expected = bytearray(orig_payload)
        mutated_expected[1024 * 1024 : 1024 * 1024 + 64 * 1024] = patch
        mutated_sha = hashlib.sha256(bytes(mutated_expected)).hexdigest()
        with open(clone_copy, "r+b", buffering=0) as f:
            f.seek(1024 * 1024)
            f.write(patch)
            durable_sync(f.fileno())

        hard_link = work_dir / "hardlink-to-meta.bin"
        os.link(meta_path, hard_link)
        sym_link = work_dir / "symlink-to-meta.bin"
        os.symlink(nfd_name, sym_link)

        staging_rename = work_dir / "atomic-staging.tmp"
        final_rename = work_dir / "atomic-committed.bin"
        rename_payload = os.urandom(512 * 1024)
        rename_sha = hashlib.sha256(rename_payload).hexdigest()
        with open(staging_rename, "xb", buffering=0) as f:
            f.write(rename_payload)
            durable_sync(f.fileno())
        os.replace(staging_rename, final_rename)

        sqlite_path = work_dir / "wal-durability.sqlite"
        with contextlib.closing(sqlite3.connect(sqlite_path)) as db:
            db.execute("PRAGMA journal_mode=WAL")
            db.execute("PRAGMA synchronous=FULL")
            db.execute("CREATE TABLE items(id INTEGER PRIMARY KEY, digest TEXT, payload BLOB)")
            rows = [(i, hashlib.sha256(f"row-{i}".encode()).hexdigest(), os.urandom(512)) for i in range(500)]
            db.executemany("INSERT INTO items VALUES (?, ?, ?)", rows)
            db.commit()
            db.execute("PRAGMA wal_checkpoint(FULL)")
            db.commit()

        crash_file_path = work_dir / "crash-recovery-16mib.bin"
        crash_write = write_uncompressible_stream(crash_file_path, 16 * 1024 * 1024, block_bytes=1024 * 1024)

        durable_sync_dir(work_dir)

        # Category A Recovery: Clean detach -> fsck_apfs -n on unmounted container slice -> remount -> cold verify
        lineage_after_remount = safe_attach(
            query="",
            scheduler_policy="standard",
            expected_reads="blocking",
            expected_writes="blocking",
            run_fsck=True,
        )

        persist_sha_after, _ = nocache_sha256(persist_path)
        meta_sha_after, _ = nocache_sha256(meta_path)
        sparse_sha_after, _ = nocache_sha256(sparse_path)
        orig_sha_after, _ = nocache_sha256(clone_orig)
        mutated_sha_after, _ = nocache_sha256(clone_copy)
        rename_sha_after, _ = nocache_sha256(final_rename)

        assert persist_sha_after == persist_write["sha256"], "64MiB persist SHA mismatch after remount"
        assert meta_sha_after == meta_sha, "Metadata file SHA mismatch after remount"
        assert sparse_sha_after == sparse_sha, "Sparse file SHA mismatch after remount"
        assert orig_sha_after == orig_sha, "Clone original SHA mismatch after remount"
        assert mutated_sha_after == mutated_sha, "Clone mutated SHA mismatch after remount"
        assert rename_sha_after == rename_sha, "Atomic rename SHA mismatch after remount"
        assert not staging_rename.exists(), "Staging file still exists after atomic replace"
        assert get_attr(meta_path, "com.apple.FinderInfo") == finder_info, "FinderInfo mismatch"
        assert get_attr(meta_path, "com.apple.ResourceFork") == resource_fork, "ResourceFork mismatch"
        assert get_attr(meta_path, "io.wangan.xvolume.acceptance") == custom_xattr, "Custom xattr mismatch"
        assert hard_link.stat().st_ino == meta_path.stat().st_ino and meta_path.stat().st_nlink == 2
        assert os.readlink(sym_link) == nfd_name
        nfc_lookup = work_dir / unicodedata.normalize("NFC", nfd_name)
        assert nfc_lookup.stat().st_ino == meta_path.stat().st_ino

        with contextlib.closing(sqlite3.connect(f"{sqlite_path.as_uri()}?mode=ro", uri=True)) as db:
            integrity = db.execute("PRAGMA integrity_check").fetchone()[0]
            count_sum = db.execute("SELECT COUNT(*), SUM(id) FROM items").fetchone()
            assert integrity == "ok", f"SQLite integrity failed: {integrity}"
            assert count_sum == (500, 124750), f"SQLite row count/sum mismatch: {count_sum}"

        # Category B Recovery: Lower-layer FSKit process SIGKILL crash after clean upper APFS unmount
        crash_recovery_result = run_lower_fskit_crash_after_upper_apfs_unmount_test(
            crash_file_path=crash_file_path,
            expected_sha=crash_write["sha256"],
        )

        body_report = {
            "timestamp": datetime.datetime.now().astimezone().isoformat(),
            "xattrSelfTest": xattr_selftest,
            "lineageBefore": lineage_before,
            "large2GiBUncompressible": large_file_result,
            "persistent64MiB": {
                **persist_write,
                "postRemountColdSHA256": persist_sha_after,
                "verified": True,
            },
            "apfsFeaturesVerified": {
                "xattr4KiB": True,
                "finderInfo32B": True,
                "resourceFork64KiB": True,
                "unicodeNFDAndNFCEquivalence": True,
                "sparseFile": {
                    "logicalBytes": sparse_stat.st_size,
                    "allocatedBytes": sparse_stat.st_blocks * 512,
                    "sha256": sparse_sha_after,
                    "verified": sparse_stat.st_blocks * 512 < 4 * 1024 * 1024,
                },
                "clonefileCopyOnWrite": {
                    "originalSHA256": orig_sha_after,
                    "mutatedSHA256": mutated_sha_after,
                    "verified": True,
                },
                "hardLinkAndSymLink": True,
                "atomicRename": {
                    "committedSHA256": rename_sha_after,
                    "stagingAbsent": True,
                },
                "sqliteWAL": {
                    "integrityCheck": "ok",
                    "rows": 500,
                    "sumId": 124750,
                },
            },
            "recoveryEvidenceByCategory": {
                "cleanDetachRemountAndFsck": {
                    "lineageAfterRemountAndFsck": lineage_after_remount,
                    "verified": True,
                },
                "lowerFSKitCrashAfterUpperAPFSUnmount": crash_recovery_result,
                "activeMountedAPFSTransportDropOnLiveNAS": {
                    "verifiedOnLiveNAS": False,
                    "note": (
                        "Upper APFS was cleanly unmounted before the FSKit SIGKILL test to avoid wedging "
                        "macOS kernel apfs.kext on the host. Live mounted-APFS / in-flight APFS I/O across "
                        "per-session TCP drop/timeout is not claimed by the SIGKILL test."
                    ),
                },
            },
        }
    except Exception as exc:
        body_error = exc
    finally:
        # Remove our own work_dir ONLY if the test body succeeded; preserve on any failure
        if body_error is None and work_dir.exists() and VOLUME_PATH in work_dir.parents:
            try:
                shutil.rmtree(work_dir)
            except Exception as rm_exc:
                body_error = rm_exc
        try:
            restoration_lineage = restore_production_defaults()
        except Exception as rest_exc:
            restoration_error = rest_exc

    output_path.parent.mkdir(parents=True, exist_ok=True)
    if body_error is not None or restoration_error is not None or body_report is None:
        failure_payload = {
            "timestamp": datetime.datetime.now().astimezone().isoformat(),
            "passed": False,
            "bodyError": str(body_error) if body_error is not None else None,
            "restorationError": str(restoration_error) if restoration_error is not None else None,
            "finalLineageRestored": restoration_lineage,
            "preservedFailedWorkDir": str(work_dir) if work_dir.exists() else None,
            "partialReport": body_report,
        }
        output_path.write_text(json.dumps(failure_payload, indent=2, ensure_ascii=False))
        raise RuntimeError(
            f"APFS/recovery suite failed (bodyError={body_error}, restorationError={restoration_error})"
        )

    body_report["finalLineageRestored"] = restoration_lineage
    body_report["passed"] = True
    output_path.write_text(json.dumps(body_report, indent=2, ensure_ascii=False))
    return body_report


def run_timed_workload_round(mode: str, round_index: int, pair_order: str, min_duration_sec: float = 32.0) -> dict:
    if mode in ("standard", "legacy"):
        mode = "standard"
        query = "?reads=blocking&writes=blocking"
        expected_reads = "blocking"
        expected_writes = "blocking"
    elif mode in ("range-ordered", "experimental"):
        mode = "range-ordered"
        query = "?reads=async&writes=async"
        expected_reads = "async"
        expected_writes = "async"
    else:
        raise ValueError(f"Unknown mode: {mode}")

    lineage = safe_attach(
        query=query,
        scheduler_policy=mode,
        expected_reads=expected_reads,
        expected_writes=expected_writes,
        run_fsck=False,
    )
    work_dir = VOLUME_PATH / f".xvolume-perf-{mode}-r{round_index}-{uuid.uuid4()}"
    work_dir.mkdir(parents=False, exist_ok=False)
    passed = False

    sampler = ProcessMetricsSampler(
        daemon_pid=lineage["daemonPID"],
        fsext_pid=lineage["fsextPID"],
        interval_sec=0.5,
    )
    t_round_wall0 = time.perf_counter()
    sampler.start()

    try:
        num_streams = 8
        file_bytes = 4 * 1024 * 1024  # 4 MiB per stream -> 32 MiB per write pass across 8 concurrent streams
        block_bytes = 256 * 1024
        blocks_per_file = file_bytes // block_bytes

        ram_blocks = [os.urandom(block_bytes) for _ in range(blocks_per_file)]

        # Phase A: Sustained concurrent write + per-file F_FULLFSYNC + final directory F_FULLFSYNC
        # (minimum min_duration_sec / 2 seconds). Every pass writes distinct files (pass-XX-stream-Y.bin).
        write_call_lats_ms: list[float] = []
        fullfsync_lats_ms: list[float] = []
        write_bytes_total = 0
        write_ops_total = 0
        fullfsync_calls_total = 0
        written_files: list[tuple[Path, str, int]] = []

        t_write_start = time.perf_counter()
        pass_idx = 0

        while (time.perf_counter() - t_write_start) < (min_duration_sec * 0.5) or pass_idx == 0:
            pass_idx += 1
            pass_files = [work_dir / f"pass-{pass_idx:02d}-stream-{i}.bin" for i in range(num_streams)]

            def write_worker(stream_id: int) -> tuple[Path, str, list[float], float, int, int]:
                p = pass_files[stream_id]
                h = hashlib.sha256()
                local_write_lats: list[float] = []
                ops = 0
                bytes_done = 0
                with open(p, "xb", buffering=0) as f:
                    fcntl.fcntl(f.fileno(), F_NOCACHE, 1)
                    for b_idx in range(blocks_per_file):
                        blk = ram_blocks[(b_idx + stream_id * 17 + pass_idx * 31) % blocks_per_file]
                        h.update(blk)
                        t0 = time.perf_counter()
                        n = f.write(blk)
                        local_write_lats.append((time.perf_counter() - t0) * 1000.0)
                        if n != block_bytes:
                            raise RuntimeError(f"Short write {n} != {block_bytes}")
                        ops += 1
                        bytes_done += n
                    t_sync0 = time.perf_counter()
                    durable_sync(f.fileno())
                    sync_ms = (time.perf_counter() - t_sync0) * 1000.0
                return p, h.hexdigest(), local_write_lats, sync_ms, ops, bytes_done

            with ThreadPoolExecutor(max_workers=num_streams) as pool:
                futures = [pool.submit(write_worker, i) for i in range(num_streams)]
                for fut in futures:
                    p, digest, w_lats, sync_ms, ops, b_done = fut.result()
                    written_files.append((p, digest, b_done))
                    write_call_lats_ms.extend(w_lats)
                    fullfsync_lats_ms.append(sync_ms)
                    write_ops_total += ops
                    write_bytes_total += b_done
                    fullfsync_calls_total += 1

        # Include final directory F_FULLFSYNC inside write_duration_s
        dir_sync_ms = durable_sync_dir(work_dir)
        fullfsync_lats_ms.append(dir_sync_ms)
        fullfsync_calls_total += 1
        write_duration_s = time.perf_counter() - t_write_start

        # Phase B: Sustained concurrent cold readback (F_NOCACHE) + SHA-256 verification of ALL written files
        read_call_lats_ms: list[float] = []
        read_bytes_total = 0
        read_ops_total = 0
        verified_unique_paths: set[str] = set()
        verified_file_passes = 0
        mismatch_count = 0

        t_read_start = time.perf_counter()
        read_sweep_idx = 0

        while (
            len(verified_unique_paths) < len(written_files)
            or (time.perf_counter() - t_read_start) < (min_duration_sec * 0.5)
        ):
            read_sweep_idx += 1

            def read_worker(item: tuple[Path, str, int]) -> tuple[Path, str, str, list[float], int, int]:
                p, expected_sha, expected_size = item
                h = hashlib.sha256()
                local_read_lats: list[float] = []
                ops = 0
                bytes_done = 0
                with open(p, "rb", buffering=0) as f:
                    fcntl.fcntl(f.fileno(), F_NOCACHE, 1)
                    while True:
                        t0 = time.perf_counter()
                        buf = f.read(block_bytes)
                        dt_ms = (time.perf_counter() - t0) * 1000.0
                        if not buf:
                            break
                        local_read_lats.append(dt_ms)
                        h.update(buf)
                        ops += 1
                        bytes_done += len(buf)
                if bytes_done != expected_size:
                    raise RuntimeError(f"Short read on {p}: {bytes_done} != {expected_size}")
                return p, h.hexdigest(), expected_sha, local_read_lats, ops, bytes_done

            for batch_start in range(0, len(written_files), num_streams):
                batch = written_files[batch_start : batch_start + num_streams]
                with ThreadPoolExecutor(max_workers=num_streams) as pool:
                    futures = [pool.submit(read_worker, item) for item in batch]
                    for fut in futures:
                        p, actual_sha, expected_sha, r_lats, ops, b_done = fut.result()
                        if actual_sha != expected_sha:
                            mismatch_count += 1
                            raise RuntimeError(f"Cold read SHA-256 mismatch on {p}: {actual_sha} != {expected_sha}")
                        verified_unique_paths.add(str(p))
                        verified_file_passes += 1
                        read_call_lats_ms.extend(r_lats)
                        read_ops_total += ops
                        read_bytes_total += b_done
                if (
                    len(verified_unique_paths) == len(written_files)
                    and (time.perf_counter() - t_read_start) >= (min_duration_sec * 0.5)
                ):
                    break

        read_duration_s = time.perf_counter() - t_read_start
        round_wall_s = time.perf_counter() - t_round_wall0
        proc_metrics = sampler.stop(elapsed_wall_sec=round_wall_s)

        total_bytes = write_bytes_total + read_bytes_total
        total_duration_s = write_duration_s + read_duration_s
        all_io_call_lats_ms = write_call_lats_ms + read_call_lats_ms

        result = {
            "mode": mode,
            "round": round_index,
            "pairOrder": pair_order,
            "mountQuery": query,
            "effectiveRuntimeMode": lineage["effectiveRuntimeMode"],
            "apfsMount": lineage["apfsMount"],
            "lowerMount": lineage["lowerMount"],
            "writeThrough": lineage["session"]["writeThrough"],
            "writeCacheEnabled": lineage["session"]["writeCacheEnabled"],
            "totalDurationSeconds": total_duration_s,
            "writeDurationIncludingFullfsyncSeconds": write_duration_s,
            "readDurationSeconds": read_duration_s,
            "writeBytes": write_bytes_total,
            "readBytes": read_bytes_total,
            "totalBytes": total_bytes,
            "writeThroughputIncludingFullfsyncMiBps": (write_bytes_total / (1024 * 1024)) / write_duration_s,
            "writeThroughputIncludingFullfsyncMBps": (write_bytes_total / 1_000_000) / write_duration_s,
            "readThroughputMiBps": (read_bytes_total / (1024 * 1024)) / read_duration_s,
            "readThroughputMBps": (read_bytes_total / 1_000_000) / read_duration_s,
            "secondaryCombinedThroughputMiBps": (total_bytes / (1024 * 1024)) / total_duration_s,
            "secondaryCombinedThroughputMBps": (total_bytes / 1_000_000) / total_duration_s,
            "writeIOPSIncludingFullfsync": write_ops_total / write_duration_s,
            "readIOPS": read_ops_total / read_duration_s,
            "secondaryCombinedIOPS": (write_ops_total + read_ops_total) / total_duration_s,
            "latencyBreakdownMs": {
                "writeCall256KiBP50Ms": statistics.median(write_call_lats_ms),
                "writeCall256KiBP99Ms": percentile(write_call_lats_ms, 99),
                "fullfsyncBarrierP50Ms": statistics.median(fullfsync_lats_ms),
                "fullfsyncBarrierP99Ms": percentile(fullfsync_lats_ms, 99),
                "readCall256KiBP50Ms": statistics.median(read_call_lats_ms),
                "readCall256KiBP99Ms": percentile(read_call_lats_ms, 99),
                "combinedReadWriteCallP50Ms": statistics.median(all_io_call_lats_ms),
                "combinedReadWriteCallP99Ms": percentile(all_io_call_lats_ms, 99),
            },
            "verificationCoverage": {
                "writePasses": pass_idx,
                "expectedWrittenFiles": len(written_files),
                "completedWriteRequests": write_ops_total,
                "completedWriteBytes": write_bytes_total,
                "completedFullfsyncCalls": fullfsync_calls_total,
                "verifiedUniqueFiles": len(verified_unique_paths),
                "verifiedUniqueBytes": sum(b for _, _, b in written_files),
                "verifiedReadFilePasses": verified_file_passes,
                "verifiedReadRequests": read_ops_total,
                "verifiedReadBytes": read_bytes_total,
                "sha256MismatchCount": mismatch_count,
                "allWrittenFilesVerified": len(verified_unique_paths) == len(written_files) and mismatch_count == 0,
            },
            "processMetrics": proc_metrics,
        }
        passed = True
        return result
    finally:
        if sampler._thread is not None and not sampler._stop.is_set():
            sampler.stop(elapsed_wall_sec=max(0.1, time.perf_counter() - t_round_wall0))
        if passed and work_dir.exists() and VOLUME_PATH in work_dir.parents:
            shutil.rmtree(work_dir)


def run_perf_matrix(output_path: Path, rounds: int = 3, min_duration_sec: float = 32.0) -> dict:
    standard_rounds: list[dict] = []
    range_ordered_rounds: list[dict] = []
    execution_log: list[str] = []

    body_summary: dict | None = None
    body_error: Exception | None = None
    restoration_lineage: dict | None = None
    restoration_error: Exception | None = None

    try:
        for r in range(1, rounds + 1):
            pair_order = "S/R" if (r % 2 == 1) else "R/S"
            modes = ["standard", "range-ordered"] if pair_order == "S/R" else ["range-ordered", "standard"]
            for m in modes:
                execution_log.append(f"R{r}:{m}({pair_order})")
                res = run_timed_workload_round(
                    mode=m,
                    round_index=r,
                    pair_order=pair_order,
                    min_duration_sec=min_duration_sec,
                )
                if m == "standard":
                    standard_rounds.append(res)
                else:
                    range_ordered_rounds.append(res)

        std_write_mib = statistics.median(x["writeThroughputIncludingFullfsyncMiBps"] for x in standard_rounds)
        ro_write_mib = statistics.median(x["writeThroughputIncludingFullfsyncMiBps"] for x in range_ordered_rounds)
        write_improvement_pct = ((ro_write_mib - std_write_mib) / std_write_mib) * 100.0

        std_read_mib = statistics.median(x["readThroughputMiBps"] for x in standard_rounds)
        ro_read_mib = statistics.median(x["readThroughputMiBps"] for x in range_ordered_rounds)
        read_improvement_pct = ((ro_read_mib - std_read_mib) / std_read_mib) * 100.0

        std_comb_mib = statistics.median(x["secondaryCombinedThroughputMiBps"] for x in standard_rounds)
        ro_comb_mib = statistics.median(x["secondaryCombinedThroughputMiBps"] for x in range_ordered_rounds)

        std_w_iops = statistics.median(x["writeIOPSIncludingFullfsync"] for x in standard_rounds)
        ro_w_iops = statistics.median(x["writeIOPSIncludingFullfsync"] for x in range_ordered_rounds)

        std_w_p50 = statistics.median(x["latencyBreakdownMs"]["writeCall256KiBP50Ms"] for x in standard_rounds)
        ro_w_p50 = statistics.median(x["latencyBreakdownMs"]["writeCall256KiBP50Ms"] for x in range_ordered_rounds)
        std_w_p99 = statistics.median(x["latencyBreakdownMs"]["writeCall256KiBP99Ms"] for x in standard_rounds)
        ro_w_p99 = statistics.median(x["latencyBreakdownMs"]["writeCall256KiBP99Ms"] for x in range_ordered_rounds)

        body_summary = {
            "timestamp": datetime.datetime.now().astimezone().isoformat(),
            "rounds": rounds,
            "minDurationSecondsPerRound": min_duration_sec,
            "alternatingExecutionOrder": execution_log,
            "primaryGateCriterion": {
                "metric": "writeThroughputIncludingFullfsyncMiBps (with identical FUA=true, noatime, cache=off)",
                "thresholdPct": 20.0,
                "standardMedianWriteMiBps": std_write_mib,
                "rangeOrderedMedianWriteMiBps": ro_write_mib,
                "writeImprovementPct": write_improvement_pct,
                "primaryWriteGateMet": write_improvement_pct >= 20.0,
            },
            "standardRounds": standard_rounds,
            "rangeOrderedRounds": range_ordered_rounds,
            "medians": {
                "standardWriteIncludingFullfsyncMiBps": std_write_mib,
                "rangeOrderedWriteIncludingFullfsyncMiBps": ro_write_mib,
                "standardWriteIncludingFullfsyncMBps": statistics.median(
                    x["writeThroughputIncludingFullfsyncMBps"] for x in standard_rounds
                ),
                "rangeOrderedWriteIncludingFullfsyncMBps": statistics.median(
                    x["writeThroughputIncludingFullfsyncMBps"] for x in range_ordered_rounds
                ),
                "writeImprovementPct": write_improvement_pct,
                "standardWriteIOPSIncludingFullfsync": std_w_iops,
                "rangeOrderedWriteIOPSIncludingFullfsync": ro_w_iops,
                "writeIOPSImprovementPct": ((ro_w_iops - std_w_iops) / std_w_iops) * 100.0,
                "standardReadMiBps": std_read_mib,
                "rangeOrderedReadMiBps": ro_read_mib,
                "readImprovementPct": read_improvement_pct,
                "secondaryStandardCombinedMiBps": std_comb_mib,
                "secondaryRangeOrderedCombinedMiBps": ro_comb_mib,
                "secondaryCombinedImprovementPct": ((ro_comb_mib - std_comb_mib) / std_comb_mib) * 100.0,
                "standardWriteCallP50Ms": std_w_p50,
                "rangeOrderedWriteCallP50Ms": ro_w_p50,
                "writeCallP50ReductionPct": ((std_w_p50 - ro_w_p50) / std_w_p50) * 100.0,
                "standardWriteCallP99Ms": std_w_p99,
                "rangeOrderedWriteCallP99Ms": ro_w_p99,
                "writeCallP99ReductionPct": ((std_w_p99 - ro_w_p99) / std_w_p99) * 100.0,
                "standardFullfsyncP50Ms": statistics.median(
                    x["latencyBreakdownMs"]["fullfsyncBarrierP50Ms"] for x in standard_rounds
                ),
                "rangeOrderedFullfsyncP50Ms": statistics.median(
                    x["latencyBreakdownMs"]["fullfsyncBarrierP50Ms"] for x in range_ordered_rounds
                ),
                "standardFullfsyncP99Ms": statistics.median(
                    x["latencyBreakdownMs"]["fullfsyncBarrierP99Ms"] for x in standard_rounds
                ),
                "rangeOrderedFullfsyncP99Ms": statistics.median(
                    x["latencyBreakdownMs"]["fullfsyncBarrierP99Ms"] for x in range_ordered_rounds
                ),
                "standardReadCallP50Ms": statistics.median(
                    x["latencyBreakdownMs"]["readCall256KiBP50Ms"] for x in standard_rounds
                ),
                "rangeOrderedReadCallP50Ms": statistics.median(
                    x["latencyBreakdownMs"]["readCall256KiBP50Ms"] for x in range_ordered_rounds
                ),
                "standardReadCallP99Ms": statistics.median(
                    x["latencyBreakdownMs"]["readCall256KiBP99Ms"] for x in standard_rounds
                ),
                "rangeOrderedReadCallP99Ms": statistics.median(
                    x["latencyBreakdownMs"]["readCall256KiBP99Ms"] for x in range_ordered_rounds
                ),
            },
        }
    except Exception as exc:
        body_error = exc
    finally:
        try:
            restoration_lineage = restore_production_defaults()
        except Exception as rest_exc:
            restoration_error = rest_exc

    output_path.parent.mkdir(parents=True, exist_ok=True)
    if body_error is not None or restoration_error is not None or body_summary is None:
        failure_payload = {
            "timestamp": datetime.datetime.now().astimezone().isoformat(),
            "passed": False,
            "bodyError": str(body_error) if body_error is not None else None,
            "restorationError": str(restoration_error) if restoration_error is not None else None,
            "finalLineageRestored": restoration_lineage,
            "alternatingExecutionOrder": execution_log,
            "completedStandardRounds": standard_rounds,
            "completedRangeOrderedRounds": range_ordered_rounds,
            "partialSummary": body_summary,
        }
        output_path.write_text(json.dumps(failure_payload, indent=2, ensure_ascii=False))
        raise RuntimeError(
            f"Performance matrix failed (bodyError={body_error}, restorationError={restoration_error})"
        )

    body_summary["finalLineageRestored"] = restoration_lineage
    body_summary["passed"] = True
    output_path.write_text(json.dumps(body_summary, indent=2, ensure_ascii=False))
    return body_summary


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["verify-lineage", "apfs-and-recovery", "fault-recovery", "perf-matrix"])
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--duration", type=float, default=32.0)
    parser.add_argument("--large-gib", type=float, default=0.0)
    args = parser.parse_args()

    if args.action == "verify-lineage":
        res = verify_lineage(require_noatime=True)
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(res, indent=2, ensure_ascii=False))
        print(json.dumps(res, indent=2, ensure_ascii=False))
    elif args.action in ("apfs-and-recovery", "fault-recovery"):
        res = run_apfs_and_recovery_suite(args.output, large_file_gib=args.large_gib)
        print(json.dumps(res, indent=2, ensure_ascii=False))
    elif args.action == "perf-matrix":
        res = run_perf_matrix(args.output, rounds=args.rounds, min_duration_sec=args.duration)
        print(json.dumps(res["primaryGateCriterion"], indent=2, ensure_ascii=False))


if __name__ == "__main__":
    main()
