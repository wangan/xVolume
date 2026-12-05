#!/bin/bash
# build-vz-macos-vm.sh — Compile and ad-hoc sign the zero-dependency Apple Silicon
# Virtualization.framework macOS VM runner (`scripts/vz-macos-vm.swift`).
#
# Safety guarantees:
# - Uses process-scoped DEVELOPER_DIR (never touches global xcode-select).
# - Ad-hoc signs (`--sign -`) with ONLY `com.apple.security.virtualization = true`
#   (no Apple Developer certificate or Keychain access required).
# - Verifies signature and embedded entitlements via `codesign -d --entitlements -`.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  for cand in \
    "${XVOLUME_DEVELOPER_DIR:-}" \
    "/Applications/Xcode.app/Contents/Developer" \
    /Applications/Xcode*.app/Contents/Developer \
    "$HOME"/.local/share/*/toolchains/*/Xcode.app/Contents/Developer; do
    if [[ -n "$cand" && -d "$cand" ]]; then
      DEVELOPER_DIR="$cand"
      break
    fi
  done
fi
DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
OUTPUT="$REPO_ROOT/.build/vz-macos-vm"
SWIFT_SOURCE="$SCRIPT_DIR/vz-macos-vm.swift"

usage() {
  cat <<'EOF'
Usage:
  scripts/build-vz-macos-vm.sh [--output <path>] [--developer-dir <path>]

Options:
  --output <path>         Destination binary path (default: .build/vz-macos-vm)
  --developer-dir <path>  Process-scoped DEVELOPER_DIR override
  -h, --help              Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --output)
      [[ $# -ge 2 ]] || { echo "ERROR: --output requires a path" >&2; exit 64; }
      OUTPUT="$2"
      shift 2
      ;;
    --developer-dir)
      [[ $# -ge 2 ]] || { echo "ERROR: --developer-dir requires a path" >&2; exit 64; }
      DEVELOPER_DIR="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown argument: $1" >&2
      usage >&2
      exit 64
      ;;
  esac
done

if [[ ! -d "$DEVELOPER_DIR" ]]; then
  echo "ERROR: DEVELOPER_DIR does not exist: $DEVELOPER_DIR" >&2
  exit 66
fi

if [[ ! -f "$SWIFT_SOURCE" ]]; then
  echo "ERROR: Swift source missing: $SWIFT_SOURCE" >&2
  exit 66
fi

mkdir -p "$(dirname "$OUTPUT")"

ENT_PLIST="$(mktemp "${TMPDIR:-/tmp}/vz-macos-vm-entitlements.XXXXXX")"
cleanup() {
  rm -f "$ENT_PLIST"
}
trap cleanup EXIT

cat > "$ENT_PLIST" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.virtualization</key>
    <true/>
</dict>
</plist>
EOF

echo "== Compiling $SWIFT_SOURCE -> $OUTPUT"
DEVELOPER_DIR="$DEVELOPER_DIR" /usr/bin/xcrun swiftc \
  -O \
  -swift-version 5 \
  -parse-as-library \
  "$SWIFT_SOURCE" \
  -framework Foundation \
  -framework Virtualization \
  -framework AppKit \
  -o "$OUTPUT"

echo "== Ad-hoc signing $OUTPUT with com.apple.security.virtualization=true"
/usr/bin/codesign --force --sign - --timestamp=none --entitlements "$ENT_PLIST" "$OUTPUT"

echo "== Verifying ad-hoc signature & entitlements"
/usr/bin/codesign --verify --strict "$OUTPUT"
ENT_XML="$(/usr/bin/codesign -d --entitlements - --xml "$OUTPUT" 2>/dev/null)"

if ! printf '%s\n' "$ENT_XML" | grep -q '<key>com.apple.security.virtualization</key>'; then
  echo "ERROR: Entitlement verification failed — com.apple.security.virtualization missing!" >&2
  exit 1
fi

printf '%s\n' "$ENT_XML" | /usr/bin/plutil -lint - >/dev/null
SHA256="$(/usr/bin/shasum -a 256 "$OUTPUT" | awk '{print $1}')"
echo "== Build OK: $OUTPUT (sha256=$SHA256)"
