#!/usr/bin/env bash
# Stage and code-sign "xVolume.app" for FSKit or
# DriverKit (App-like Daemon Bundle + embedded arm64e DriverKit Dext) using
# external provisioning profiles and an existing signing identity.
#
# Obeys Apple TN3125 ("Inside Code Signing: Provisioning Profiles") and
# "Signing a daemon with a restricted entitlement":
#   - Never modifies keychains, certificate trust, ACLs, or search lists.
#   - Never self-asserts restricted entitlements without a matching, non-expired
#     provisioning profile authorizing the exact App ID and entitlement.
#   - Never allows `com.apple.developer.driverkit.allow-any-userclient-access`
#     or substitutes iPadOS `com.apple.developer.driverkit.communicates-with-drivers`.
#   - Only stamps `XVolumeAppleDevelopmentCertificateSHA1` when explicitly
#     opted in via `--apple-dev-pin-sha1 <40-hex-SHA1>`.
#
# Usage:
#   scripts/stage-and-sign-app.sh \
#     --backend <fskit|driverkit> \
#     --team-id <TEAM_ID> \
#     --signing-identity <SHA1-or-name> \
#     --output-dir <dir> \
#     [--profiles-dir <dir>] \
#     [--app-profile <path>] \
#     [--fskit-profile <path>] \
#     [--dext-profile <path>] \
#     [--daemon-profile <path>] \
#     [--apple-dev-pin-sha1 <40-hex-SHA1>] \
#     [--source-app <path>] \
#     [--source-dext <path>]

set -euo pipefail

cd "$(dirname "$0")/.."
REPO="$PWD"

BACKEND="fskit"
DRIVERKIT_AUTH="production"
ALLOW_27_2_DATABUFFER=0
TEAM_ID=""
SIGNING_IDENTITY=""
OUT_DIR=""
PROFILES_DIR=""
APP_PROFILE=""
FSKIT_PROFILE=""
DEXT_PROFILE=""
DAEMON_PROFILE=""
APPLE_DEV_PIN_SHA1=""
SOURCE_APP=""
SOURCE_DEXT=""

while [ $# -gt 0 ]; do
    case "$1" in
        --backend)
            BACKEND=$(printf '%s' "${2:?--backend requires fskit or driverkit}" | tr '[:upper:]' '[:lower:]')
            shift 2
            ;;
        --fskit)
            BACKEND="fskit"
            shift
            ;;
        --driverkit)
            BACKEND="driverkit"
            shift
            ;;
        --driverkit-auth)
            DRIVERKIT_AUTH=$(printf '%s' "${2:?--driverkit-auth requires production or team-pinned}" | tr '[:upper:]' '[:lower:]')
            shift 2
            ;;
        --driverkit-team-pinned)
            BACKEND="driverkit"
            DRIVERKIT_AUTH="team-pinned"
            shift
            ;;
        --allow-27-2-databuffer)
            ALLOW_27_2_DATABUFFER=1
            shift
            ;;
        --team-id)
            TEAM_ID="${2:?--team-id requires a 10-char Team ID}"
            shift 2
            ;;
        --signing-identity)
            SIGNING_IDENTITY="${2:?--signing-identity requires a certificate SHA-1 or common name}"
            shift 2
            ;;
        --output-dir)
            OUT_DIR="${2:?--output-dir requires a path}"
            shift 2
            ;;
        --profiles-dir)
            PROFILES_DIR="${2:?--profiles-dir requires a directory path}"
            shift 2
            ;;
        --app-profile)
            APP_PROFILE="${2:?--app-profile requires a file path}"
            shift 2
            ;;
        --fskit-profile)
            FSKIT_PROFILE="${2:?--fskit-profile requires a file path}"
            shift 2
            ;;
        --dext-profile)
            DEXT_PROFILE="${2:?--dext-profile requires a file path}"
            shift 2
            ;;
        --daemon-profile)
            DAEMON_PROFILE="${2:?--daemon-profile requires a file path}"
            shift 2
            ;;
        --apple-dev-pin-sha1)
            APPLE_DEV_PIN_SHA1=$(printf '%s' "${2:?--apple-dev-pin-sha1 requires a 40-hex SHA-1}" | tr '[:upper:]' '[:lower:]')
            shift 2
            ;;
        --source-app)
            SOURCE_APP="${2:?--source-app requires a path to an .app bundle}"
            shift 2
            ;;
        --source-dext)
            SOURCE_DEXT="${2:?--source-dext requires a path to a .dext bundle}"
            shift 2
            ;;
        *)
            echo "ERROR: Unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

die() {
    echo "ERROR: $*" >&2
    exit 1
}

case "$BACKEND" in
    fskit) BACKEND="fskit" ;;
    driverkit) BACKEND="driverkit" ;;
    *) die "--backend must be 'fskit' or 'driverkit' (got '$BACKEND')" ;;
esac

case "$DRIVERKIT_AUTH" in
    production|team-pinned) ;;
    *) die "--driverkit-auth must be 'production' or 'team-pinned' (got '$DRIVERKIT_AUTH')" ;;
esac

[ -n "$TEAM_ID" ] || die "--team-id is required"
[ -n "$SIGNING_IDENTITY" ] || die "--signing-identity is required"
[ -n "$OUT_DIR" ] || die "--output-dir is required"

if [[ ! "$TEAM_ID" =~ ^[A-Z0-9]{10}$ ]]; then
    die "Invalid Team ID: '$TEAM_ID'"
fi

if [ -n "$APPLE_DEV_PIN_SHA1" ] && [[ ! "$APPLE_DEV_PIN_SHA1" =~ ^[0-9a-f]{40}$ ]]; then
    die "--apple-dev-pin-sha1 must be a 40-character hexadecimal SHA-1 digest (got '$APPLE_DEV_PIN_SHA1')"
fi

if [ "$DRIVERKIT_AUTH" = "team-pinned" ]; then
    [ "$BACKEND" = "driverkit" ] || die "--driverkit-auth team-pinned requires --backend driverkit"
    [ -n "$APPLE_DEV_PIN_SHA1" ] || die "--driverkit-auth team-pinned requires --apple-dev-pin-sha1 <40-hex-SHA1>"
elif [ "$ALLOW_27_2_DATABUFFER" -eq 1 ]; then
    die "--allow-27-2-databuffer is only allowed with --driverkit-auth team-pinned (never production)"
fi

VERSION=$(awk '/MARKETING_VERSION:/ {gsub(/"/,"",$2); print $2; exit}' apps/project.yml)
BUILD_NUM=$(awk '/CURRENT_PROJECT_VERSION:/ {gsub(/"/,"",$2); print $2; exit}' apps/project.yml)
APP_NAME="xVolume"
STAGED_APP="$OUT_DIR/$APP_NAME.app"
DAEMON_APP_REL="Contents/Helpers/io.wangan.xvolume.daemon.app"
DEXT_REL="Contents/Library/SystemExtensions/io.wangan.xvolume.dext.dext"
PY_BIN="${PYTHON3_BIN:-/usr/bin/python3}"
LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

# 1. Pre-flight validation BEFORE any mkdir, rm, or cp:
#    - Canonicalize paths and reject system install dirs (/Applications, ~/Applications, etc.),
#      canonical acceptance dirs (build/personal-signed), and any overlap between
#      --output-dir / STAGED_APP and --source-app or --source-dext.
#    - Validate all provisioning profiles up front so a missing/unentitled profile
#      fails immediately without creating directories or touching existing outputs.
XVOLUME_SIGNING_IDENTITY="$SIGNING_IDENTITY" "$PY_BIN" - \
    "$REPO" \
    "$BACKEND" \
    "$DRIVERKIT_AUTH" \
    "$TEAM_ID" \
    "$OUT_DIR" \
    "$STAGED_APP" \
    "$SOURCE_APP" \
    "$SOURCE_DEXT" \
    "$PROFILES_DIR" \
    "$APP_PROFILE" \
    "$FSKIT_PROFILE" \
    "$DEXT_PROFILE" \
    "$DAEMON_PROFILE" \
    "$APPLE_DEV_PIN_SHA1" <<'PY'
from __future__ import annotations
import datetime
import glob
import hashlib
import json
import os
import plistlib
import subprocess
import sys
from typing import Dict, Optional, Tuple

(
    repo_root,
    backend,
    driverkit_auth,
    team_id,
    out_dir_arg,
    staged_app_arg,
    source_app_arg,
    source_dext_arg,
    profiles_dir,
    app_prof_arg,
    fskit_prof_arg,
    dext_prof_arg,
    daemon_prof_arg,
    apple_dev_pin_sha1,
) = sys.argv[1:15]
is_team_pinned = (backend == "driverkit" and driverkit_auth == "team-pinned")

APP_ID = "io.wangan.xvolume"
FSKIT_ID = "io.wangan.xvolume.fsext"
DEXT_ID = "io.wangan.xvolume.dext"
DAEMON_ID = "io.wangan.xvolume.daemon"

def die(msg: str) -> None:
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(1)

F_GETPATH = 50  # macOS <sys/fcntl.h> F_GETPATH

def resolve_existing_realpath(p: str) -> str:
    real = os.path.realpath(p)
    try:
        import fcntl
        fd = os.open(real, os.O_RDONLY)
        try:
            buf = fcntl.fcntl(fd, F_GETPATH, b"\x00" * 4096)
            resolved = buf.split(b"\x00", 1)[0].decode("utf-8", errors="surrogateescape")
            if resolved:
                real = resolved
        finally:
            os.close(fd)
    except Exception:
        pass
    return real

def canonical_path(p: str) -> str:
    abs_p = os.path.abspath(p)
    tail_parts = []
    cur = abs_p
    while not os.path.exists(cur):
        parent, name = os.path.split(cur)
        if parent == cur:
            break
        if name:
            tail_parts.append(name)
        cur = parent
    base_real = resolve_existing_realpath(cur) if os.path.exists(cur) else os.path.realpath(cur)
    if tail_parts:
        full = os.path.join(base_real, *reversed(tail_parts))
    else:
        full = base_real
    low = full.casefold()
    firmlink_prefix = "/system/volumes/data/applications"
    if low == firmlink_prefix:
        full = "/Applications"
    elif low.startswith(firmlink_prefix + "/"):
        full = "/Applications/" + full[len(firmlink_prefix) + 1 :]
    return full.rstrip("/") or "/"

def canonical_key(p: str) -> str:
    return canonical_path(p).casefold()

def same_or_within(candidate: str, root: str) -> bool:
    if os.path.exists(candidate) and os.path.exists(root):
        try:
            if os.path.samefile(candidate, root):
                return True
        except Exception:
            pass
    ck = canonical_key(candidate)
    rk = canonical_key(root)
    if rk == "/":
        return True
    return ck == rk or ck.startswith(rk + "/")

def paths_overlap(a: str, b: str) -> bool:
    return same_or_within(a, b) or same_or_within(b, a)

repo_real = canonical_path(repo_root)
out_real = canonical_path(out_dir_arg)
staged_real = canonical_path(staged_app_arg)
home_real = canonical_path(os.path.expanduser("~"))

# Reject system install locations, user Applications, repo root, and canonical personal-signed dir
exact_forbidden = [
    "/",
    "/Applications",
    "/System",
    "/Library",
    "/Users",
    "/usr",
    "/bin",
    "/sbin",
    "/var",
    "/private",
    home_real,
    repo_real,
]
prefix_forbidden = [
    "/Applications",
    "/System",
    "/Library",
    os.path.join(home_real, "Applications"),
    os.path.join(repo_real, "build/personal-signed"),
    os.path.join(repo_real, ".git"),
    os.path.join(repo_real, "Sources"),
    os.path.join(repo_real, "Tests"),
    os.path.join(repo_real, "apps"),
    os.path.join(repo_real, "scripts"),
    os.path.join(repo_real, "docs"),
]

for candidate_label, candidate_raw, candidate_path in [
    ("--output-dir", out_dir_arg, out_real),
    ("staged app", staged_app_arg, staged_real),
]:
    ck = canonical_key(candidate_raw)
    for forb in exact_forbidden:
        if (os.path.exists(candidate_raw) and os.path.exists(forb) and os.path.samefile(candidate_raw, forb)) or ck == canonical_key(forb):
            die(
                f"Refusing {candidate_label} '{out_dir_arg}' (resolves to protected path '{candidate_path}'); "
                f"stage-and-sign-app.sh is staging-only"
            )
    for pref in prefix_forbidden:
        cpref = canonical_path(pref)
        if same_or_within(candidate_raw, cpref):
            die(
                f"Refusing {candidate_label} '{out_dir_arg}' inside protected/canonical directory '{cpref}'; "
                f"stage-and-sign-app.sh is staging-only and must never touch installed or canonical acceptance bundles"
            )

if source_app_arg:
    if not os.path.isdir(source_app_arg):
        die(f"--source-app does not exist or is not a directory: {source_app_arg}")
    src_app_real = canonical_path(source_app_arg)
    if not os.path.isfile(os.path.join(src_app_real, "Contents/Info.plist")):
        die(f"--source-app is missing Contents/Info.plist: {source_app_arg}")
    if paths_overlap(out_real, src_app_real) or paths_overlap(staged_real, src_app_real):
        die(
            f"--output-dir ('{out_real}') / staged app ('{staged_real}') overlaps with --source-app ('{src_app_real}'); "
            f"refusing to clobber or nest inside source bundle"
        )
    if backend == "driverkit":
        renamed_single = os.path.join(src_app_real, "Contents/Library/SystemExtensions/io.wangan.xvolume.dext")
        if os.path.exists(renamed_single):
            die(
                f"Refusing renamed single-.dext bundle '{renamed_single}' "
                f"(causes OSSystemExtensionErrorDomain 4); must preserve 'io.wangan.xvolume.dext.dext'"
            )
        if not source_dext_arg:
            embedded_dext = os.path.join(
                src_app_real,
                "Contents/Library/SystemExtensions/io.wangan.xvolume.dext.dext",
            )
            if not os.path.isdir(embedded_dext):
                die(
                    f"DriverKit staging requires an embedded dext at '{embedded_dext}' "
                    f"(or pass --source-dext <path>)"
                )

if source_dext_arg:
    if not os.path.isdir(source_dext_arg):
        die(f"--source-dext directory does not exist: {source_dext_arg}")
    dext_base = os.path.basename(source_dext_arg.rstrip("/"))
    if dext_base != "io.wangan.xvolume.dext.dext":
        die(
            f"--source-dext must preserve Xcode's exact product name "
            f"'io.wangan.xvolume.dext.dext' (got '{dext_base}')"
        )
    src_dext_real = canonical_path(source_dext_arg)
    if paths_overlap(out_real, src_dext_real) or paths_overlap(staged_real, src_dext_real):
        die(
            f"--output-dir ('{out_real}') / staged app ('{staged_real}') overlaps with --source-dext ('{src_dext_real}')"
        )

def try_decode_profile(path: str) -> Optional[dict]:
    if not path or not os.path.isfile(path):
        return None
    res = subprocess.run(["/usr/bin/security", "cms", "-D", "-i", path], capture_output=True)
    if res.returncode != 0 or not res.stdout:
        print(f"WARNING: skipping unreadable provisioning profile: {path}", file=sys.stderr)
        return None
    try:
        pl = plistlib.loads(res.stdout)
        if not isinstance(pl, dict):
            print(f"WARNING: skipping non-dictionary provisioning profile: {path}", file=sys.stderr)
            return None
        return pl
    except Exception as exc:
        print(f"WARNING: skipping unparseable provisioning profile {path}: {exc}", file=sys.stderr)
        return None

def decode_profile(path: str) -> dict:
    if not path or not os.path.isfile(path):
        die(f"Provisioning profile not found: {path!r}")
    res = subprocess.run(["/usr/bin/security", "cms", "-D", "-i", path], capture_output=True)
    if res.returncode != 0 or not res.stdout:
        die(f"security cms -D failed on provisioning profile: {path}")
    try:
        pl = plistlib.loads(res.stdout)
        if not isinstance(pl, dict):
            die(f"Decoded profile is not a plist dictionary: {path}")
        return pl
    except Exception as exc:
        die(f"Could not parse provisioning profile {path}: {exc}")
        return {}

def profile_satisfies_entitlements(bid: str, ents: dict) -> bool:
    if bid == APP_ID:
        if backend == "driverkit":
            v = ents.get("com.apple.developer.system-extension.install")
            return v is True and type(v) is bool
        return True
    if bid == FSKIT_ID:
        v = ents.get("com.apple.developer.fskit.fsmodule")
        return v is True and type(v) is bool
    if bid == DEXT_ID:
        v1 = ents.get("com.apple.developer.driverkit")
        v2 = ents.get("com.apple.developer.driverkit.family.scsicontroller")
        ok = v1 is True and type(v1) is bool and v2 is True and type(v2) is bool
        if is_team_pinned:
            v3 = ents.get("com.apple.developer.driverkit.allow-any-userclient-access")
            v4 = ents.get("get-task-allow")
            return ok and v3 is True and type(v3) is bool and v4 is True and type(v4) is bool
        return ok
    if bid == DAEMON_ID:
        uc = ents.get("com.apple.developer.driverkit.userclient-access")
        if is_team_pinned:
            return uc is None
        return isinstance(uc, list) and DEXT_ID in uc
    return True

def discover_best_profiles(search_dir: str) -> Dict[str, str]:
    now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
    best: Dict[str, Tuple[Tuple[int, int, float, str], str]] = {}
    for pat in ("*.provisionprofile", "*.mobileprovision"):
        for cand in sorted(glob.glob(os.path.join(search_dir, pat))):
            pl = try_decode_profile(cand)
            if pl is None:
                continue
            teams = pl.get("TeamIdentifier", [])
            if not isinstance(teams, list) or not teams or teams[0] != team_id:
                continue
            exp = pl.get("ExpirationDate")
            exp_ts = 0.0
            if isinstance(exp, datetime.datetime):
                exp_naive = exp.replace(tzinfo=None)
                if exp_naive <= now:
                    continue
                exp_ts = exp_naive.timestamp()
            ents = pl.get("Entitlements", {})
            if not isinstance(ents, dict):
                continue
            if "com.apple.developer.driverkit.communicates-with-drivers" in ents:
                continue
            full_id = ents.get("com.apple.application-identifier") or ents.get("application-identifier")
            if not (isinstance(full_id, str) and full_id.startswith(f"{team_id}.")):
                continue
            bid = full_id[len(team_id) + 1 :]
            if "com.apple.developer.driverkit.allow-any-userclient-access" in ents:
                if not (is_team_pinned and bid == DEXT_ID):
                    continue
            target_sha1 = apple_dev_pin_sha1
            if not target_sha1:
                env_ident = os.environ.get("XVOLUME_SIGNING_IDENTITY", "").strip().lower()
                if len(env_ident) == 40 and all(ch in "0123456789abcdef" for ch in env_ident):
                    target_sha1 = env_ident
            cert_match = 1
            if target_sha1:
                prof_certs = [
                    hashlib.sha1(c).hexdigest().lower()
                    for c in pl.get("DeveloperCertificates", [])
                    if isinstance(c, (bytes, bytearray))
                ]
                cert_match = 1 if target_sha1 in prof_certs else 0
            ent_match = 1 if profile_satisfies_entitlements(bid, ents) else 0
            rank = (cert_match, ent_match, exp_ts, cand)
            prev = best.get(bid)
            if prev is None or rank > prev[0]:
                best[bid] = (rank, cand)
    return {bid: pair[1] for bid, pair in best.items()}

discovered: Dict[str, str] = {}
if profiles_dir:
    if not os.path.isdir(profiles_dir):
        die(f"--profiles-dir does not exist: {profiles_dir}")
    discovered = discover_best_profiles(profiles_dir)

app_prof_path = app_prof_arg or discovered.get(APP_ID, "")
fskit_prof_path = fskit_prof_arg or discovered.get(FSKIT_ID, "")
dext_prof_path = dext_prof_arg or discovered.get(DEXT_ID, "")
daemon_prof_path = daemon_prof_arg or discovered.get(DAEMON_ID, "")

if not app_prof_path:
    die(f"Missing provisioning profile for {team_id}.{APP_ID} (pass --app-profile or --profiles-dir)")
if not fskit_prof_path:
    die(f"Missing provisioning profile for {team_id}.{FSKIT_ID} (pass --fskit-profile or --profiles-dir)")
if backend == "driverkit":
    if not dext_prof_path:
        die(f"DriverKit staging requires a DriverKit provisioning profile for {team_id}.{DEXT_ID} (pass --dext-profile or --profiles-dir)")
    if not daemon_prof_path:
        die(f"DriverKit staging requires a Daemon provisioning profile for {team_id}.{DAEMON_ID} (pass --daemon-profile or --profiles-dir)")

def check_profile(
    prof_path: str,
    expected_bundle_id: str,
    label: str,
    required_bools: Tuple[str, ...] = (),
    required_userclient_dext: Optional[str] = None,
    allow_dext_allow_any: bool = False,
    forbid_userclient_access: bool = False,
    require_device_bound_dev: bool = False,
) -> None:
    pl = decode_profile(prof_path)
    teams = pl.get("TeamIdentifier", [])
    prof_team = teams[0] if isinstance(teams, list) and teams else ""
    if prof_team != team_id:
        die(f"{label} profile TeamIdentifier is {prof_team!r}, expected {team_id!r} ({prof_path})")

    exp = pl.get("ExpirationDate")
    if isinstance(exp, datetime.datetime):
        now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
        if exp.replace(tzinfo=None) <= now:
            die(f"{label} provisioning profile is expired ({exp.isoformat()}): {prof_path}")

    ents = pl.get("Entitlements", {})
    if not isinstance(ents, dict):
        die(f"{label} provisioning profile has invalid Entitlements dictionary: {prof_path}")

    if "com.apple.developer.driverkit.allow-any-userclient-access" in ents and not allow_dext_allow_any:
        die(f"{label} profile contains forbidden 'com.apple.developer.driverkit.allow-any-userclient-access': {prof_path}")
    if "com.apple.developer.driverkit.communicates-with-drivers" in ents:
        die(
            f"{label} profile contains iPadOS 'com.apple.developer.driverkit.communicates-with-drivers', "
            f"which is not valid for macOS userclient-access: {prof_path}"
        )
    if forbid_userclient_access and "com.apple.developer.driverkit.userclient-access" in ents:
        die(f"{label} team-pinned profile must not claim pending 'com.apple.developer.driverkit.userclient-access': {prof_path}")
    if require_device_bound_dev:
        devices = pl.get("ProvisionedDevices")
        if not devices or pl.get("ProvisionsAllDevices") is True:
            die(f"{label} team-pinned profile must be a device-bound macOS Development profile: {prof_path}")
        hw = json.loads(subprocess.check_output(["/usr/sbin/system_profiler", "SPHardwareDataType", "-json"]))
        udid = hw["SPHardwareDataType"][0]["provisioning_UDID"]
        if udid not in devices:
            die(f"{label} team-pinned profile does not authorize this Mac ({udid}): {prof_path}")

    expected_app_id = f"{team_id}.{expected_bundle_id}"
    got_app_id = ents.get("com.apple.application-identifier") or ents.get("application-identifier")
    if got_app_id != expected_app_id:
        die(
            f"{label} provisioning profile application-identifier is {got_app_id!r}, "
            f"expected {expected_app_id!r} ({prof_path})"
        )

    if apple_dev_pin_sha1:
        prof_certs = [
            hashlib.sha1(c).hexdigest().lower()
            for c in pl.get("DeveloperCertificates", [])
            if isinstance(c, (bytes, bytearray))
        ]
        if apple_dev_pin_sha1 not in prof_certs:
            die(
                f"{label} provisioning profile DeveloperCertificates ({prof_certs}) "
                f"does not include pinned Apple Development certificate {apple_dev_pin_sha1} ({prof_path})"
            )

    for k in required_bools:
        v = ents.get(k)
        if v is not True or type(v) is not bool:
            die(f"{label} provisioning profile ({prof_path}) does not authorize boolean {k}=true (got {v!r})")

    if required_userclient_dext is not None:
        uc_key = "com.apple.developer.driverkit.userclient-access"
        uc_val = ents.get(uc_key)
        if uc_val != [required_userclient_dext]:
            die(
                f"{label} provisioning profile ({prof_path}, UUID={pl.get('UUID')}) for {expected_app_id} "
                f"must authorize exact {uc_key}=[{required_userclient_dext!r}] (got {uc_val!r}); "
                f"refusing wildcard, extra, or legacy entries under SIP."
            )

check_profile(
    app_prof_path,
    APP_ID,
    "Container App",
    required_bools=("com.apple.developer.system-extension.install",),
)
check_profile(
    fskit_prof_path,
    FSKIT_ID,
    "FSKit Extension",
    required_bools=("com.apple.developer.fskit.fsmodule",),
)
if backend == "driverkit":
    if is_team_pinned:
        check_profile(
            dext_prof_path,
            DEXT_ID,
            "DriverKit Dext (Team-Pinned)",
            required_bools=(
                "com.apple.developer.driverkit",
                "com.apple.developer.driverkit.family.scsicontroller",
                "com.apple.developer.driverkit.allow-any-userclient-access",
                "get-task-allow",
            ),
            allow_dext_allow_any=True,
            require_device_bound_dev=True,
        )
        check_profile(
            daemon_prof_path,
            DAEMON_ID,
            "App-like Daemon Bundle (Team-Pinned)",
            forbid_userclient_access=True,
            require_device_bound_dev=True,
        )
    else:
        check_profile(
            dext_prof_path,
            DEXT_ID,
            "DriverKit Dext",
            required_bools=(
                "com.apple.developer.driverkit",
                "com.apple.developer.driverkit.family.scsicontroller",
            ),
        )
        check_profile(
            daemon_prof_path,
            DAEMON_ID,
            "App-like Daemon Bundle",
            required_userclient_dext=DEXT_ID,
        )
PY

# 2. Stage into an isolated temporary work directory first so that any failure
#    during build, signing, or verification leaves any pre-existing $STAGED_APP
#    (as well as $SOURCE_APP and $SOURCE_DEXT) 100% untouched.
mkdir -p "$OUT_DIR"
STAGE_WORK="$OUT_DIR/.staging-work-$$"
rm -rf "$STAGE_WORK"
mkdir -p "$STAGE_WORK"
CANDIDATE_APP="$STAGE_WORK/$APP_NAME.app"
ENT_WORK="$STAGE_WORK/entitlements"
mkdir -p "$ENT_WORK"

cleanup_stage_work() {
    if [ -x "$LSREG" ] && [ -d "$STAGE_WORK" ]; then
        find "$STAGE_WORK" -name "*.app" -print0 2>/dev/null | xargs -0 -n1 "$LSREG" -u >/dev/null 2>&1 || true
    fi
    rm -rf "$STAGE_WORK"
}
trap cleanup_stage_work EXIT

if [ -n "$SOURCE_APP" ]; then
    cp -R "$SOURCE_APP" "$CANDIDATE_APP"
else
    UNSIGNED_WORK="$STAGE_WORK/unsigned-build"
    if [ "$BACKEND" = "driverkit" ]; then
        if [ "$DRIVERKIT_AUTH" = "team-pinned" ]; then
            BUILD_TEAM_ARGS=(--driverkit-team-pinned --team-id "$TEAM_ID")
            if [ "$ALLOW_27_2_DATABUFFER" -eq 1 ]; then
                BUILD_TEAM_ARGS+=(--allow-27-2-databuffer)
            fi
            "$REPO/scripts/build-app-unsigned.sh" "${BUILD_TEAM_ARGS[@]}" "$UNSIGNED_WORK"
        else
            "$REPO/scripts/build-app-unsigned.sh" --driverkit "$UNSIGNED_WORK"
        fi
    else
        "$REPO/scripts/build-app-unsigned.sh" "$UNSIGNED_WORK"
    fi
    cp -R "$UNSIGNED_WORK/$APP_NAME.app" "$CANDIDATE_APP"
fi

# 3. If --backend driverkit was requested and --source-app was an FSKit bundle,
#    upgrade the daemon to the app-like daemon bundle and embed --source-dext.
#    IMPORTANT: Preserve Xcode's exact product wrapper name
#    `io.wangan.xvolume.dext.dext` under Contents/Library/SystemExtensions
#    (renaming to a single .dext suffix causes OSSystemExtensionErrorDomain 4).
if [ "$BACKEND" = "driverkit" ]; then
    if [ -e "$CANDIDATE_APP/Contents/Library/SystemExtensions/io.wangan.xvolume.dext" ]; then
        die "Refusing renamed single-.dext bundle '$CANDIDATE_APP/Contents/Library/SystemExtensions/io.wangan.xvolume.dext' (causes OSSystemExtensionErrorDomain 4); must preserve '$DEXT_REL'"
    fi
    if [ ! -d "$CANDIDATE_APP/$DAEMON_APP_REL" ]; then
        [ -x "$CANDIDATE_APP/Contents/MacOS/xvold" ] \
            || die "Cannot stage DriverKit bundle: neither $DAEMON_APP_REL nor Contents/MacOS/xvold exists in $CANDIDATE_APP"
        mkdir -p "$CANDIDATE_APP/$DAEMON_APP_REL/Contents/MacOS"
        mv "$CANDIDATE_APP/Contents/MacOS/xvold" "$CANDIDATE_APP/$DAEMON_APP_REL/Contents/MacOS/xvold"
        chmod +x "$CANDIDATE_APP/$DAEMON_APP_REL/Contents/MacOS/xvold"
        sed -e "s/\$(EXECUTABLE_NAME)/xvold/g" \
            -e "s/\$(PRODUCT_BUNDLE_IDENTIFIER)/io.wangan.xvolume.daemon/g" \
            -e "s/\$(PRODUCT_NAME)/io.wangan.xvolume.daemon/g" \
            -e "s/\$(MARKETING_VERSION)/$VERSION/g" \
            -e "s/\$(CURRENT_PROJECT_VERSION)/$BUILD_NUM/g" \
            -e "s/\$(MACOSX_DEPLOYMENT_TARGET)/26.0/g" \
            "$REPO/apps/xvold/Info.plist" > "$CANDIDATE_APP/$DAEMON_APP_REL/Contents/Info.plist"
        plutil -replace CFBundleSupportedPlatforms -json '["MacOSX"]' "$CANDIDATE_APP/$DAEMON_APP_REL/Contents/Info.plist"
        plutil -lint "$CANDIDATE_APP/$DAEMON_APP_REL/Contents/Info.plist" >/dev/null
    else
        rm -f "$CANDIDATE_APP/Contents/MacOS/xvold"
    fi

    plutil -replace BundleProgram -string "$DAEMON_APP_REL/Contents/MacOS/xvold" \
        "$CANDIDATE_APP/Contents/Library/LaunchDaemons/io.wangan.xvolume.daemon.plist"

    if [ -n "$SOURCE_DEXT" ]; then
        rm -rf "$CANDIDATE_APP/$DEXT_REL"
        mkdir -p "$CANDIDATE_APP/Contents/Library/SystemExtensions"
        cp -R "$SOURCE_DEXT" "$CANDIDATE_APP/$DEXT_REL"
    fi
    [ -d "$CANDIDATE_APP/$DEXT_REL" ] \
        || die "DriverKit staging requires an embedded dext at $CANDIDATE_APP/$DEXT_REL (or pass --source-dext <path>)"
fi

# 4. Embed validated provisioning profiles + generate entitlements plists in Python 3.9+
XVOLUME_SIGNING_IDENTITY="$SIGNING_IDENTITY" "$PY_BIN" - \
    "$BACKEND" \
    "$DRIVERKIT_AUTH" \
    "$ALLOW_27_2_DATABUFFER" \
    "$TEAM_ID" \
    "$PROFILES_DIR" \
    "$APP_PROFILE" \
    "$FSKIT_PROFILE" \
    "$DEXT_PROFILE" \
    "$DAEMON_PROFILE" \
    "$APPLE_DEV_PIN_SHA1" \
    "$CANDIDATE_APP" \
    "$ENT_WORK" <<'PY'
from __future__ import annotations
import datetime
import glob
import hashlib
import os
import plistlib
import shutil
import subprocess
import sys
from typing import Dict, Optional, Tuple

(
    backend,
    driverkit_auth,
    allow_27_2_arg,
    team_id,
    profiles_dir,
    app_prof_arg,
    fskit_prof_arg,
    dext_prof_arg,
    daemon_prof_arg,
    apple_dev_pin_sha1,
    staged_app,
    ent_work,
) = sys.argv[1:13]
is_team_pinned = (backend == "driverkit" and driverkit_auth == "team-pinned")
allow_27_2 = (allow_27_2_arg == "1")

APP_ID = "io.wangan.xvolume"
FSKIT_ID = "io.wangan.xvolume.fsext"
DEXT_ID = "io.wangan.xvolume.dext"
DAEMON_ID = "io.wangan.xvolume.daemon"

def die(msg: str) -> None:
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(1)

def try_decode_profile(path: str) -> Optional[dict]:
    if not path or not os.path.isfile(path):
        return None
    res = subprocess.run(["/usr/bin/security", "cms", "-D", "-i", path], capture_output=True)
    if res.returncode != 0 or not res.stdout:
        print(f"WARNING: skipping unreadable provisioning profile: {path}", file=sys.stderr)
        return None
    try:
        pl = plistlib.loads(res.stdout)
        if not isinstance(pl, dict):
            print(f"WARNING: skipping non-dictionary provisioning profile: {path}", file=sys.stderr)
            return None
        return pl
    except Exception as exc:
        print(f"WARNING: skipping unparseable provisioning profile {path}: {exc}", file=sys.stderr)
        return None

def decode_profile(path: str) -> dict:
    if not path or not os.path.isfile(path):
        die(f"Provisioning profile not found: {path!r}")
    res = subprocess.run(["/usr/bin/security", "cms", "-D", "-i", path], capture_output=True)
    if res.returncode != 0 or not res.stdout:
        die(f"security cms -D failed on provisioning profile: {path}")
    try:
        pl = plistlib.loads(res.stdout)
        if not isinstance(pl, dict):
            die(f"Decoded profile is not a plist dictionary: {path}")
        return pl
    except Exception as exc:
        die(f"Could not parse provisioning profile {path}: {exc}")
        return {}

def profile_satisfies_entitlements(bid: str, ents: dict) -> bool:
    if bid == APP_ID:
        if backend == "driverkit":
            v = ents.get("com.apple.developer.system-extension.install")
            return v is True and type(v) is bool
        return True
    if bid == FSKIT_ID:
        v = ents.get("com.apple.developer.fskit.fsmodule")
        return v is True and type(v) is bool
    if bid == DEXT_ID:
        v1 = ents.get("com.apple.developer.driverkit")
        v2 = ents.get("com.apple.developer.driverkit.family.scsicontroller")
        ok = v1 is True and type(v1) is bool and v2 is True and type(v2) is bool
        if is_team_pinned:
            v3 = ents.get("com.apple.developer.driverkit.allow-any-userclient-access")
            v4 = ents.get("get-task-allow")
            return ok and v3 is True and type(v3) is bool and v4 is True and type(v4) is bool
        return ok
    if bid == DAEMON_ID:
        uc = ents.get("com.apple.developer.driverkit.userclient-access")
        if is_team_pinned:
            return uc is None
        return isinstance(uc, list) and DEXT_ID in uc
    return True

def discover_best_profiles(search_dir: str) -> Dict[str, str]:
    now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
    best: Dict[str, Tuple[Tuple[int, int, float, str], str]] = {}
    for pat in ("*.provisionprofile", "*.mobileprovision"):
        for cand in sorted(glob.glob(os.path.join(search_dir, pat))):
            pl = try_decode_profile(cand)
            if pl is None:
                continue
            teams = pl.get("TeamIdentifier", [])
            if not isinstance(teams, list) or not teams or teams[0] != team_id:
                continue
            exp = pl.get("ExpirationDate")
            exp_ts = 0.0
            if isinstance(exp, datetime.datetime):
                exp_naive = exp.replace(tzinfo=None)
                if exp_naive <= now:
                    continue
                exp_ts = exp_naive.timestamp()
            ents = pl.get("Entitlements", {})
            if not isinstance(ents, dict):
                continue
            if "com.apple.developer.driverkit.communicates-with-drivers" in ents:
                continue
            full_id = ents.get("com.apple.application-identifier") or ents.get("application-identifier")
            if not (isinstance(full_id, str) and full_id.startswith(f"{team_id}.")):
                continue
            bid = full_id[len(team_id) + 1 :]
            if "com.apple.developer.driverkit.allow-any-userclient-access" in ents:
                if not (is_team_pinned and bid == DEXT_ID):
                    continue
            target_sha1 = apple_dev_pin_sha1
            if not target_sha1:
                env_ident = os.environ.get("XVOLUME_SIGNING_IDENTITY", "").strip().lower()
                if len(env_ident) == 40 and all(ch in "0123456789abcdef" for ch in env_ident):
                    target_sha1 = env_ident
            cert_match = 1
            if target_sha1:
                prof_certs = [
                    hashlib.sha1(c).hexdigest().lower()
                    for c in pl.get("DeveloperCertificates", [])
                    if isinstance(c, (bytes, bytearray))
                ]
                cert_match = 1 if target_sha1 in prof_certs else 0
            ent_match = 1 if profile_satisfies_entitlements(bid, ents) else 0
            rank = (cert_match, ent_match, exp_ts, cand)
            prev = best.get(bid)
            if prev is None or rank > prev[0]:
                best[bid] = (rank, cand)
    return {bid: pair[1] for bid, pair in best.items()}

discovered: Dict[str, str] = {}
if profiles_dir:
    if not os.path.isdir(profiles_dir):
        die(f"--profiles-dir does not exist: {profiles_dir}")
    discovered = discover_best_profiles(profiles_dir)

app_prof_path = app_prof_arg or discovered.get(APP_ID, "")
fskit_prof_path = fskit_prof_arg or discovered.get(FSKIT_ID, "")
dext_prof_path = dext_prof_arg or discovered.get(DEXT_ID, "")
daemon_prof_path = daemon_prof_arg or discovered.get(DAEMON_ID, "")

def verify_profile_and_embed(
    prof_path: str,
    expected_bundle_id: str,
    dest_profile_path: str,
    label: str,
    required_bools: Tuple[str, ...] = (),
    required_userclient_dext: Optional[str] = None,
) -> dict:
    pl = decode_profile(prof_path)
    expected_app_id = f"{team_id}.{expected_bundle_id}"
    os.makedirs(os.path.dirname(dest_profile_path), exist_ok=True)
    shutil.copyfile(prof_path, dest_profile_path)
    print(f"  ok  Embedded {label} profile: {os.path.basename(prof_path)} (UUID={pl.get('UUID')}, AppID={expected_app_id})")
    return pl

verify_profile_and_embed(
    app_prof_path,
    APP_ID,
    os.path.join(staged_app, "Contents/embedded.provisionprofile"),
    "Container App",
    required_bools=("com.apple.developer.system-extension.install",),
)

verify_profile_and_embed(
    fskit_prof_path,
    FSKIT_ID,
    os.path.join(staged_app, "Contents/Extensions/xVolumeFSExtension.appex/Contents/embedded.provisionprofile"),
    "FSKit Extension",
    required_bools=("com.apple.developer.fskit.fsmodule",),
)

dext_pl: dict = {}
if backend == "driverkit":
    dext_pl = verify_profile_and_embed(
        dext_prof_path,
        DEXT_ID,
        os.path.join(staged_app, "Contents/Library/SystemExtensions/io.wangan.xvolume.dext.dext/embedded.provisionprofile"),
        "DriverKit Dext",
        required_bools=(
            "com.apple.developer.driverkit",
            "com.apple.developer.driverkit.family.scsicontroller",
        ),
    )
    verify_profile_and_embed(
        daemon_prof_path,
        DAEMON_ID,
        os.path.join(staged_app, "Contents/Helpers/io.wangan.xvolume.daemon.app/Contents/embedded.provisionprofile"),
        "App-like Daemon Bundle",
        required_userclient_dext=DEXT_ID,
    )

def write_ent(filename: str, payload: dict) -> None:
    with open(os.path.join(ent_work, filename), "wb") as f:
        plistlib.dump(payload, f, sort_keys=True)

write_ent(
    "App.entitlements",
    {
        "com.apple.application-identifier": f"{team_id}.{APP_ID}",
        "com.apple.developer.team-identifier": team_id,
        "com.apple.developer.system-extension.install": True,
        "com.apple.security.app-sandbox": False,
    },
)

write_ent(
    "FSExtension.entitlements",
    {
        "com.apple.application-identifier": f"{team_id}.{FSKIT_ID}",
        "com.apple.developer.team-identifier": team_id,
        "com.apple.developer.fskit.fsmodule": True,
        "com.apple.security.app-sandbox": True,
        "com.apple.security.network.client": True,
        "com.apple.security.temporary-exception.mach-lookup.global-name": [DAEMON_ID],
    },
)

if backend == "driverkit":
    dext_prof_ents = dext_pl.get("Entitlements", {}) if isinstance(dext_pl, dict) else {}
    dext_ent_payload: dict = {
        "com.apple.developer.team-identifier": team_id,
        "com.apple.developer.driverkit": True,
        "com.apple.developer.driverkit.family.scsicontroller": True,
    }
    if is_team_pinned:
        dext_ent_payload["com.apple.developer.driverkit.allow-any-userclient-access"] = True
        if dext_prof_ents.get("get-task-allow") is True:
            dext_ent_payload["get-task-allow"] = True
        if dext_prof_ents.get("com.apple.security.get-task-allow") is True:
            dext_ent_payload["com.apple.security.get-task-allow"] = True
    # Only claim the application-identifier key(s) explicitly authorized by the
    # DriverKit provisioning profile so amfid never rejects an unauthorized key.
    wrote_dext_app_id = False
    if "application-identifier" in dext_prof_ents:
        dext_ent_payload["application-identifier"] = f"{team_id}.{DEXT_ID}"
        wrote_dext_app_id = True
    if "com.apple.application-identifier" in dext_prof_ents:
        dext_ent_payload["com.apple.application-identifier"] = f"{team_id}.{DEXT_ID}"
        wrote_dext_app_id = True
    if not wrote_dext_app_id:
        dext_ent_payload["com.apple.application-identifier"] = f"{team_id}.{DEXT_ID}"
    write_ent("Dext.entitlements", dext_ent_payload)

    daemon_ent_payload: dict = {
        "com.apple.application-identifier": f"{team_id}.{DAEMON_ID}",
        "com.apple.developer.team-identifier": team_id,
    }
    if not is_team_pinned:
        daemon_ent_payload["com.apple.developer.driverkit.userclient-access"] = [DEXT_ID]
    write_ent("Daemon.entitlements", daemon_ent_payload)

info_plists = [
    os.path.join(staged_app, "Contents/Info.plist"),
    os.path.join(staged_app, "Contents/Extensions/xVolumeFSExtension.appex/Contents/Info.plist"),
]
if backend == "driverkit":
    info_plists.append(
        os.path.join(staged_app, "Contents/Helpers/io.wangan.xvolume.daemon.app/Contents/Info.plist")
    )

for plist_path in info_plists:
    with open(plist_path, "rb") as f:
        pl = plistlib.load(f)
    pl["XVolumeTeamIdentifier"] = team_id
    pl.pop("XVolumePersonalCertificateSHA1", None)
    if apple_dev_pin_sha1:
        pl["XVolumeAppleDevelopmentCertificateSHA1"] = apple_dev_pin_sha1
    else:
        pl.pop("XVolumeAppleDevelopmentCertificateSHA1", None)
    if backend == "driverkit":
        pl["XVolumeDriverKitAuthMode"] = "team-pinned" if is_team_pinned else "userclient-access"
        if allow_27_2:
            pl["XVolumeDriverKitAllow27_2Bounce4K"] = True
        else:
            pl.pop("XVolumeDriverKitAllow27_2Bounce4K", None)
    else:
        pl.pop("XVolumeDriverKitAuthMode", None)
        pl.pop("XVolumeDriverKitAllow27_2Bounce4K", None)
    with open(plist_path, "wb") as f:
        plistlib.dump(pl, f, sort_keys=False)
PY

echo "=== Signing $CANDIDATE_APP (Inside-Out, Hardened Runtime, Team=$TEAM_ID) ==="

# 5a. Sign Sparkle nested binaries if present in Contents/Frameworks/Sparkle.framework
if [ -d "$CANDIDATE_APP/Contents/Frameworks/Sparkle.framework" ]; then
    while IFS= read -r nested_bin; do
        [ -n "$nested_bin" ] || continue
        codesign --force --options runtime --sign "$SIGNING_IDENTITY" "$nested_bin"
    done < <(find "$CANDIDATE_APP/Contents/Frameworks/Sparkle.framework" \
        \( -name "Autoupdate" -o -name "Updater.app" -o -name "*.xpc" \) | sort -r)
    codesign --force --options runtime --sign "$SIGNING_IDENTITY" \
        "$CANDIDATE_APP/Contents/Frameworks/Sparkle.framework"
fi

# 5b. Sign DockTilePlugin
codesign --force --options runtime \
    --sign "$SIGNING_IDENTITY" \
    --identifier "io.wangan.xvolume.docktile" \
    "$CANDIDATE_APP/Contents/PlugIns/xVolume Dock.docktileplugin"

# 5c. Sign FSKit Extension
codesign --force --options runtime \
    --entitlements "$ENT_WORK/FSExtension.entitlements" \
    --sign "$SIGNING_IDENTITY" \
    --identifier "io.wangan.xvolume.fsext" \
    "$CANDIDATE_APP/Contents/Extensions/xVolumeFSExtension.appex"

# 5d. Sign DriverKit Dext and Daemon
if [ "$BACKEND" = "driverkit" ]; then
    codesign --force --options runtime \
        --entitlements "$ENT_WORK/Dext.entitlements" \
        --sign "$SIGNING_IDENTITY" \
        --identifier "io.wangan.xvolume.dext" \
        "$CANDIDATE_APP/$DEXT_REL"

    codesign --force --options runtime \
        --entitlements "$ENT_WORK/Daemon.entitlements" \
        --sign "$SIGNING_IDENTITY" \
        --identifier "io.wangan.xvolume.daemon" \
        "$CANDIDATE_APP/$DAEMON_APP_REL"
else
    codesign --force --options runtime \
        --sign "$SIGNING_IDENTITY" \
        --identifier "io.wangan.xvolume.daemon" \
        "$CANDIDATE_APP/Contents/MacOS/xvold"
fi

# 5e. Sign Container App
codesign --force --options runtime \
    --entitlements "$ENT_WORK/App.entitlements" \
    --sign "$SIGNING_IDENTITY" \
    --identifier "io.wangan.xvolume" \
    "$CANDIDATE_APP"

# 6. Run the full bundle & provisioning guard on CANDIDATE_APP before touching $STAGED_APP
VERIFY_ARGS=(--require-signed --team-id "$TEAM_ID")
if [ "$BACKEND" = "driverkit" ]; then
    VERIFY_ARGS+=(--driverkit)
    if [ "$DRIVERKIT_AUTH" = "team-pinned" ]; then
        VERIFY_ARGS+=(--driverkit-team-pinned)
    fi
fi
if [ -n "$APPLE_DEV_PIN_SHA1" ]; then
    VERIFY_ARGS+=(--expected-apple-dev-sha1 "$APPLE_DEV_PIN_SHA1")
fi
PYTHON3_BIN="$PY_BIN" "$REPO/scripts/verify-app-bundle.sh" "${VERIFY_ARGS[@]}" "$CANDIDATE_APP"

# 7. Atomically promote verified CANDIDATE_APP to $STAGED_APP and unregister from LaunchServices
[ -x "$LSREG" ] && "$LSREG" -u "$CANDIDATE_APP" >/dev/null 2>&1 || true
rm -rf "$STAGED_APP"
mv "$CANDIDATE_APP" "$STAGED_APP"
[ -x "$LSREG" ] && "$LSREG" -u "$STAGED_APP" >/dev/null 2>&1 || true
rm -rf "$STAGE_WORK"

echo "=== Staged and verified signed bundle: $STAGED_APP ==="
