#!/usr/bin/env bash
#
# check-signing.sh — Inspect local macOS signing identities, Developer ID
# certificates, and provisioning profiles required for formal distribution,
# notarization, and FSKit extension installation acceptance of xVolume.
#
# Unlike a naive count check, this script validates:
#   1. A valid 10-character Apple Developer Team ID ([A-Z0-9]{10})
#   2. A matching "Developer ID Application: ... (<TEAM_ID>)" identity in Keychain
#   3. A non-expired provisioning profile for <TEAM_ID>.io.wangan.xvolume
#   4. A non-expired provisioning profile for <TEAM_ID>.io.wangan.xvolume.fsext
#      carrying the com.apple.developer.fskit.fsmodule entitlement
#   5. Working notarytool credentials (keychain profile or App Store Connect API key)

set -euo pipefail

cd "$(dirname "$0")/.."

STRICT=0
JSON_OUT=""
CLI_TEAM_ID=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --strict)
            STRICT=1
            shift
            ;;
        --json-output)
            JSON_OUT="$2"
            shift 2
            ;;
        --team-id)
            CLI_TEAM_ID="$2"
            shift 2
            ;;
        *)
            echo "Usage: $0 [--strict] [--team-id <TEAM_ID>] [--json-output <path>]" >&2
            exit 2
            ;;
    esac
done

APP_BUNDLE_ID="io.wangan.xvolume"
FSKIT_BUNDLE_ID="io.wangan.xvolume.fsext"
DEXT_BUNDLE_ID="io.wangan.xvolume.dext"
DAEMON_LABEL="io.wangan.xvolume.daemon"

IDENTITIES_RAW="$(security find-identity -v -p codesigning 2>&1 || true)"
ALL_IDENTITIES_RAW="$(security find-identity -p codesigning 2>&1 || true)"
DEV_ID_APP_COUNT="$(printf '%s\n' "$IDENTITIES_RAW" | grep -c "Developer ID Application" || true)"
APPLE_DEV_COUNT="$(printf '%s\n' "$IDENTITIES_RAW" | grep -c "Apple Development" || true)"
VALID_IDENTITIES_COUNT="$(printf '%s\n' "$IDENTITIES_RAW" | awk '/valid identities found/ {print $1}' | head -n1)"
VALID_IDENTITIES_COUNT="${VALID_IDENTITIES_COUNT:-0}"

PERSONAL_CERT_CN=""
PERSONAL_CERT_SHA1=""
PERSONAL_CERT_FOUND=0
PERSONAL_SIGNED_APP_VERIFIED=0

PERSONAL_LINE="$(printf '%s\n' "$ALL_IDENTITIES_RAW" | grep -E '"xVolume Local Code Signing' | head -n1 || true)"
if [[ -n "$PERSONAL_LINE" ]]; then
    PERSONAL_CERT_SHA1="$(printf '%s\n' "$PERSONAL_LINE" | awk '{print $2}' | tr '[:upper:]' '[:lower:]')"
    PERSONAL_CERT_CN="$(printf '%s\n' "$PERSONAL_LINE" | sed -n 's/.*"\([^"]*\)".*/\1/p')"
    if [[ "$PERSONAL_CERT_SHA1" =~ ^[0-9a-f]{40}$ ]]; then
        PERSONAL_CERT_FOUND=1
    fi
fi

PERSONAL_APP_BUNDLE="${XVOLUME_PERSONAL_APP_BUNDLE:-$PWD/build/personal-signed/xVolume.app}"
if [[ "$PERSONAL_CERT_FOUND" -eq 1 && -d "$PERSONAL_APP_BUNDLE" ]]; then
    PERSONAL_REQ="certificate root = H\"$PERSONAL_CERT_SHA1\" and certificate leaf = H\"$PERSONAL_CERT_SHA1\" and (identifier \"$APP_BUNDLE_ID\" or identifier \"$FSKIT_BUNDLE_ID\")"
    if codesign --verify --deep --strict "$PERSONAL_APP_BUNDLE" >/dev/null 2>&1 \
       && codesign -v -R="$PERSONAL_REQ" "$PERSONAL_APP_BUNDLE" >/dev/null 2>&1 \
       && codesign -v -R="$PERSONAL_REQ" "$PERSONAL_APP_BUNDLE/Contents/Extensions/xVolumeFSExtension.appex" >/dev/null 2>&1; then
        PERSONAL_SIGNED_APP_VERIFIED=1
    fi
fi
PERSONAL_STATUS="INCOMPLETE"
if [[ "$PERSONAL_CERT_FOUND" -eq 1 && "$PERSONAL_SIGNED_APP_VERIFIED" -eq 1 ]]; then
    PERSONAL_STATUS="READY_LOCAL_PERSONAL"
elif [[ "$PERSONAL_CERT_FOUND" -eq 1 ]]; then
    PERSONAL_STATUS="CERT_PRESENT_BUILD_NEEDED"
fi

cert_team_ou() {
    local cn="$1"
    local wanted_sha1="$2"
    local pems
    pems="$(security find-certificate -a -c "$cn" -p 2>/dev/null || true)"
    [[ -n "$pems" ]] || return 1
    printf '%s' "$pems" | /usr/bin/python3 -c '
import base64, hashlib, re, subprocess, sys
wanted_sha1 = sys.argv[1].strip().lower()
pem_data = sys.stdin.read()
blocks = re.findall(r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", pem_data, re.S)
for block in blocks:
    body = "".join(line.strip() for line in block.splitlines() if not line.startswith("-----"))
    try:
        der = base64.b64decode(body)
    except Exception:
        continue
    if hashlib.sha1(der).hexdigest().lower() != wanted_sha1:
        continue
    proc = subprocess.run(
        ["/usr/bin/openssl", "x509", "-inform", "DER", "-noout", "-subject",
         "-nameopt", "sep_multiline,esc_ctrl"],
        input=der, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL
    )
    if proc.returncode != 0:
        continue
    subj = proc.stdout.decode("utf-8", errors="replace")
    for line in subj.splitlines()[1:]:
        m = re.match(r"^\s*OU\s*=\s*([A-Z0-9]{10})\s*$", line)
        if m:
            print(m.group(1))
            sys.exit(0)
sys.exit(1)
' "$wanted_sha1" 2>/dev/null
}

cert_matches_team_ou() {
    local cn="$1"
    local wanted_sha1="$2"
    local wanted_team="$3"
    local ou
    ou="$(cert_team_ou "$cn" "$wanted_sha1" || true)"
    [[ -n "$ou" && "$ou" == "$wanted_team" ]]
}

CONFIGURED_TEAM_ID="${CLI_TEAM_ID:-${XVOLUME_TEAM_ID:-${TEAM_ID:-}}}"
if [[ -z "$CONFIGURED_TEAM_ID" && -f "apps/project.yml" ]]; then
    CONFIGURED_TEAM_ID="$(awk -F'"' '/DEVELOPMENT_TEAM:/ {print $2; exit}' apps/project.yml 2>/dev/null || true)"
fi
if [[ -z "$CONFIGURED_TEAM_ID" ]]; then
    DETECTED_TEAMS="$(printf '%s\n' "$IDENTITIES_RAW" | sed -n 's/.*"Developer ID Application: .* (\([A-Z0-9]\{10\}\))".*/\1/p' | sort -u || true)"
    if [[ "$(printf '%s\n' "$DETECTED_TEAMS" | sed '/^$/d' | wc -l | tr -d ' ')" -eq 1 ]]; then
        CONFIGURED_TEAM_ID="$DETECTED_TEAMS"
    else
        # Genuine Apple Development certificates place the individual member ID in
        # CN ("Apple Development: Name (MEMBERID)") and the 10-char Team ID in the
        # X.509 subject OU field. Auto-detect via DER SHA-1 + X.509 subject OU.
        DETECTED_DEV_TEAMS=""
        while IFS= read -r candidate_line; do
            [[ -n "$candidate_line" ]] || continue
            cand_sha1="$(printf '%s\n' "$candidate_line" | awk '{print $2}' | tr '[:upper:]' '[:lower:]')"
            cand_cn="$(printf '%s\n' "$candidate_line" | sed -n 's/.*"\([^"]*\)".*/\1/p')"
            if [[ "$cand_sha1" =~ ^[0-9a-f]{40}$ && -n "$cand_cn" ]]; then
                cand_ou="$(cert_team_ou "$cand_cn" "$cand_sha1" || true)"
                if [[ "$cand_ou" =~ ^[A-Z0-9]{10}$ ]]; then
                    DETECTED_DEV_TEAMS+="${cand_ou}"$'\n'
                fi
            fi
        done < <(printf '%s\n' "$IDENTITIES_RAW" | grep '"Apple Development:' || true)
        DETECTED_DEV_TEAMS="$(printf '%s' "$DETECTED_DEV_TEAMS" | sed '/^$/d' | sort -u)"
        if [[ "$(printf '%s\n' "$DETECTED_DEV_TEAMS" | sed '/^$/d' | wc -l | tr -d ' ')" -eq 1 ]]; then
            CONFIGURED_TEAM_ID="$DETECTED_DEV_TEAMS"
        fi
    fi
fi

TEAM_ID_VALID=0
if [[ "$CONFIGURED_TEAM_ID" =~ ^[A-Z0-9]{10}$ ]]; then
    TEAM_ID_VALID=1
fi

MATCHING_DEV_ID_CERT=0
MATCHING_DEV_ID_NAME=""
MATCHING_DEV_ID_SHA1=""
MATCHING_APPLE_DEV_CERT=0
MATCHING_APPLE_DEV_NAME=""
MATCHING_APPLE_DEV_SHA1=""
if [[ "$TEAM_ID_VALID" -eq 1 ]]; then
    DEV_ID_LINE="$(printf '%s\n' "$IDENTITIES_RAW" | grep -E "\"Developer ID Application: .* \\($CONFIGURED_TEAM_ID\\)\"" | head -n1 || true)"
    if [[ -n "$DEV_ID_LINE" ]]; then
        MATCHING_DEV_ID_SHA1="$(printf '%s\n' "$DEV_ID_LINE" | awk '{print $2}' | tr '[:upper:]' '[:lower:]')"
        MATCHING_DEV_ID_NAME="$(printf '%s\n' "$DEV_ID_LINE" | sed -n 's/.*"\([^"]*\)".*/\1/p')"
        if [[ -n "$MATCHING_DEV_ID_NAME" ]]; then
            MATCHING_DEV_ID_CERT=1
        fi
    fi
    # Genuine Apple Development certificates place the individual member ID in
    # CN ("Apple Development: Name (MEMBERID)") and the 10-char Team ID in the
    # X.509 subject OU field. Match by exact DER SHA-1 + subject OU first, and
    # only fall back to CN matching when no certificate OU is available (e.g.
    # synthetic stubs), never accepting a cert whose OU names a different team.
    while IFS= read -r candidate_line; do
        [[ -n "$candidate_line" ]] || continue
        cand_sha1="$(printf '%s\n' "$candidate_line" | awk '{print $2}' | tr '[:upper:]' '[:lower:]')"
        cand_cn="$(printf '%s\n' "$candidate_line" | sed -n 's/.*"\([^"]*\)".*/\1/p')"
        if [[ "$cand_sha1" =~ ^[0-9a-f]{40}$ && -n "$cand_cn" ]] \
            && cert_matches_team_ou "$cand_cn" "$cand_sha1" "$CONFIGURED_TEAM_ID"; then
            MATCHING_APPLE_DEV_SHA1="$cand_sha1"
            MATCHING_APPLE_DEV_NAME="$cand_cn"
            MATCHING_APPLE_DEV_CERT=1
            break
        fi
    done < <(printf '%s\n' "$IDENTITIES_RAW" | grep '"Apple Development:' || true)
    if [[ "$MATCHING_APPLE_DEV_CERT" -eq 0 ]]; then
        while IFS= read -r candidate_line; do
            [[ -n "$candidate_line" ]] || continue
            cand_sha1="$(printf '%s\n' "$candidate_line" | awk '{print $2}' | tr '[:upper:]' '[:lower:]')"
            cand_cn="$(printf '%s\n' "$candidate_line" | sed -n 's/.*"\([^"]*\)".*/\1/p')"
            if [[ "$cand_sha1" =~ ^[0-9a-f]{40}$ && -n "$cand_cn" ]]; then
                cand_ou="$(cert_team_ou "$cand_cn" "$cand_sha1" || true)"
                if [[ -z "$cand_ou" ]]; then
                    MATCHING_APPLE_DEV_SHA1="$cand_sha1"
                    MATCHING_APPLE_DEV_NAME="$cand_cn"
                    MATCHING_APPLE_DEV_CERT=1
                    break
                fi
            fi
        done < <(printf '%s\n' "$IDENTITIES_RAW" | grep -E "\"Apple Development: .* \\($CONFIGURED_TEAM_ID\\)\"" || true)
    fi
fi

if [[ -n "${XVOLUME_PROFILES_DIR:-}" ]]; then
    PROFILES_DIRS=("$XVOLUME_PROFILES_DIR")
else
    PROFILES_DIRS=(
        "$HOME/Library/MobileDevice/Provisioning Profiles"
        "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
        "$PWD/packaging/profiles"
    )
fi
PROFILE_COUNT=0
MATCHING_APP_PROFILE=0
MATCHING_APP_SYSEXT_PROFILE=0
MATCHING_FSKIT_PROFILE=0
MATCHING_DEXT_PROFILE=0
MATCHING_DAEMON_PROFILE=0
MATCHING_DAEMON_USERCLIENT_PROFILE=0
APPLE_DEV_APP_PROFILE=0
APPLE_DEV_APP_SYSEXT_PROFILE=0
APPLE_DEV_FSKIT_PROFILE=0
APPLE_DEV_DEXT_PROFILE=0
APPLE_DEV_DAEMON_USERCLIENT_PROFILE=0
NOW_EPOCH="$(date -u +%s)"

profile_authorizes_cert() {
    local decoded_plist="$1"
    local wanted_sha1="$2"
    # If DeveloperCertificates is absent/empty (e.g., synthetic test fixtures or
    # profiles without embedded cert lists), fall back cleanly; when present,
    # require the local signing identity SHA-1 to be authorized by the profile.
    [[ -n "$wanted_sha1" ]] || return 0
    printf '%s' "$decoded_plist" | /usr/bin/python3 -c '
import hashlib, plistlib, sys
wanted = sys.argv[1].strip().lower()
try:
    pl = plistlib.loads(sys.stdin.buffer.read())
except Exception:
    sys.exit(1)
certs = pl.get("DeveloperCertificates")
if not isinstance(certs, list) or not certs:
    sys.exit(0)
sha1s = [hashlib.sha1(c).hexdigest().lower() for c in certs if isinstance(c, (bytes, bytearray))]
sys.exit(0 if wanted in sha1s else 1)
' "$wanted_sha1" 2>/dev/null
}

for dir in "${PROFILES_DIRS[@]}"; do
    [[ -d "$dir" ]] || continue
    while IFS= read -r -d '' prof; do
        PROFILE_COUNT=$((PROFILE_COUNT + 1))
        [[ "$TEAM_ID_VALID" -eq 1 ]] || continue
        decoded="$(security cms -D -i "$prof" 2>/dev/null || true)"
        [[ -n "$decoded" ]] || continue

        prof_team="$(printf '%s' "$decoded" | plutil -extract TeamIdentifier.0 raw -o - - 2>/dev/null || true)"
        [[ "$prof_team" == "$CONFIGURED_TEAM_ID" ]] || continue

        exp_iso="$(printf '%s' "$decoded" | plutil -extract ExpirationDate raw -o - - 2>/dev/null || true)"
        if [[ -n "$exp_iso" ]]; then
            exp_epoch="$(date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$exp_iso" +%s 2>/dev/null || echo 0)"
            if [[ "$exp_epoch" -le "$NOW_EPOCH" ]]; then
                continue
            fi
        fi

        # When a profile embeds DeveloperCertificates, evaluate Developer ID and
        # Apple Development certificate authorization separately so a Developer
        # ID-only profile never falsely marks Apple Development ready (or vice versa).
        cert_ok_dev_id=0
        cert_ok_apple_dev=0
        if [[ "$MATCHING_DEV_ID_CERT" -eq 1 ]] && profile_authorizes_cert "$decoded" "$MATCHING_DEV_ID_SHA1"; then
            cert_ok_dev_id=1
        fi
        if [[ "$MATCHING_APPLE_DEV_CERT" -eq 1 ]] && profile_authorizes_cert "$decoded" "$MATCHING_APPLE_DEV_SHA1"; then
            cert_ok_apple_dev=1
        fi
        cert_ok=0
        if [[ "$cert_ok_dev_id" -eq 1 || "$cert_ok_apple_dev" -eq 1 ]]; then
            cert_ok=1
        elif [[ "$MATCHING_DEV_ID_CERT" -eq 0 && "$MATCHING_APPLE_DEV_CERT" -eq 0 ]]; then
            cert_ok=1
        fi
        [[ "$cert_ok" -eq 1 ]] || continue

        app_id="$(printf '%s' "$decoded" | plutil -extract Entitlements.com\\.apple\\.application-identifier raw -o - - 2>/dev/null || true)"
        if [[ -z "$app_id" ]]; then
            app_id="$(printf '%s' "$decoded" | plutil -extract Entitlements.application-identifier raw -o - - 2>/dev/null || true)"
        fi
        if [[ "$app_id" == "$CONFIGURED_TEAM_ID.$APP_BUNDLE_ID" ]]; then
            MATCHING_APP_PROFILE=1
            [[ "$cert_ok_apple_dev" -eq 1 ]] && APPLE_DEV_APP_PROFILE=1
            sysext_raw="$(printf '%s' "$decoded" | plutil -extract Entitlements.com\\.apple\\.developer\\.system-extension\\.install raw -o - - 2>/dev/null || true)"
            sysext_xml="$(printf '%s' "$decoded" | plutil -extract Entitlements.com\\.apple\\.developer\\.system-extension\\.install xml1 -o - - 2>/dev/null | tr -d ' \t\r\n' || true)"
            if [[ "$sysext_raw" == "true" && "$sysext_xml" == *'<plistversion="1.0"><true/></plist>'* ]]; then
                MATCHING_APP_SYSEXT_PROFILE=1
                [[ "$cert_ok_apple_dev" -eq 1 ]] && APPLE_DEV_APP_SYSEXT_PROFILE=1
            fi
        elif [[ "$app_id" == "$CONFIGURED_TEAM_ID.$FSKIT_BUNDLE_ID" ]]; then
            fskit_ent_raw="$(printf '%s' "$decoded" | plutil -extract Entitlements.com\\.apple\\.developer\\.fskit\\.fsmodule raw -o - - 2>/dev/null || true)"
            fskit_ent_xml="$(printf '%s' "$decoded" | plutil -extract Entitlements.com\\.apple\\.developer\\.fskit\\.fsmodule xml1 -o - - 2>/dev/null | tr -d ' \t\r\n' || true)"
            if [[ "$fskit_ent_raw" == "true" && "$fskit_ent_xml" == *'<plistversion="1.0"><true/></plist>'* ]]; then
                MATCHING_FSKIT_PROFILE=1
                [[ "$cert_ok_apple_dev" -eq 1 ]] && APPLE_DEV_FSKIT_PROFILE=1
            fi
        elif [[ "$app_id" == "$CONFIGURED_TEAM_ID.$DEXT_BUNDLE_ID" ]]; then
            dk_raw="$(printf '%s' "$decoded" | plutil -extract Entitlements.com\\.apple\\.developer\\.driverkit raw -o - - 2>/dev/null || true)"
            dk_xml="$(printf '%s' "$decoded" | plutil -extract Entitlements.com\\.apple\\.developer\\.driverkit xml1 -o - - 2>/dev/null | tr -d ' \t\r\n' || true)"
            scsi_raw="$(printf '%s' "$decoded" | plutil -extract Entitlements.com\\.apple\\.developer\\.driverkit\\.family\\.scsicontroller raw -o - - 2>/dev/null || true)"
            scsi_xml="$(printf '%s' "$decoded" | plutil -extract Entitlements.com\\.apple\\.developer\\.driverkit\\.family\\.scsicontroller xml1 -o - - 2>/dev/null | tr -d ' \t\r\n' || true)"
            allow_any="$(printf '%s' "$decoded" | plutil -extract Entitlements.com\\.apple\\.developer\\.driverkit\\.allow-any-userclient-access raw -o - - 2>/dev/null || true)"
            if [[ "$dk_raw" == "true" && "$dk_xml" == *'<plistversion="1.0"><true/></plist>'* \
                  && "$scsi_raw" == "true" && "$scsi_xml" == *'<plistversion="1.0"><true/></plist>'* \
                  && -z "$allow_any" ]]; then
                MATCHING_DEXT_PROFILE=1
                [[ "$cert_ok_apple_dev" -eq 1 ]] && APPLE_DEV_DEXT_PROFILE=1
            fi
        elif [[ "$app_id" == "$CONFIGURED_TEAM_ID.$DAEMON_LABEL" ]]; then
            MATCHING_DAEMON_PROFILE=1
            uc_xml="$(printf '%s' "$decoded" | plutil -extract Entitlements.com\\.apple\\.developer\\.driverkit\\.userclient-access xml1 -o - - 2>/dev/null | tr -d ' \t\r\n' || true)"
            allow_any="$(printf '%s' "$decoded" | plutil -extract Entitlements.com\\.apple\\.developer\\.driverkit\\.allow-any-userclient-access raw -o - - 2>/dev/null || true)"
            comm_drivers="$(printf '%s' "$decoded" | plutil -extract Entitlements.com\\.apple\\.developer\\.driverkit\\.communicates-with-drivers raw -o - - 2>/dev/null || true)"
            if [[ "$uc_xml" == *"<array><string>$DEXT_BUNDLE_ID</string></array>"* && -z "$allow_any" && -z "$comm_drivers" ]]; then
                MATCHING_DAEMON_USERCLIENT_PROFILE=1
                [[ "$cert_ok_apple_dev" -eq 1 ]] && APPLE_DEV_DAEMON_USERCLIENT_PROFILE=1
            fi
        fi
    done < <(find "$dir" -maxdepth 1 \( -name '*.provisionprofile' -o -name '*.mobileprovision' \) -print0 2>/dev/null)
done

APPLE_DEV_FSKIT_READY=0
if [[ "$TEAM_ID_VALID" -eq 1 && "$MATCHING_APPLE_DEV_CERT" -eq 1 && "$APPLE_DEV_APP_PROFILE" -eq 1 && "$APPLE_DEV_FSKIT_PROFILE" -eq 1 ]]; then
    APPLE_DEV_FSKIT_READY=1
fi
APPLE_DEV_DRIVERKIT_READY=0
if [[ "$APPLE_DEV_FSKIT_READY" -eq 1 && "$APPLE_DEV_APP_SYSEXT_PROFILE" -eq 1 && "$APPLE_DEV_DEXT_PROFILE" -eq 1 && "$APPLE_DEV_DAEMON_USERCLIENT_PROFILE" -eq 1 ]]; then
    APPLE_DEV_DRIVERKIT_READY=1
fi

NOTARY_PROFILE_NAME="${NOTARY_PROFILE:-xVolumeNotary}"
NOTARY_PROFILE_AVAILABLE=0
if [[ -n "${ASC_KEY_PATH:-}" && -f "${ASC_KEY_PATH:-}" && -n "${ASC_KEY_ID:-}" && -n "${ASC_ISSUER_ID:-}" ]]; then
    if xcrun notarytool history --key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID" >/dev/null 2>&1; then
        NOTARY_PROFILE_AVAILABLE=1
    fi
elif xcrun notarytool history --keychain-profile "$NOTARY_PROFILE_NAME" >/dev/null 2>&1; then
    NOTARY_PROFILE_AVAILABLE=1
elif xcrun notarytool history --keychain-profile "AC_PASSWORD" >/dev/null 2>&1; then
    NOTARY_PROFILE_AVAILABLE=1
fi

STATUS="INCOMPLETE"
MISSING_ITEMS=()
if [[ "$TEAM_ID_VALID" -ne 1 ]]; then
    MISSING_ITEMS+=("configured 10-char Apple Developer Team ID (set XVOLUME_TEAM_ID)")
fi
if [[ "$MATCHING_DEV_ID_CERT" -ne 1 ]]; then
    MISSING_ITEMS+=("Developer ID Application certificate matching team ${CONFIGURED_TEAM_ID:-<unset>}")
fi
if [[ "$MATCHING_APP_PROFILE" -ne 1 ]]; then
    MISSING_ITEMS+=("valid provisioning profile for ${CONFIGURED_TEAM_ID:-<TEAM_ID>}.$APP_BUNDLE_ID")
fi
if [[ "$MATCHING_FSKIT_PROFILE" -ne 1 ]]; then
    MISSING_ITEMS+=("valid FSKit-entitled provisioning profile for ${CONFIGURED_TEAM_ID:-<TEAM_ID>}.$FSKIT_BUNDLE_ID")
fi
if [[ "$NOTARY_PROFILE_AVAILABLE" -ne 1 ]]; then
    MISSING_ITEMS+=("usable notarytool credentials (profile $NOTARY_PROFILE_NAME or ASC_KEY_PATH)")
fi

if [[ "${#MISSING_ITEMS[@]}" -eq 0 ]]; then
    STATUS="READY"
    REASON="All required signing identities ($MATCHING_DEV_ID_NAME), matching provisioning profiles for $APP_BUNDLE_ID and $FSKIT_BUNDLE_ID, and notarization credentials for team $CONFIGURED_TEAM_ID are verified."
else
    JOINED_MISSING="$(printf '%s; ' "${MISSING_ITEMS[@]}")"
    JOINED_MISSING="${JOINED_MISSING%; }"
    REASON="Missing: ${JOINED_MISSING}. Formal signing, notarization, and optimized-client APFS installation acceptance are deferred."
fi

TIMESTAMP="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

cat <<EOF
=== xVolume Signing & Notarization Readiness Check ===
Timestamp:                  $TIMESTAMP
Overall Status:             $STATUS
Personal Signing Status:    $PERSONAL_STATUS (cert=${PERSONAL_CERT_CN:-<none>}, sha1=${PERSONAL_CERT_SHA1:-<none>}, appVerified=$PERSONAL_SIGNED_APP_VERIFIED)
Configured Team ID:         ${CONFIGURED_TEAM_ID:-<unset>} (valid=$TEAM_ID_VALID)
Valid Codesigning IDs:      $VALID_IDENTITIES_COUNT
Developer ID Application:   $DEV_ID_APP_COUNT (matching team=$MATCHING_DEV_ID_CERT)
Apple Development IDs:      $APPLE_DEV_COUNT (matching team=$MATCHING_APPLE_DEV_CERT, sha1=${MATCHING_APPLE_DEV_SHA1:-<none>})
Provisioning Profiles:      $PROFILE_COUNT (app=$MATCHING_APP_PROFILE, fskit=$MATCHING_FSKIT_PROFILE, dext=$MATCHING_DEXT_PROFILE, daemon=$MATCHING_DAEMON_PROFILE, daemon_userclient=$MATCHING_DAEMON_USERCLIENT_PROFILE)
Apple Dev Readiness:        FSKit=$APPLE_DEV_FSKIT_READY, DriverKit=$APPLE_DEV_DRIVERKIT_READY
Notarization Credentials:   $NOTARY_PROFILE_AVAILABLE
Summary:                    $REASON
EOF

if [[ -n "$JSON_OUT" ]]; then
    mkdir -p "$(dirname "$JSON_OUT")"
    cat > "$JSON_OUT" <<EOF
{
  "schemaVersion": "1.3.0",
  "generatedAtISO8601": "$TIMESTAMP",
  "overallStatus": "$STATUS",
  "personalSigningStatus": "$PERSONAL_STATUS",
  "personalCertificateFound": $( [[ "$PERSONAL_CERT_FOUND" -eq 1 ]] && echo "true" || echo "false" ),
  "personalCertificateCommonName": "${PERSONAL_CERT_CN:-}",
  "personalCertificateSHA1": "${PERSONAL_CERT_SHA1:-}",
  "personalSignedAppVerified": $( [[ "$PERSONAL_SIGNED_APP_VERIFIED" -eq 1 ]] && echo "true" || echo "false" ),
  "configuredTeamID": "${CONFIGURED_TEAM_ID:-}",
  "teamIDValid": $( [[ "$TEAM_ID_VALID" -eq 1 ]] && echo "true" || echo "false" ),
  "appBundleID": "$APP_BUNDLE_ID",
  "fskitExtensionBundleID": "$FSKIT_BUNDLE_ID",
  "dextBundleID": "$DEXT_BUNDLE_ID",
  "daemonLabel": "$DAEMON_LABEL",
  "validCodesigningIdentities": $VALID_IDENTITIES_COUNT,
  "developerIDApplicationCount": $DEV_ID_APP_COUNT,
  "matchingDeveloperIDIdentityFound": $( [[ "$MATCHING_DEV_ID_CERT" -eq 1 ]] && echo "true" || echo "false" ),
  "appleDevelopmentCount": $APPLE_DEV_COUNT,
  "matchingAppleDevelopmentIdentityFound": $( [[ "$MATCHING_APPLE_DEV_CERT" -eq 1 ]] && echo "true" || echo "false" ),
  "matchingAppleDevelopmentCommonName": "${MATCHING_APPLE_DEV_NAME:-}",
  "matchingAppleDevelopmentSHA1": "${MATCHING_APPLE_DEV_SHA1:-}",
  "provisioningProfileCount": $PROFILE_COUNT,
  "matchingAppProfileFound": $( [[ "$MATCHING_APP_PROFILE" -eq 1 ]] && echo "true" || echo "false" ),
  "matchingFSKitProfileFound": $( [[ "$MATCHING_FSKIT_PROFILE" -eq 1 ]] && echo "true" || echo "false" ),
  "matchingDextProfileFound": $( [[ "$MATCHING_DEXT_PROFILE" -eq 1 ]] && echo "true" || echo "false" ),
  "matchingDaemonProfileFound": $( [[ "$MATCHING_DAEMON_PROFILE" -eq 1 ]] && echo "true" || echo "false" ),
  "matchingDaemonUserClientAccessProfileFound": $( [[ "$MATCHING_DAEMON_USERCLIENT_PROFILE" -eq 1 ]] && echo "true" || echo "false" ),
  "appleDevelopmentFSKitReady": $( [[ "$APPLE_DEV_FSKIT_READY" -eq 1 ]] && echo "true" || echo "false" ),
  "appleDevelopmentDriverKitReady": $( [[ "$APPLE_DEV_DRIVERKIT_READY" -eq 1 ]] && echo "true" || echo "false" ),
  "notarizationProfileAvailable": $( [[ "$NOTARY_PROFILE_AVAILABLE" -eq 1 ]] && echo "true" || echo "false" ),
  "formalSigningComplete": false,
  "notarizationComplete": false,
  "optimizedClientAPFSInstallAcceptanceComplete": false,
  "reason": "$REASON"
}
EOF
fi

if [[ "$STRICT" -eq 1 && "$STATUS" != "READY" ]]; then
    exit 1
fi
exit 0
