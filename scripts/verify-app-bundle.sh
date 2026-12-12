#!/usr/bin/env bash
# Verify that a built "xVolume.app" bundle has explicit, resolved
# CFBundleExecutable keys in every bundle's Info.plist (App, FSKit extension,
# Dock tile plugin, and in DriverKit mode the app-like daemon bundle and DriverKit
# dext) pointing to real executable files, and that the embedded daemon,
# LaunchDaemon plist (BundleProgram), provisioning profiles, and restricted
# entitlements obey Apple TN3125 ("Inside Code Signing: Provisioning Profiles").
#
# Usage:
#   scripts/verify-app-bundle.sh [--driverkit] [--driverkit-team-pinned] [--require-signed]
#       [--team-id <TEAM_ID>] [--expected-apple-dev-sha1 <SHA1>]
#       <path-to-xVolume.app>

set -euo pipefail

DRIVERKIT_MODE=0
DRIVERKIT_TEAM_PINNED=0
REQUIRE_SIGNED=0
EXPECTED_TEAM_ID=""
EXPECTED_APPLE_DEV_SHA1=""
APP_BUNDLE=""

while [ $# -gt 0 ]; do
    case "$1" in
        --fskit)
            DRIVERKIT_MODE=0
            shift
            ;;
        --driverkit)
            DRIVERKIT_MODE=1
            shift
            ;;
        --driverkit-team-pinned)
            DRIVERKIT_MODE=1
            DRIVERKIT_TEAM_PINNED=1
            shift
            ;;
        --require-signed)
            REQUIRE_SIGNED=1
            shift
            ;;
        --team-id)
            EXPECTED_TEAM_ID="${2:?--team-id requires a value}"
            shift 2
            ;;
        --expected-apple-dev-sha1)
            EXPECTED_APPLE_DEV_SHA1="${2:?--expected-apple-dev-sha1 requires a value}"
            shift 2
            ;;
        -*)
            echo "Usage: $0 [--driverkit] [--driverkit-team-pinned] [--require-signed] [--team-id <TEAM_ID>] [--expected-apple-dev-sha1 <SHA1>] <path-to-xVolume.app>" >&2
            exit 2
            ;;
        *)
            if [ -n "$APP_BUNDLE" ]; then
                echo "ERROR: Unexpected extra argument: $1" >&2
                exit 2
            fi
            APP_BUNDLE="$1"
            shift
            ;;
    esac
done

if [ -z "$APP_BUNDLE" ]; then
    echo "Usage: $0 [--driverkit] [--driverkit-team-pinned] [--require-signed] [--team-id <TEAM_ID>] [--expected-apple-dev-sha1 <SHA1>] <path-to-xVolume.app>" >&2
    exit 2
fi

die() {
    echo "ERROR: $*" >&2
    exit 1
}

[ -d "$APP_BUNDLE" ] || die "App bundle directory does not exist: $APP_BUNDLE"

verify_bundle_executable() {
    local bundle_dir="$1"
    local expected_exec="$2"
    local expected_bundle_id="$3"
    local label="$4"

    [ -d "$bundle_dir" ] || die "$label bundle directory missing: $bundle_dir"

    local info_plist="$bundle_dir/Contents/Info.plist"
    [ -f "$info_plist" ] || die "$label Info.plist missing: $info_plist"
    plutil -lint "$info_plist" >/dev/null || die "$label Info.plist failed plutil -lint: $info_plist"

    local exec_name=""
    if ! exec_name=$(plutil -extract CFBundleExecutable raw -o - "$info_plist" 2>/dev/null); then
        die "$label Info.plist is missing explicit CFBundleExecutable key: $info_plist"
    fi
    [ -n "$exec_name" ] || die "$label CFBundleExecutable is empty in $info_plist"
    case "$exec_name" in
        *'$('*|*'$'* )
            die "$label CFBundleExecutable has unresolved build variable '$exec_name' in $info_plist"
            ;;
    esac
    [ "$exec_name" = "$expected_exec" ] \
        || die "$label CFBundleExecutable is '$exec_name', expected '$expected_exec' ($info_plist)"

    local bundle_id=""
    if ! bundle_id=$(plutil -extract CFBundleIdentifier raw -o - "$info_plist" 2>/dev/null); then
        die "$label Info.plist is missing CFBundleIdentifier key: $info_plist"
    fi
    [ "$bundle_id" = "$expected_bundle_id" ] \
        || die "$label CFBundleIdentifier is '$bundle_id', expected '$expected_bundle_id' ($info_plist)"

    local exec_path="$bundle_dir/Contents/MacOS/$exec_name"
    [ -f "$exec_path" ] || die "$label executable file does not exist: $exec_path"
    [ -x "$exec_path" ] || die "$label executable file is not executable (+x): $exec_path"

    echo "  ok  $label: CFBundleExecutable='$exec_name' -> Contents/MacOS/$exec_name ($bundle_id)"
}

echo "=== Verifying bundle structure and explicit CFBundleExecutable keys: $APP_BUNDLE ==="

verify_bundle_executable \
    "$APP_BUNDLE" \
    "xVolume" \
    "io.wangan.xvolume" \
    "Container App"

verify_bundle_executable \
    "$APP_BUNDLE/Contents/Extensions/xVolumeFSExtension.appex" \
    "xVolumeFSExtension" \
    "io.wangan.xvolume.fsext" \
    "FSKit Extension"

verify_bundle_executable \
    "$APP_BUNDLE/Contents/PlugIns/xVolume Dock.docktileplugin" \
    "xVolume Dock" \
    "io.wangan.xvolume.docktile" \
    "DockTilePlugin"

FSKIT_PLIST="$APP_BUNDLE/Contents/Extensions/xVolumeFSExtension.appex/Contents/Info.plist"
FS_SHORT_NAME=$(plutil -extract EXAppExtensionAttributes.FSShortName raw -o - "$FSKIT_PLIST" 2>/dev/null || true)
[ "$FS_SHORT_NAME" = "xvolume" ] \
    || die "FSKit Extension FSShortName is '$FS_SHORT_NAME', expected 'xvolume' ($FSKIT_PLIST)"
FS_SCHEMES=$(plutil -convert json -o - "$FSKIT_PLIST" | "${PYTHON3_BIN:-/usr/bin/python3}" -c "import json,sys; d=json.load(sys.stdin); print(','.join(d.get('EXAppExtensionAttributes',{}).get('FSSupportedSchemes',[])))")
[ "$FS_SCHEMES" = "iscsi,nvme" ] \
    || die "FSKit Extension FSSupportedSchemes is '$FS_SCHEMES', expected 'iscsi,nvme' ($FSKIT_PLIST)"

LD_DIR="$APP_BUNDLE/Contents/Library/LaunchDaemons"
[ -d "$LD_DIR" ] || die "LaunchDaemons directory missing: $LD_DIR"
PLIST_COUNT=$(find "$LD_DIR" -maxdepth 1 -name '*.plist' | wc -l | tr -d ' ')
[ "$PLIST_COUNT" -eq 1 ] || die "Expected exactly 1 LaunchDaemon plist in $LD_DIR, found $PLIST_COUNT"

DAEMON_PLIST="$LD_DIR/io.wangan.xvolume.daemon.plist"
[ -f "$DAEMON_PLIST" ] || die "Expected LaunchDaemon plist missing: $DAEMON_PLIST"
plutil -lint "$DAEMON_PLIST" >/dev/null || die "LaunchDaemon plist failed plutil -lint: $DAEMON_PLIST"

DAEMON_LABEL=$(plutil -extract Label raw -o - "$DAEMON_PLIST" 2>/dev/null || true)
[ "$DAEMON_LABEL" = "io.wangan.xvolume.daemon" ] \
    || die "LaunchDaemon Label is '$DAEMON_LABEL', expected 'io.wangan.xvolume.daemon'"

BUNDLE_PROGRAM=$(plutil -extract BundleProgram raw -o - "$DAEMON_PLIST" 2>/dev/null || true)
[ -n "$BUNDLE_PROGRAM" ] || die "LaunchDaemon BundleProgram is missing or empty in $DAEMON_PLIST"

DAEMON_APP_REL="Contents/Helpers/io.wangan.xvolume.daemon.app"
DAEMON_APP_EXEC_REL="$DAEMON_APP_REL/Contents/MacOS/xvold"
DEXT_REL="Contents/Library/SystemExtensions/io.wangan.xvolume.dext.dext"
RENAMED_SINGLE_DEXT_REL="Contents/Library/SystemExtensions/io.wangan.xvolume.dext"

# Reject renamed single-.dext directory which causes OSSystemExtensionErrorDomain 4 in sysextd
if [ -e "$APP_BUNDLE/$RENAMED_SINGLE_DEXT_REL" ]; then
    die "Embedded DriverKit extension at '$RENAMED_SINGLE_DEXT_REL' was renamed to a single .dext suffix (causes OSSystemExtensionErrorDomain 4 in sysextd); preserve Xcode's exact product name '$DEXT_REL'"
fi

# Auto-detect DriverKit mode if the app-like daemon bundle, embedded dext, or DriverKit BundleProgram is present
if [ -d "$APP_BUNDLE/$DAEMON_APP_REL" ] || [ -d "$APP_BUNDLE/$DEXT_REL" ] || [ "$BUNDLE_PROGRAM" = "$DAEMON_APP_EXEC_REL" ]; then
    DRIVERKIT_MODE=1
fi

if [ "$DRIVERKIT_MODE" -eq 1 ]; then
    [ "$BUNDLE_PROGRAM" = "$DAEMON_APP_EXEC_REL" ] \
        || die "DriverKit LaunchDaemon BundleProgram is '$BUNDLE_PROGRAM', expected '$DAEMON_APP_EXEC_REL' (app-like daemon bundle required by TN3125)"
    if [ -e "$APP_BUNDLE/Contents/MacOS/xvold" ]; then
        die "DriverKit bundle must not also contain bare '$APP_BUNDLE/Contents/MacOS/xvold' alongside '$DAEMON_APP_REL'"
    fi

    verify_bundle_executable \
        "$APP_BUNDLE/$DAEMON_APP_REL" \
        "xvold" \
        "io.wangan.xvolume.daemon" \
        "App-like Daemon Bundle (DriverKit)"

    DAEMON_PKG_TYPE=$(plutil -extract CFBundlePackageType raw -o - "$APP_BUNDLE/$DAEMON_APP_REL/Contents/Info.plist" 2>/dev/null || true)
    [ "$DAEMON_PKG_TYPE" = "APPL" ] \
        || die "App-like Daemon Bundle CFBundlePackageType is '$DAEMON_PKG_TYPE', expected 'APPL'"

    DEXT_DIR="$APP_BUNDLE/$DEXT_REL"
    [ -d "$DEXT_DIR" ] || die "DriverKit embedded dext missing: $DEXT_DIR"
    DEXT_PLIST="$DEXT_DIR/Info.plist"
    [ -f "$DEXT_PLIST" ] || die "Embedded DriverKit dext Info.plist missing: $DEXT_PLIST"
    plutil -lint "$DEXT_PLIST" >/dev/null || die "Embedded DriverKit dext Info.plist failed plutil -lint: $DEXT_PLIST"

    DEXT_BUNDLE_ID=$(plutil -extract CFBundleIdentifier raw -o - "$DEXT_PLIST" 2>/dev/null || true)
    [ "$DEXT_BUNDLE_ID" = "io.wangan.xvolume.dext" ] \
        || die "Embedded DriverKit dext CFBundleIdentifier is '$DEXT_BUNDLE_ID', expected 'io.wangan.xvolume.dext'"

    DEXT_EXEC=$(plutil -extract CFBundleExecutable raw -o - "$DEXT_PLIST" 2>/dev/null || true)
    [ "$DEXT_EXEC" = "io.wangan.xvolume.dext" ] \
        || die "Embedded DriverKit dext CFBundleExecutable is '$DEXT_EXEC', expected 'io.wangan.xvolume.dext'"

    DEXT_PKG_TYPE=$(plutil -extract CFBundlePackageType raw -o - "$DEXT_PLIST" 2>/dev/null || true)
    [ "$DEXT_PKG_TYPE" = "DEXT" ] \
        || die "Embedded DriverKit dext CFBundlePackageType is '$DEXT_PKG_TYPE', expected 'DEXT'"

    DEXT_BIN="$DEXT_DIR/$DEXT_EXEC"
    [ -f "$DEXT_BIN" ] || die "Embedded DriverKit dext binary missing: $DEXT_BIN"
    [ -x "$DEXT_BIN" ] || die "Embedded DriverKit dext binary is not executable (+x): $DEXT_BIN"
    DEXT_ARCHS=$(lipo -archs "$DEXT_BIN" 2>/dev/null || true)
    [ "$DEXT_ARCHS" = "arm64e" ] \
        || die "Embedded DriverKit dext binary architectures are '$DEXT_ARCHS', expected 'arm64e' ($DEXT_BIN)"

    echo "  ok  Embedded DriverKit dext: $DEXT_REL/$DEXT_EXEC (arch=$DEXT_ARCHS, id=$DEXT_BUNDLE_ID)"
else
    [ "$BUNDLE_PROGRAM" = "Contents/MacOS/xvold" ] \
        || die "LaunchDaemon BundleProgram is '$BUNDLE_PROGRAM', expected 'Contents/MacOS/xvold'"
    DAEMON_BIN="$APP_BUNDLE/Contents/MacOS/xvold"
    [ -f "$DAEMON_BIN" ] || die "Embedded daemon executable missing: $DAEMON_BIN"
    [ -x "$DAEMON_BIN" ] || die "Embedded daemon executable is not executable (+x): $DAEMON_BIN"
fi

[ -x "$APP_BUNDLE/$BUNDLE_PROGRAM" ] \
    || die "LaunchDaemon BundleProgram target is not executable: $APP_BUNDLE/$BUNDLE_PROGRAM"
echo "  ok  Embedded daemon: $BUNDLE_PROGRAM (Label=$DAEMON_LABEL)"

# Run TN3125, entitlement, provisioning-profile, and signature verification
"${PYTHON3_BIN:-/usr/bin/python3}" - "$APP_BUNDLE" "$DRIVERKIT_MODE" "$DRIVERKIT_TEAM_PINNED" "$REQUIRE_SIGNED" "$EXPECTED_TEAM_ID" "$EXPECTED_APPLE_DEV_SHA1" "$BUNDLE_PROGRAM" <<'PY'
from __future__ import annotations
import datetime
import hashlib
import os
import plistlib
import re
import subprocess
import sys
from typing import Optional, Tuple

app_bundle = sys.argv[1]
driverkit_mode = sys.argv[2] == "1"
driverkit_team_pinned = sys.argv[3] == "1"
require_signed = sys.argv[4] == "1"
expected_team_id = sys.argv[5].strip()
expected_apple_dev_sha1 = sys.argv[6].strip().lower()
bundle_program = sys.argv[7].strip()

ALLOWED_XPC_CLIENTS = ("io.wangan.xvolume", "io.wangan.xvolume.fsext")
DEXT_BUNDLE_ID = "io.wangan.xvolume.dext"
DAEMON_BUNDLE_ID = "io.wangan.xvolume.daemon"
FSKIT_BUNDLE_ID = "io.wangan.xvolume.fsext"
APP_BUNDLE_ID = "io.wangan.xvolume"
DOCK_BUNDLE_ID = "io.wangan.xvolume.docktile"

def die(msg: str) -> None:
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(1)

def extract_entitlements(path: str) -> dict:
    res = subprocess.run(
        ["codesign", "-d", "--entitlements", ":-", path],
        capture_output=True,
    )
    if res.returncode != 0 or not res.stdout.strip():
        return {}
    try:
        data = plistlib.loads(res.stdout)
        return data if isinstance(data, dict) else {}
    except Exception as exc:
        die(f"Failed to parse signed entitlements on {path}: {exc}")
        return {}

def inspect_codesign_dv(path: str) -> Tuple[bool, dict]:
    res = subprocess.run(
        ["codesign", "-dv", "--verbose=4", path],
        capture_output=True,
        text=True,
    )
    combined = (res.stdout or "") + "\n" + (res.stderr or "")
    if res.returncode != 0 or "code object is not signed at all" in combined:
        return False, {}
    info = {"raw": combined}
    for line in combined.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            info.setdefault(k.strip(), v.strip())
    return True, info

def extract_leaf_sha1(path: str) -> str:
    import tempfile
    abs_path = os.path.abspath(path)
    with tempfile.TemporaryDirectory() as tmp:
        res = subprocess.run(
            ["codesign", "-d", "--extract-certificates", abs_path],
            cwd=tmp,
            capture_output=True,
        )
        cert0 = os.path.join(tmp, "codesign0")
        if res.returncode != 0 or not os.path.isfile(cert0):
            return ""
        with open(cert0, "rb") as f:
            return hashlib.sha1(f.read()).hexdigest().lower()

def decode_profile(profile_path: str) -> dict:
    if not os.path.isfile(profile_path):
        die(f"Provisioning profile missing: {profile_path}")
    res = subprocess.run(
        ["/usr/bin/security", "cms", "-D", "-i", profile_path],
        capture_output=True,
    )
    if res.returncode != 0 or not res.stdout:
        die(f"security cms -D failed on provisioning profile: {profile_path}")
    try:
        pl = plistlib.loads(res.stdout)
        if not isinstance(pl, dict):
            die(f"Decoded provisioning profile is not a dictionary: {profile_path}")
        return pl
    except Exception as exc:
        die(f"Failed to parse decoded provisioning profile {profile_path}: {exc}")
        return {}

def check_no_forbidden_driverkit_keys(ent: dict, context: str, allow_dext_allow_any: bool = False) -> None:
    if "com.apple.developer.driverkit.allow-any-userclient-access" in ent and not allow_dext_allow_any:
        die(f"{context} contains forbidden entitlement 'com.apple.developer.driverkit.allow-any-userclient-access'")
    if "com.apple.developer.driverkit.communicates-with-drivers" in ent:
        die(
            f"{context} contains iPadOS entitlement 'com.apple.developer.driverkit.communicates-with-drivers', "
            f"which cannot substitute for macOS 'com.apple.developer.driverkit.userclient-access'"
        )

# 1. Always enforce TN3125 on bare Contents/MacOS/xvold (even on unsigned/ad-hoc/partial builds)
bare_daemon = os.path.join(app_bundle, "Contents/MacOS/xvold")
if os.path.exists(bare_daemon):
    bare_ents = extract_entitlements(bare_daemon)
    check_no_forbidden_driverkit_keys(bare_ents, bare_daemon)
    if "com.apple.developer.driverkit.userclient-access" in bare_ents:
        die(
            f"TN3125 violation: standalone Mach-O tool '{bare_daemon}' claims restricted entitlement "
            f"'com.apple.developer.driverkit.userclient-access' without an app-like bundle wrapper "
            f"and Contents/embedded.provisionprofile"
        )

# 2. If DriverKit mode, verify Info.plist IOServiceDEXTEntitlements on embedded dext
if driverkit_mode:
    dext_plist_path = os.path.join(
        app_bundle,
        "Contents/Library/SystemExtensions/io.wangan.xvolume.dext.dext/Info.plist",
    )
    with open(dext_plist_path, "rb") as f:
        dext_info = plistlib.load(f)
    personalities = dext_info.get("IOKitPersonalities", {})
    ctrl = personalities.get("xVolumeController", {})
    uc_props = ctrl.get("UserClientProperties", {})
    dext_ents_decl = uc_props.get("IOServiceDEXTEntitlements")
    if driverkit_team_pinned:
        expected_team_decl = [
            "com.apple.developer.team-identifier",
            "com.apple.application-identifier",
        ]
        if dext_ents_decl != expected_team_decl:
            die(
                f"Embedded team-pinned dext Info.plist IOServiceDEXTEntitlements is {dext_ents_decl!r}, "
                f"expected {expected_team_decl!r}"
            )
        if dext_info.get("XVolumeDriverKitAuthMode") != "team-pinned":
            die(
                f"Embedded team-pinned dext Info.plist missing XVolumeDriverKitAuthMode='team-pinned' "
                f"(got {dext_info.get('XVolumeDriverKitAuthMode')!r})"
            )
    else:
        if dext_ents_decl != ["com.apple.developer.driverkit.userclient-access"]:
            die(
                f"Embedded dext Info.plist IOServiceDEXTEntitlements is {dext_ents_decl!r}, "
                f"expected ['com.apple.developer.driverkit.userclient-access']"
            )

# 3. Check whether any restricted entitlement or embedded.provisionprofile is present,
#    or if --require-signed was explicitly requested.
daemon_exec_path = os.path.join(app_bundle, bundle_program)
daemon_ents = extract_entitlements(daemon_exec_path)
app_ents = extract_entitlements(app_bundle)
fskit_path = os.path.join(app_bundle, "Contents/Extensions/xVolumeFSExtension.appex")
fskit_ents = extract_entitlements(fskit_path)
dext_path = os.path.join(app_bundle, "Contents/Library/SystemExtensions/io.wangan.xvolume.dext.dext")
dext_ents = extract_entitlements(dext_path) if driverkit_mode and os.path.exists(dext_path) else {}

for ent_dict, label, allow_any_here in [
    (app_ents, "Container App", False),
    (fskit_ents, "FSKit Extension", False),
    (daemon_ents, f"Daemon ({bundle_program})", False),
    (dext_ents, "DriverKit Dext", driverkit_team_pinned),
]:
    check_no_forbidden_driverkit_keys(ent_dict, label, allow_dext_allow_any=allow_any_here)

# If the daemon claims userclient-access, it MUST be packaged as the app-like daemon bundle
# with Contents/embedded.provisionprofile (even if --require-signed was not passed!).
if "com.apple.developer.driverkit.userclient-access" in daemon_ents:
    if not driverkit_mode or bundle_program != "Contents/Helpers/io.wangan.xvolume.daemon.app/Contents/MacOS/xvold":
        die(
            f"TN3125 violation: daemon caller '{bundle_program}' claims 'com.apple.developer.driverkit.userclient-access' "
            f"outside 'Contents/Helpers/io.wangan.xvolume.daemon.app'"
        )
    allowed = daemon_ents.get("com.apple.developer.driverkit.userclient-access")
    if allowed != [DEXT_BUNDLE_ID]:
        die(
            f"Daemon 'com.apple.developer.driverkit.userclient-access' is {allowed!r}, "
            f"expected [{DEXT_BUNDLE_ID!r}]"
        )
    daemon_bundle_dir = os.path.join(app_bundle, "Contents/Helpers/io.wangan.xvolume.daemon.app")
    daemon_prof = os.path.join(daemon_bundle_dir, "Contents/embedded.provisionprofile")
    if not os.path.isfile(daemon_prof):
        die(
            f"TN3125 violation: daemon bundle '{daemon_bundle_dir}' claims restricted "
            f"'com.apple.developer.driverkit.userclient-access' without '{daemon_prof}'"
        )

if not require_signed:
    sys.exit(0)

print("=== Verifying code signatures, provisioning profiles, and entitlements ===")

# 4. Full strict signature verification (--require-signed)
verify_cmd = ["codesign", "--verify", "--deep", "--strict", "--verbose=2", app_bundle]
res = subprocess.run(verify_cmd, capture_output=True, text=True)
if res.returncode != 0:
    die(f"codesign --verify --deep --strict failed on {app_bundle}:\n{res.stdout}\n{res.stderr}")

# Ensure Release daemon does not contain the #if DEBUG XPC-authorization bypass string
with open(daemon_exec_path, "rb") as f:
    daemon_bytes = f.read()
if b"Never ship this binary" in daemon_bytes:
    die(f"Daemon binary '{daemon_exec_path}' contains the DEBUG XPC-authorization bypass ('Never ship this binary')")
print("  ok  daemon binary has no DEBUG XPC-authorization bypass")

signed, app_cs_info = inspect_codesign_dv(app_bundle)
if not signed:
    die(f"Container App is not code-signed: {app_bundle}")

team_id = app_cs_info.get("TeamIdentifier", "")
if team_id in ("", "not set"):
    team_id = ""
if expected_team_id:
    if team_id != expected_team_id:
        die(f"Container App TeamIdentifier is '{team_id}', expected '{expected_team_id}'")
if not team_id or not re.fullmatch(r"[A-Z0-9]{10}", team_id):
    die(f"Invalid TeamIdentifier on signed bundle: '{team_id}'")

def validate_bundle_profile(
    bundle_dir: str,
    profile_rel: str,
    expected_bundle_id: str,
    label: str,
    signed_ents: dict,
    required_bool_keys: Tuple[str, ...] = (),
    required_userclient_dext: Optional[str] = None,
    allow_dext_allow_any: bool = False,
    forbid_userclient_access: bool = False,
    require_device_bound_dev: bool = False,
) -> None:
    prof_path = os.path.join(bundle_dir, profile_rel)
    if not os.path.isfile(prof_path):
        die(f"{label} is missing embedded provisioning profile: {prof_path}")
    prof = decode_profile(prof_path)

    teams = prof.get("TeamIdentifier", [])
    prof_team = teams[0] if isinstance(teams, list) and teams else ""
    if prof_team != team_id:
        die(f"{label} profile TeamIdentifier is {prof_team!r}, expected {team_id!r} ({prof_path})")

    exp = prof.get("ExpirationDate")
    if isinstance(exp, datetime.datetime):
        now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
        exp_naive = exp.replace(tzinfo=None)
        if exp_naive <= now:
            die(f"{label} provisioning profile is expired ({exp.isoformat()}): {prof_path}")

    prof_ents = prof.get("Entitlements", {})
    if not isinstance(prof_ents, dict):
        die(f"{label} provisioning profile has invalid Entitlements dictionary: {prof_path}")
    check_no_forbidden_driverkit_keys(
        prof_ents,
        f"{label} provisioning profile ({prof_path})",
        allow_dext_allow_any=allow_dext_allow_any,
    )
    if forbid_userclient_access:
        if "com.apple.developer.driverkit.userclient-access" in prof_ents:
            die(f"{label} team-pinned profile unexpectedly includes userclient-access ({prof_path})")
        if "com.apple.developer.driverkit.userclient-access" in signed_ents:
            die(f"{label} team-pinned signature must not self-assert userclient-access")
    if require_device_bound_dev:
        if not prof.get("ProvisionedDevices") or prof.get("ProvisionsAllDevices") is True:
            die(f"{label} team-pinned profile must be a device-bound macOS Development profile ({prof_path})")

    expected_app_id = f"{team_id}.{expected_bundle_id}"
    got_app_id = prof_ents.get("com.apple.application-identifier") or prof_ents.get("application-identifier")
    if got_app_id != expected_app_id:
        die(
            f"{label} provisioning profile application-identifier is {got_app_id!r}, "
            f"expected {expected_app_id!r} ({prof_path})"
        )

    # Verify the bundle's signing leaf certificate is authorized by the profile's DeveloperCertificates
    leaf_sha1 = extract_leaf_sha1(bundle_dir)
    if not leaf_sha1:
        die(f"Could not extract signing leaf certificate from {label} ({bundle_dir})")
    prof_certs = [
        hashlib.sha1(c).hexdigest().lower()
        for c in prof.get("DeveloperCertificates", [])
        if isinstance(c, (bytes, bytearray))
    ]
    if leaf_sha1 not in prof_certs:
        die(
            f"{label} signing certificate SHA-1 ({leaf_sha1}) is not in provisioning profile "
            f"DeveloperCertificates ({prof_certs}) ({prof_path})"
        )

    for k in required_bool_keys:
        val = prof_ents.get(k)
        if val is not True or type(val) is not bool:
            die(f"{label} provisioning profile does not authorize boolean {k}=true (got {val!r}) ({prof_path})")
        sig_val = signed_ents.get(k)
        if sig_val is not True or type(sig_val) is not bool:
            die(f"{label} signed entitlements missing boolean {k}=true (got {sig_val!r})")

    if required_userclient_dext is not None:
        uc_key = "com.apple.developer.driverkit.userclient-access"
        prof_uc = prof_ents.get(uc_key)
        if prof_uc != [required_userclient_dext]:
            die(
                f"{label} provisioning profile ({prof_path}, UUID={prof.get('UUID')}) for {expected_app_id} "
                f"must authorize exact {uc_key}=[{required_userclient_dext!r}] (got {prof_uc!r})"
            )
        sig_uc = signed_ents.get(uc_key)
        if sig_uc != [required_userclient_dext]:
            die(
                f"{label} signed entitlements must carry exact {uc_key}=[{required_userclient_dext!r}], "
                f"got {sig_uc!r}"
            )

    sig_app_id = signed_ents.get("com.apple.application-identifier") or signed_ents.get("application-identifier")
    if sig_app_id != expected_app_id:
        die(
            f"{label} signed entitlements application-identifier is {sig_app_id!r}, "
            f"expected {expected_app_id!r}"
        )
    sig_team = signed_ents.get("com.apple.developer.team-identifier")
    if sig_team != team_id:
        die(
            f"{label} signed entitlements com.apple.developer.team-identifier is {sig_team!r}, "
            f"expected {team_id!r}"
        )

    print(f"  ok  {label} provisioning profile & entitlements verified ({expected_app_id}, UUID={prof.get('UUID')})")

app_req_bools = ("com.apple.developer.system-extension.install",) if (
    driverkit_mode or app_ents.get("com.apple.developer.system-extension.install") is True
) else ()
validate_bundle_profile(
    app_bundle,
    "Contents/embedded.provisionprofile",
    APP_BUNDLE_ID,
    "Container App",
    app_ents,
    required_bool_keys=app_req_bools,
)

validate_bundle_profile(
    fskit_path,
    "Contents/embedded.provisionprofile",
    FSKIT_BUNDLE_ID,
    "FSKit Extension",
    fskit_ents,
    required_bool_keys=("com.apple.developer.fskit.fsmodule",),
)

if driverkit_mode:
    daemon_bundle_dir = os.path.join(app_bundle, "Contents/Helpers/io.wangan.xvolume.daemon.app")
    if driverkit_team_pinned:
        validate_bundle_profile(
            dext_path,
            "embedded.provisionprofile",
            DEXT_BUNDLE_ID,
            "DriverKit Dext (Team-Pinned)",
            dext_ents,
            required_bool_keys=(
                "com.apple.developer.driverkit",
                "com.apple.developer.driverkit.family.scsicontroller",
                "com.apple.developer.driverkit.allow-any-userclient-access",
                "get-task-allow",
            ),
            allow_dext_allow_any=True,
            require_device_bound_dev=True,
        )
        validate_bundle_profile(
            daemon_bundle_dir,
            "Contents/embedded.provisionprofile",
            DAEMON_BUNDLE_ID,
            "App-like Daemon Bundle (Team-Pinned)",
            daemon_ents,
            forbid_userclient_access=True,
            require_device_bound_dev=True,
        )
        with open(os.path.join(dext_path, "Info.plist"), "rb") as f:
            signed_dext_info = plistlib.load(f)
        if signed_dext_info.get("XVolumeDriverKitTeamIdentifier") != team_id:
            die(
                f"Team-pinned dext Info.plist XVolumeDriverKitTeamIdentifier is "
                f"{signed_dext_info.get('XVolumeDriverKitTeamIdentifier')!r}, expected {team_id!r}"
            )
        expected_client = f"{team_id}.{DAEMON_BUNDLE_ID}"
        if signed_dext_info.get("XVolumeDriverKitClientIdentifier") != expected_client:
            die(
                f"Team-pinned dext Info.plist XVolumeDriverKitClientIdentifier is "
                f"{signed_dext_info.get('XVolumeDriverKitClientIdentifier')!r}, expected {expected_client!r}"
            )
    else:
        validate_bundle_profile(
            dext_path,
            "embedded.provisionprofile",
            DEXT_BUNDLE_ID,
            "DriverKit Dext",
            dext_ents,
            required_bool_keys=(
                "com.apple.developer.driverkit",
                "com.apple.developer.driverkit.family.scsicontroller",
            ),
        )
        validate_bundle_profile(
            daemon_bundle_dir,
            "Contents/embedded.provisionprofile",
            DAEMON_BUNDLE_ID,
            "App-like Daemon Bundle",
            daemon_ents,
            required_userclient_dext=DEXT_BUNDLE_ID,
        )

# 4b. Enforce Hardened Runtime (flags=runtime) across all signed executables/bundles
dock_path = os.path.join(app_bundle, "Contents/PlugIns/xVolume Dock.docktileplugin")
runtime_targets = [
    (app_bundle, "Container App"),
    (fskit_path, "FSKit Extension"),
    (dock_path, "DockTilePlugin"),
    (daemon_exec_path, f"Daemon ({bundle_program})"),
]
if driverkit_mode:
    runtime_targets.append((dext_path, "DriverKit Dext"))
for target_path, target_label in runtime_targets:
    is_signed, cs_info = inspect_codesign_dv(target_path)
    if not is_signed:
        die(f"{target_label} is not code-signed: {target_path}")
    raw_cs = cs_info.get("raw", "")
    if not re.search(r"flags=0x[0-9a-fA-F]+\([^)]*\bruntime\b", raw_cs):
        die(f"{target_label} does not have Hardened Runtime enabled (flags=runtime): {target_path}")
print("  ok  Hardened Runtime (flags=runtime) verified on all signed components")

# 5. Verify XPC ClientAuthorization requirement against signed App, FSKit Extension, and Daemon
daemon_info_plist_path = (
    os.path.join(app_bundle, "Contents/Helpers/io.wangan.xvolume.daemon.app/Contents/Info.plist")
    if driverkit_mode
    else os.path.join(app_bundle, "Contents/Info.plist")
)
with open(daemon_info_plist_path, "rb") as f:
    daemon_info_plist = plistlib.load(f)

pinned_dev_sha1 = str(daemon_info_plist.get("XVolumeAppleDevelopmentCertificateSHA1", "")).strip().lower()
daemon_leaf_sha1 = extract_leaf_sha1(daemon_exec_path)
if not daemon_leaf_sha1:
    die(f"Could not extract leaf certificate SHA-1 from daemon executable: {daemon_exec_path}")

if expected_apple_dev_sha1 and pinned_dev_sha1 != expected_apple_dev_sha1:
    die(
        f"Daemon Info.plist XVolumeAppleDevelopmentCertificateSHA1 is '{pinned_dev_sha1}', "
        f"expected '{expected_apple_dev_sha1}'"
    )

dev_id_oid_req = (
    f'anchor apple generic '
    f'and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ '
    f'and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ '
    f'and certificate leaf[subject.OU] = "{team_id}"'
)

if pinned_dev_sha1:
    if not re.fullmatch(r"[0-9a-f]{40}", pinned_dev_sha1):
        die(f"Invalid XVolumeAppleDevelopmentCertificateSHA1 in {daemon_info_plist_path}: '{pinned_dev_sha1}'")
    if pinned_dev_sha1 != daemon_leaf_sha1:
        die(
            f"Pinned XVolumeAppleDevelopmentCertificateSHA1 ('{pinned_dev_sha1}') in {daemon_info_plist_path} "
            f"does not match daemon signature leaf SHA-1 ('{daemon_leaf_sha1}')"
        )
    if driverkit_team_pinned and daemon_info_plist.get("XVolumeDriverKitAuthMode") != "team-pinned":
        die(
            f"Team-pinned daemon Info.plist must stamp XVolumeDriverKitAuthMode='team-pinned' "
            f"(got {daemon_info_plist.get('XVolumeDriverKitAuthMode')!r})"
        )
    # Mutual exclusion: a Developer ID build must never carry XVolumeAppleDevelopmentCertificateSHA1.
    dev_id_probe = subprocess.run(
        ["codesign", "-v", f"-R={dev_id_oid_req}", app_bundle],
        capture_output=True,
        text=True,
    )
    if dev_id_probe.returncode == 0:
        die(
            f"Developer ID signed bundle '{app_bundle}' unexpectedly carries "
            f"XVolumeAppleDevelopmentCertificateSHA1='{pinned_dev_sha1}' in {daemon_info_plist_path}"
        )
    xpc_req = (
        f'anchor apple generic '
        f'and certificate leaf = H"{pinned_dev_sha1}" '
        f'and certificate leaf[subject.OU] = "{team_id}" '
        f'and (identifier "{APP_BUNDLE_ID}" or identifier "{FSKIT_BUNDLE_ID}")'
    )
    req_mode = f"Apple Development pinned leaf={pinned_dev_sha1} team={team_id}"
else:
    if driverkit_team_pinned:
        die("--driverkit-team-pinned requires Apple Development signing with XVolumeAppleDevelopmentCertificateSHA1 (never Developer ID)")
    xpc_req = (
        f'{dev_id_oid_req} '
        f'and (identifier "{APP_BUNDLE_ID}" or identifier "{FSKIT_BUNDLE_ID}")'
    )
    req_mode = f"Developer ID team={team_id}"
    # Verify non-client executables (Daemon and DockTilePlugin) are also Developer ID signed
    # with their expected identifiers and TeamIdentifier.
    for comp_path, comp_id, comp_label in [
        (daemon_exec_path, DAEMON_BUNDLE_ID, "Daemon executable"),
        (dock_path, DOCK_BUNDLE_ID, "DockTilePlugin"),
    ]:
        comp_req = f'{dev_id_oid_req} and identifier "{comp_id}"'
        r = subprocess.run(["codesign", "-v", f"-R={comp_req}", comp_path], capture_output=True, text=True)
        if r.returncode != 0:
            die(
                f"{comp_label} failed Developer ID signature verification ({comp_req}):\n"
                f"{r.stdout}\n{r.stderr}"
            )

for client_path, client_label in [
    (app_bundle, "Container App"),
    (fskit_path, "FSKit Extension"),
]:
    r = subprocess.run(["codesign", "-v", f"-R={xpc_req}", client_path], capture_output=True, text=True)
    if r.returncode != 0:
        die(
            f"{client_label} failed to satisfy daemon XPC ClientAuthorization requirement ({req_mode}):\n"
            f"Requirement: {xpc_req}\n{r.stdout}\n{r.stderr}"
        )

# Negative check: the daemon itself (identifier io.wangan.xvolume.daemon) and DockTilePlugin
# must NOT satisfy the XPC client requirement (only App and FSKit extension are allowed XPC clients).
for non_client_path, non_client_label in [
    (daemon_exec_path, "Daemon executable (non-client)"),
    (dock_path, "DockTilePlugin (non-client)"),
]:
    r = subprocess.run(["codesign", "-v", f"-R={xpc_req}", non_client_path], capture_output=True, text=True)
    if r.returncode == 0:
        die(f"XPC requirement unexpectedly accepted non-client {non_client_label} ({non_client_path})")

print(f"  ok  XPC ClientAuthorization requirement verified ({req_mode})")
PY

echo "=== Bundle verification PASSED ==="
