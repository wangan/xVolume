#!/usr/bin/env bash
# Build and sign "xVolume.app" (plus embedded xvold, FSKit extension,
# DockTilePlugin, and CLI binaries) using a local self-signed code-signing
# certificate in ~/Library/Keychains/xvolume-personal.keychain-db.
#
# Usage:
#   ./scripts/build-app-personal-signed.sh [output-dir]

set -euo pipefail

cd "$(dirname "$0")/.."
REPO="$PWD"

OUT_DIR="${1:-$REPO/build/personal-signed}"
APP_NAME="xVolume"
APP_BUNDLE="$OUT_DIR/$APP_NAME.app"

CERT_DIR="${XVOLUME_PERSONAL_CERT_DIR:-$HOME/.config/xvolume/personal-signing}"
KC_PATH="${XVOLUME_PERSONAL_KEYCHAIN:-$HOME/Library/Keychains/xvolume-personal.keychain-db}"
KC_PASS="${XVOLUME_PERSONAL_KEYCHAIN_PASS:-xvolume-local-personal-signing}"
CERT_CN="${XVOLUME_PERSONAL_CERT_CN:-xVolume Local Code Signing}"

mkdir -p "$CERT_DIR"
chmod 700 "$CERT_DIR"

if [ ! -f "$CERT_DIR/personal-codesign.p12" ] || [ ! -f "$CERT_DIR/personal-codesign.crt" ]; then
    echo "=== Generating Local Self-Signed Code Signing Certificate ($CERT_CN) ==="
    cat > "$CERT_DIR/codesign.cnf" <<EOF
[ req ]
default_bits       = 2048
distinguished_name = req_dn
x509_extensions    = v3_codesign
prompt             = no

[ req_dn ]
CN = $CERT_CN
O  = xVolume
OU = LOCAL00001
C  = US

[ v3_codesign ]
basicConstraints = critical, CA:FALSE
keyUsage         = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always,issuer
EOF
    openssl req -x509 -newkey rsa:2048 -nodes \
        -keyout "$CERT_DIR/personal-codesign.key" \
        -out "$CERT_DIR/personal-codesign.crt" \
        -days 3650 \
        -config "$CERT_DIR/codesign.cnf" \
        -extensions v3_codesign
    openssl pkcs12 -export \
        -out "$CERT_DIR/personal-codesign.p12" \
        -inkey "$CERT_DIR/personal-codesign.key" \
        -in "$CERT_DIR/personal-codesign.crt" \
        -name "$CERT_CN" \
        -passout "pass:$KC_PASS"
    chmod 600 "$CERT_DIR/personal-codesign.key" "$CERT_DIR/personal-codesign.p12"
fi

if [ ! -f "$KC_PATH" ]; then
    security create-keychain -p "$KC_PASS" "$KC_PATH"
fi
security set-keychain-settings "$KC_PATH"
security unlock-keychain -p "$KC_PASS" "$KC_PATH"

if ! security find-identity -p codesigning "$KC_PATH" | grep -q "$CERT_CN"; then
    security import "$CERT_DIR/personal-codesign.p12" \
        -k "$KC_PATH" \
        -P "$KC_PASS" \
        -T /usr/bin/codesign \
        -T /usr/bin/security \
        -T /usr/bin/productsign >/dev/null
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KC_PASS" "$KC_PATH" >/dev/null
fi

# Ensure the personal keychain is in the user keychain search list alongside login.keychain-db
EXISTING_KCS=()
while IFS= read -r line; do
    cleaned=$(echo "$line" | sed -E 's/^[[:space:]]*"//; s/"[[:space:]]*$//')
    [ -n "$cleaned" ] && EXISTING_KCS+=("$cleaned")
done < <(security list-keychains -d user)
FOUND_KC=0
for k in "${EXISTING_KCS[@]}"; do
    if [ "$k" = "$KC_PATH" ]; then
        FOUND_KC=1
        break
    fi
done
if [ "$FOUND_KC" -eq 0 ]; then
    security list-keychains -d user -s "${EXISTING_KCS[@]}" "$KC_PATH"
fi

CERT_SHA1=$(openssl x509 -in "$CERT_DIR/personal-codesign.crt" -noout -fingerprint -sha1 | sed 's/.*=//;s/://g' | tr '[:upper:]' '[:lower:]')
CERT_SHA1_UPPER=$(echo "$CERT_SHA1" | tr '[:lower:]' '[:upper:]')

echo "=== Personal Signing Identity ==="
echo "  Common Name: $CERT_CN"
echo "  SHA-1:       $CERT_SHA1_UPPER"
echo "  Keychain:    $KC_PATH"

# 1. Build the Release bundle
./scripts/build-app-unsigned.sh "$OUT_DIR"

# 2. Stamp XVolumePersonalCertificateSHA1 into Info.plist files
plutil -replace XVolumePersonalCertificateSHA1 -string "$CERT_SHA1" "$APP_BUNDLE/Contents/Info.plist"
plutil -replace XVolumePersonalCertificateSHA1 -string "$CERT_SHA1" \
    "$APP_BUNDLE/Contents/Extensions/xVolumeFSExtension.appex/Contents/Info.plist"

# 3. Prepare local personal entitlements (dropping Apple-provisioning-profile-gated
#    system-extension.install / fskit.fsmodule keys so amfid permits execution on
#    SIP-enabled macOS without an Apple Developer provisioning profile).
ENT_DIR="$OUT_DIR/entitlements"
mkdir -p "$ENT_DIR"

cat > "$ENT_DIR/App-personal.entitlements" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.app-sandbox</key>
    <false/>
</dict>
</plist>
EOF

cat > "$ENT_DIR/FSExtension-personal.entitlements" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.app-sandbox</key>
    <true/>
    <key>com.apple.security.network.client</key>
    <true/>
    <key>com.apple.security.temporary-exception.mach-lookup.global-name</key>
    <array>
        <string>io.wangan.xvolume.daemon</string>
    </array>
</dict>
</plist>
EOF

echo "=== Signing $APP_NAME.app (Inside-Out, Hardened Runtime) ==="
# 3.0. Re-sign nested Sparkle.framework binaries inside-out if embedded
if [ -d "$APP_BUNDLE/Contents/Frameworks/Sparkle.framework" ]; then
    while IFS= read -r nested_bin; do
        [ -n "$nested_bin" ] || continue
        codesign --force --options runtime \
            --keychain "$KC_PATH" \
            --sign "$CERT_SHA1_UPPER" \
            "$nested_bin"
    done < <(find "$APP_BUNDLE/Contents/Frameworks/Sparkle.framework" \
        \( -name "Autoupdate" -o -name "Updater.app" -o -name "*.xpc" \) | sort -r)
    codesign --force --options runtime \
        --keychain "$KC_PATH" \
        --sign "$CERT_SHA1_UPPER" \
        "$APP_BUNDLE/Contents/Frameworks/Sparkle.framework"
fi

# 3a. Sign DockTilePlugin
codesign --force --options runtime \
    --keychain "$KC_PATH" \
    --sign "$CERT_SHA1_UPPER" \
    --identifier "io.wangan.xvolume.docktile" \
    "$APP_BUNDLE/Contents/PlugIns/xVolume Dock.docktileplugin"

# 3b. Sign FSKit extension (xVolumeFSExtension.appex)
codesign --force --options runtime \
    --keychain "$KC_PATH" \
    --entitlements "$ENT_DIR/FSExtension-personal.entitlements" \
    --sign "$CERT_SHA1_UPPER" \
    --identifier "io.wangan.xvolume.fsext" \
    "$APP_BUNDLE/Contents/Extensions/xVolumeFSExtension.appex"

# 3c. Sign embedded root daemon (xvold)
codesign --force --options runtime \
    --keychain "$KC_PATH" \
    --sign "$CERT_SHA1_UPPER" \
    --identifier "io.wangan.xvolume.daemon" \
    "$APP_BUNDLE/Contents/MacOS/xvold"

# 3d. Sign outer container app (xVolume.app)
codesign --force --options runtime \
    --keychain "$KC_PATH" \
    --entitlements "$ENT_DIR/App-personal.entitlements" \
    --sign "$CERT_SHA1_UPPER" \
    --identifier "io.wangan.xvolume" \
    "$APP_BUNDLE"

rm -rf "$ENT_DIR"

# 4. Sign CLI binaries in .build/release if present
BIN_PATH=$(swift build -c release --show-bin-path)
for tool in xvolctl xvold xvol-sim xvol-fuzz; do
    if [ -x "$BIN_PATH/$tool" ]; then
        codesign --force --options runtime \
            --keychain "$KC_PATH" \
            --sign "$CERT_SHA1_UPPER" \
            --identifier "io.wangan.xvolume.$tool" \
            "$BIN_PATH/$tool"
    fi
done

echo "=== Verifying Personal Code Signatures & XPC Requirement ==="
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

XPC_REQ="certificate root = H\"$CERT_SHA1\" and certificate leaf = H\"$CERT_SHA1\" and (identifier \"io.wangan.xvolume\" or identifier \"io.wangan.xvolume.fsext\")"
codesign -v -R="$XPC_REQ" "$APP_BUNDLE"
codesign -v -R="$XPC_REQ" "$APP_BUNDLE/Contents/Extensions/xVolumeFSExtension.appex"

# Unregister from LaunchServices so test builds do not pollute system handlers
LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
[ -x "$LSREG" ] && "$LSREG" -u "$APP_BUNDLE" >/dev/null 2>&1 || true

echo "=== Personal-Signed Bundle Ready ==="
echo "  App Bundle:  $APP_BUNDLE"
echo "  Cert CN:     $CERT_CN"
echo "  Cert SHA-1:  $CERT_SHA1_UPPER"
echo "  XPC Auth:    Verified against ClientAuthorization.requirement(forPersonalCertificateSHA1:)"
