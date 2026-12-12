#!/usr/bin/env bash
# One-command local build, sign, and deploy of "xVolume.app" to /Applications.
#
# Defaults to the dual-backend DriverKit + FSKit Apple Development bundle when
# matching Apple Development identity & provisioning profiles exist on this Mac:
#   1. If `io.wangan.xvolume.daemon` profile carries approved
#      `com.apple.developer.driverkit.userclient-access = ["io.wangan.xvolume.dext"]`,
#      builds with `--driverkit-auth production`.
#   2. Else if `io.wangan.xvolume.dext` development profile carries
#      `com.apple.developer.driverkit.allow-any-userclient-access = true`
#      (device-bound + get-task-allow), builds with `--driverkit-auth team-pinned`
#      (and `--allow-27-2-databuffer` automatically on macOS 27.0–27.2), enabling
#      DriverKit with SIP ON and zero CLI commands.
#   3. Else falls back cleanly to Apple Development FSKit (or personal-signed with
#      `--personal`) and prints the exact one-step portal hint to enable DriverKit.
#
# Usage:
#   scripts/deploy-local.sh [--force] [--fskit-only] [--personal] [--profiles-dir <dir>]

set -euo pipefail

cd "$(dirname "$0")/.."
REPO="$PWD"

FORCE_DEPLOY=0
FSKIT_ONLY=0
USE_PERSONAL=0
PROFILES_DIR="${XVOLUME_PROFILES_DIR:-$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles}"

while [ $# -gt 0 ]; do
    case "$1" in
        --force)
            FORCE_DEPLOY=1
            shift
            ;;
        --fskit-only)
            FSKIT_ONLY=1
            shift
            ;;
        --personal)
            USE_PERSONAL=1
            shift
            ;;
        --profiles-dir)
            PROFILES_DIR="${2:?--profiles-dir requires a directory path}"
            shift 2
            ;;
        *)
            echo "Usage: $0 [--force] [--fskit-only] [--personal] [--profiles-dir <dir>]" >&2
            exit 2
            ;;
    esac
done

APP_NAME="xVolume"
DEST_APP="/Applications/$APP_NAME.app"
STAGING_OUT="$REPO/build/local-deploy-stage"

# Guard against overwriting /Applications/xVolume.app while live iSCSI/NVMe
# FSKit or DriverKit volumes are mounted.
if [ "$FORCE_DEPLOY" -eq 0 ]; then
    ACTIVE_MOUNTS=$(mount 2>/dev/null | grep -E '^(iscsi|nvme)://' || true)
    if [ -n "$ACTIVE_MOUNTS" ]; then
        echo "ERROR: Refusing to overwrite $DEST_APP while active FSKit volumes are mounted:" >&2
        printf '%s\n' "$ACTIVE_MOUNTS" >&2
        echo "Unmount them cleanly first, or pass --force." >&2
        exit 1
    fi
    if [ -x "$DEST_APP/Contents/MacOS/$APP_NAME" ]; then
        DK_ACTIVE=$("$DEST_APP/Contents/MacOS/$APP_NAME" --cli driverkit-status --timeout 3 2>/dev/null \
            | /usr/bin/python3 -c 'import json,sys; d=json.load(sys.stdin); a=d.get("activeAttachment"); print(a.get("targetIQN","") if a else "")' 2>/dev/null || true)
        if [ -n "$DK_ACTIVE" ]; then
            echo "ERROR: Refusing to overwrite $DEST_APP while DriverKit volume '$DK_ACTIVE' is attached." >&2
            echo "Eject it in xVolume first, or pass --force." >&2
            exit 1
        fi
    fi
fi

# Auto-discover full Xcode with DriverKit.platform if active DEVELOPER_DIR is CLT.
if ! xcodebuild -version >/dev/null 2>&1; then
    shopt -s nullglob
    XCODE_CANDS=(
        "${XVOLUME_DEVELOPER_DIR:-}"
        "/Applications/Xcode.app/Contents/Developer"
        /Applications/Xcode*.app/Contents/Developer
        "$HOME"/Applications/Xcode*.app/Contents/Developer
        "$HOME"/.local/share/*/toolchains/*/Xcode*.app/Contents/Developer
    )
    shopt -u nullglob
    while IFS= read -r spotlight_app; do
        [ -n "$spotlight_app" ] && XCODE_CANDS+=("$spotlight_app/Contents/Developer")
    done < <(mdfind 'kMDItemCFBundleIdentifier == "com.apple.dt.Xcode"' 2>/dev/null || true)
    for cand in "${XCODE_CANDS[@]}"; do
        if [ -n "$cand" ] && [ -d "$cand/Platforms/DriverKit.platform" ] && DEVELOPER_DIR="$cand" xcodebuild -version >/dev/null 2>&1; then
            export DEVELOPER_DIR="$cand"
            echo "Using Xcode toolchain: $DEVELOPER_DIR"
            break
        fi
    done
fi

SRC_APP=""
DEPLOY_MODE=""

if [ "$USE_PERSONAL" -eq 1 ]; then
    echo "=== 1. Building & Signing $APP_NAME.app with Personal Certificate (FSKit) ==="
    ./scripts/build-app-personal-signed.sh "$REPO/build/personal-signed"
    SRC_APP="$REPO/build/personal-signed/$APP_NAME.app"
    DEPLOY_MODE="personal-fskit"
else
    # Inspect Apple Development signing identity & available xVolume profiles.
    EVAL_OUT=$(/usr/bin/python3 - "$PROFILES_DIR" "$FSKIT_ONLY" <<'PY'
import datetime, glob, hashlib, json, os, plistlib, re, subprocess, sys

profiles_dir = sys.argv[1]
fskit_only = sys.argv[2] == "1"

identities = subprocess.check_output(
    ["/usr/bin/security", "find-identity", "-v", "-p", "codesigning"], text=True
)
dev_shas = [
    m.group(1).lower()
    for m in re.finditer(r'([0-9A-Fa-f]{40})\s+"Apple Development:[^"]+"', identities)
]
if not dev_shas:
    print(json.dumps({"mode": "personal"}))
    sys.exit(0)

# Extract the real Team ID from each Apple Development certificate's OU field
# (the parenthesized ID in CN is the individual Member ID, NOT the Team ID).
pem_blob = subprocess.check_output(
    ["/usr/bin/security", "find-certificate", "-a", "-c", "Apple Development", "-p"],
    text=True,
)
sha_to_team = {}
for pem in re.findall(r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", pem_blob, re.S):
    info = subprocess.check_output(
        ["/usr/bin/openssl", "x509", "-noout", "-fingerprint", "-sha1", "-subject"],
        input=pem,
        text=True,
    )
    fp_m = re.search(r"SHA1 Fingerprint=([0-9A-Fa-f:]+)", info)
    ou_m = re.search(r"(?:^|[/,\s])OU\s*=\s*([A-Z0-9]{10})(?:$|[/,\s])", info)
    if fp_m and ou_m:
        fp = fp_m.group(1).replace(":", "").lower()
        sha_to_team[fp] = ou_m.group(1)

candidates = [(s, sha_to_team[s]) for s in dev_shas if s in sha_to_team]
if not candidates:
    print(json.dumps({"mode": "personal"}))
    sys.exit(0)

now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
search_dirs = [profiles_dir]
dl = os.path.expanduser("~/Downloads")
if os.path.isdir(dl) and os.path.realpath(dl) != os.path.realpath(profiles_dir):
    search_dirs.append(dl)

def evaluate_candidate(sha1, team):
    by_bid = {}
    for d in search_dirs:
        if not os.path.isdir(d):
            continue
        for p in sorted(glob.glob(os.path.join(d, "*.provisionprofile"))):
            res = subprocess.run(["/usr/bin/security", "cms", "-D", "-i", p], capture_output=True)
            if res.returncode != 0 or not res.stdout:
                continue
            try:
                pl = plistlib.loads(res.stdout)
            except Exception:
                continue
            if pl.get("TeamIdentifier") != [team]:
                continue
            exp = pl.get("ExpirationDate")
            if isinstance(exp, datetime.datetime) and exp.replace(tzinfo=None) <= now:
                continue
            ents = pl.get("Entitlements", {})
            full_id = ents.get("com.apple.application-identifier") or ents.get("application-identifier") or ""
            if not full_id.startswith(f"{team}.io.wangan.xvolume"):
                continue
            certs = [hashlib.sha1(c).hexdigest().lower() for c in pl.get("DeveloperCertificates", [])]
            if sha1 not in certs:
                continue
            bid = full_id[len(team) + 1:]
            by_bid.setdefault(bid, []).append((p, pl, ents))

    def pick(bid, pred=None):
        cands = by_bid.get(bid, [])
        if pred:
            cands = [c for c in cands if pred(c[1], c[2])]
        if not cands:
            return None
        cands.sort(key=lambda c: c[1].get("ExpirationDate").timestamp() if isinstance(c[1].get("ExpirationDate"), datetime.datetime) else 0, reverse=True)
        return cands[0]

    app = pick("io.wangan.xvolume", lambda pl, e: e.get("com.apple.developer.system-extension.install") is True)
    fskit = pick("io.wangan.xvolume.fsext", lambda pl, e: e.get("com.apple.developer.fskit.fsmodule") is True)
    dext_prod = pick("io.wangan.xvolume.dext", lambda pl, e: e.get("com.apple.developer.driverkit") is True and e.get("com.apple.developer.driverkit.family.scsicontroller") is True and "com.apple.developer.driverkit.allow-any-userclient-access" not in e)
    dext_team_pinned = pick("io.wangan.xvolume.dext", lambda pl, e: e.get("com.apple.developer.driverkit") is True and e.get("com.apple.developer.driverkit.family.scsicontroller") is True and e.get("com.apple.developer.driverkit.allow-any-userclient-access") is True and e.get("get-task-allow") is True)
    daemon_prod = pick("io.wangan.xvolume.daemon", lambda pl, e: e.get("com.apple.developer.driverkit.userclient-access") == ["io.wangan.xvolume.dext"])
    daemon_team_pinned = pick("io.wangan.xvolume.daemon", lambda pl, e: "com.apple.developer.driverkit.userclient-access" not in e)

    out = {"team": team, "sha1": sha1}
    if not app or not fskit:
        out["mode"] = "personal"
    elif not fskit_only and dext_prod and daemon_prod:
        out.update({"mode": "driverkit-production", "app": app[0], "fskit": fskit[0], "dext": dext_prod[0], "daemon": daemon_prod[0]})
    elif not fskit_only and dext_team_pinned and daemon_team_pinned:
        out.update({"mode": "driverkit-team-pinned", "app": app[0], "fskit": fskit[0], "dext": dext_team_pinned[0], "daemon": daemon_team_pinned[0]})
    else:
        out.update({"mode": "fskit-apple-development", "app": app[0], "fskit": fskit[0], "hasDextWithoutAllowAny": bool(dext_prod), "hasDaemonTeamPinned": bool(daemon_team_pinned)})
    return out

mode_rank = {"driverkit-production": 3, "driverkit-team-pinned": 2, "fskit-apple-development": 1, "personal": 0}
results = [evaluate_candidate(sha1, team) for sha1, team in candidates]
results.sort(key=lambda r: mode_rank.get(r["mode"], 0), reverse=True)
print(json.dumps(results[0]))
PY
)
    DEPLOY_MODE=$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1])["mode"])' "$EVAL_OUT")
    TEAM_ID=$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("team",""))' "$EVAL_OUT")
    DEV_SHA1=$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("sha1",""))' "$EVAL_OUT")
    APP_PROF=$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("app",""))' "$EVAL_OUT")
    FSKIT_PROF=$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("fskit",""))' "$EVAL_OUT")
    DEXT_PROF=$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("dext",""))' "$EVAL_OUT")
    DAEMON_PROF=$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("daemon",""))' "$EVAL_OUT")

    rm -rf "$STAGING_OUT"
    case "$DEPLOY_MODE" in
        driverkit-production)
            echo "=== 1. Building & Signing Dual-Backend $APP_NAME.app (DriverKit Production + FSKit, Team=$TEAM_ID) ==="
            ./scripts/stage-and-sign-app.sh \
                --backend driverkit \
                --driverkit-auth production \
                --team-id "$TEAM_ID" \
                --signing-identity "$DEV_SHA1" \
                --apple-dev-pin-sha1 "$DEV_SHA1" \
                --app-profile "$APP_PROF" \
                --fskit-profile "$FSKIT_PROF" \
                --dext-profile "$DEXT_PROF" \
                --daemon-profile "$DAEMON_PROF" \
                --output-dir "$STAGING_OUT"
            SRC_APP="$STAGING_OUT/$APP_NAME.app"
            ;;
        driverkit-team-pinned)
            OS_VER=$(sw_vers -productVersion)
            OS_MAJOR=$(printf '%s' "$OS_VER" | cut -d. -f1)
            OS_MINOR=$(printf '%s' "$OS_VER" | cut -d. -f2)
            EXTRA_272=()
            if [ "$OS_MAJOR" -eq 27 ] && [ "$OS_MINOR" -lt 3 ]; then
                EXTRA_272=(--allow-27-2-databuffer)
            fi
            echo "=== 1. Building & Signing Dual-Backend $APP_NAME.app (DriverKit Team-Pinned + FSKit, macOS $OS_VER, Team=$TEAM_ID) ==="
            ./scripts/stage-and-sign-app.sh \
                --backend driverkit \
                --driverkit-auth team-pinned \
                ${EXTRA_272[@]+"${EXTRA_272[@]}"} \
                --team-id "$TEAM_ID" \
                --signing-identity "$DEV_SHA1" \
                --apple-dev-pin-sha1 "$DEV_SHA1" \
                --app-profile "$APP_PROF" \
                --fskit-profile "$FSKIT_PROF" \
                --dext-profile "$DEXT_PROF" \
                --daemon-profile "$DAEMON_PROF" \
                --output-dir "$STAGING_OUT"
            SRC_APP="$STAGING_OUT/$APP_NAME.app"
            ;;
        fskit-apple-development)
            echo "=== 1. Building & Signing $APP_NAME.app (Apple Development FSKit, Team=$TEAM_ID) ==="
            echo "NOTE: DriverKit profile for io.wangan.xvolume.dext does not yet include 'DriverKit Allow Any UserClient (development)'" >&2
            echo "      and io.wangan.xvolume.daemon does not yet include approved 'userclient-access'." >&2
            echo "      Enable 'DriverKit Allow Any UserClient (development)' on io.wangan.xvolume.dext in Apple Developer Portal," >&2
            echo "      regenerate xVolume-DriverKit.provisionprofile, and re-run scripts/deploy-local.sh to unlock default DriverKit." >&2
            ./scripts/stage-and-sign-app.sh \
                --backend fskit \
                --team-id "$TEAM_ID" \
                --signing-identity "$DEV_SHA1" \
                --apple-dev-pin-sha1 "$DEV_SHA1" \
                --app-profile "$APP_PROF" \
                --fskit-profile "$FSKIT_PROF" \
                --output-dir "$STAGING_OUT"
            SRC_APP="$STAGING_OUT/$APP_NAME.app"
            ;;
        *)
            echo "=== 1. Building & Signing $APP_NAME.app with Personal Certificate (FSKit fallback) ==="
            ./scripts/build-app-personal-signed.sh "$REPO/build/personal-signed"
            SRC_APP="$REPO/build/personal-signed/$APP_NAME.app"
            DEPLOY_MODE="personal-fskit"
            ;;
    esac
fi

echo "=== 2. Deploying to $DEST_APP ==="
if pgrep -f "$DEST_APP/Contents/MacOS/$APP_NAME" >/dev/null 2>&1; then
    pkill -f "$DEST_APP/Contents/MacOS/$APP_NAME" || true
    sleep 1
fi

rm -rf "$DEST_APP"
ditto "$SRC_APP" "$DEST_APP"
xattr -cr "$DEST_APP" 2>/dev/null || true

echo "=== 3. Verifying Deployed Application Bundle Signature ==="
codesign --verify --deep --strict --verbose=2 "$DEST_APP"

echo "=== 4. Cleaning Staging Copy & Registering $DEST_APP in LaunchServices ==="
LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
STAGE_DIR="$(dirname "$SRC_APP")"
if [ -x "$LSREG" ] && [ -d "$STAGE_DIR" ]; then
    while IFS= read -r staged_bundle; do
        "$LSREG" -u "$staged_bundle" >/dev/null 2>&1 || true
    done < <(find "$STAGE_DIR" \( -name "*.app" -o -name "*.appex" \) -print 2>/dev/null || true)
fi
case "$STAGE_DIR" in
    "$STAGING_OUT"|"$REPO/build/personal-signed")
        rm -rf "$STAGE_DIR"
        ;;
esac
[ -x "$LSREG" ] && "$LSREG" -f "$DEST_APP" >/dev/null 2>&1 || true

open -g "$DEST_APP" || true
sleep 2

echo "=== Deployment Summary ==="
echo "  Mode:              $DEPLOY_MODE"
echo "  Deployed App:      $DEST_APP"
echo "  Running Process:   $(pgrep -fl "$DEST_APP/Contents/MacOS/$APP_NAME" || echo "launched")"
