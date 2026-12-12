#!/usr/bin/env bash
# Build an unsigned Release bundle of "xVolume.app" for compile and
# bundle-structure verification when an Apple Developer signing identity is not
# available or when running on a CommandLineTools-only host.
#
# Usage:
#   scripts/build-app-unsigned.sh [--driverkit] [output-dir]
#
# Default (no --driverkit) builds the FSKit app bundle (FSKit extension + bare
# Contents/MacOS/xvold with BundleProgram=Contents/MacOS/xvold).
# With --driverkit, builds and embeds the app-like daemon bundle
# (Contents/Helpers/io.wangan.xvolume.daemon.app, BundleProgram
# pointing to its Contents/MacOS/xvold) and the arm64e DriverKit extension
# (Contents/Library/SystemExtensions/io.wangan.xvolume.dext.dext).

set -euo pipefail

cd "$(dirname "$0")/.."
REPO="$PWD"

ENABLE_DRIVERKIT=0
DRIVERKIT_TEAM_PINNED=0
ALLOW_27_2_DATABUFFER=0
TEAM_ID=""
OUT_DIR=""
while [ $# -gt 0 ]; do
    case "$1" in
        --fskit)
            ENABLE_DRIVERKIT=0
            shift
            ;;
        --driverkit)
            ENABLE_DRIVERKIT=1
            shift
            ;;
        --driverkit-team-pinned)
            ENABLE_DRIVERKIT=1
            DRIVERKIT_TEAM_PINNED=1
            shift
            ;;
        --team-id)
            TEAM_ID="${2:?--team-id requires a 10-char Apple Developer Team ID}"
            shift 2
            ;;
        --allow-27-2-databuffer)
            ALLOW_27_2_DATABUFFER=1
            shift
            ;;
        -*)
            echo "Usage: $0 [--fskit|--driverkit] [--driverkit-team-pinned --team-id TEAM_ID [--allow-27-2-databuffer]] [output-dir]" >&2
            exit 2
            ;;
        *)
            OUT_DIR="$1"
            shift
            ;;
    esac
done

if [ "$DRIVERKIT_TEAM_PINNED" -eq 1 ]; then
    if [[ ! "$TEAM_ID" =~ ^[A-Z0-9]{10}$ ]]; then
        echo "ERROR: --driverkit-team-pinned requires --team-id <10-char Team ID>" >&2
        exit 2
    fi
fi

# Auto-discover a full Xcode toolchain (with DriverKit.platform when DriverKit
# is requested) whenever active DEVELOPER_DIR points at CommandLineTools.
if ! xcodebuild -version >/dev/null 2>&1; then
    if [ -n "${XVOLUME_DEVELOPER_DIR:-}" ] && [ -d "${XVOLUME_DEVELOPER_DIR}" ]; then
        if [ "$ENABLE_DRIVERKIT" -eq 0 ] || [ -d "${XVOLUME_DEVELOPER_DIR}/Platforms/DriverKit.platform" ]; then
            if DEVELOPER_DIR="$XVOLUME_DEVELOPER_DIR" xcodebuild -version >/dev/null 2>&1; then
                export DEVELOPER_DIR="$XVOLUME_DEVELOPER_DIR"
                echo "Auto-selected Xcode toolchain (XVOLUME_DEVELOPER_DIR): $DEVELOPER_DIR"
            fi
        fi
    fi
fi
if ! xcodebuild -version >/dev/null 2>&1; then
    shopt -s nullglob
    XCODE_CANDS=(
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
        [ -n "$cand" ] && [ -d "$cand" ] || continue
        if [ "$ENABLE_DRIVERKIT" -eq 1 ] && [ ! -d "$cand/Platforms/DriverKit.platform" ]; then
            continue
        fi
        if DEVELOPER_DIR="$cand" xcodebuild -version >/dev/null 2>&1; then
            export DEVELOPER_DIR="$cand"
            echo "Auto-selected Xcode toolchain: $DEVELOPER_DIR"
            break
        fi
    done
fi

VERSION=$(awk '/MARKETING_VERSION:/ {gsub(/"/,"",$2); print $2; exit}' apps/project.yml)
BUILD_NUM=$(awk '/CURRENT_PROJECT_VERSION:/ {gsub(/"/,"",$2); print $2; exit}' apps/project.yml)
APP_NAME="xVolume"
DAEMON_BIN_NAME="xvold"
APP_ID="io.wangan.xvolume"
FSKIT_ID="io.wangan.xvolume.fsext"
DAEMON_ID="io.wangan.xvolume.daemon"
DEXT_ID="io.wangan.xvolume.dext"
DOCK_ID="io.wangan.xvolume.docktile"
OUT_DIR="${OUT_DIR:-$REPO/build/unsigned}"
APP_BUNDLE="$OUT_DIR/$APP_NAME.app"

MODE_LABEL="FSKit (default)"
if [ "$ENABLE_DRIVERKIT" -eq 1 ]; then
    if [ "$DRIVERKIT_TEAM_PINNED" -eq 1 ]; then
        MODE_LABEL="DriverKit Team-Pinned (Team=$TEAM_ID, 27.2-compat=$ALLOW_27_2_DATABUFFER) + FSKit"
    else
        MODE_LABEL="DriverKit (App-like Daemon Bundle + DriverKit Dext) + FSKit"
    fi
fi

echo "=== Building unsigned $APP_NAME.app ($VERSION build $BUILD_NUM, $MODE_LABEL) ==="
rm -rf "$APP_BUNDLE"
mkdir -p "$OUT_DIR"

substitute_plist() {
    local src="$1" dst="$2" exec_name="$3" bundle_id="$4" prod_name="$5"
    sed -e "s/\$(EXECUTABLE_NAME)/$exec_name/g" \
        -e "s/\$(PRODUCT_BUNDLE_IDENTIFIER)/$bundle_id/g" \
        -e "s/\$(PRODUCT_NAME)/$prod_name/g" \
        -e "s/\$(MARKETING_VERSION)/$VERSION/g" \
        -e "s/\$(CURRENT_PROJECT_VERSION)/$BUILD_NUM/g" \
        -e "s/\$(MACOSX_DEPLOYMENT_TARGET)/26.0/g" \
        "$src" > "$dst"
    plutil -replace CFBundleSupportedPlatforms -json '["MacOSX"]' "$dst"
    plutil -lint "$dst" >/dev/null
}

if xcodebuild -version >/dev/null 2>&1; then
    echo "Using full Xcode toolchain..."
    if [ -n "${XCODEGEN_BIN:-}" ] && [ -x "${XCODEGEN_BIN}" ]; then
        (cd apps && SWIFT_DETERMINISTIC_HASHING=1 "$XCODEGEN_BIN" generate)
    elif command -v xcodegen >/dev/null 2>&1; then
        (cd apps && SWIFT_DETERMINISTIC_HASHING=1 xcodegen generate)
    fi
    xcodebuild -project apps/xVolume.xcodeproj \
        -scheme 'xVolume' \
        -configuration Release \
        -derivedDataPath "$OUT_DIR/DerivedData" \
        -destination 'generic/platform=macOS' \
        CODE_SIGNING_ALLOWED=NO \
        SDK_STAT_CACHE_ENABLE=NO \
        REGISTER_APP_WITH_LAUNCH_SERVICES=NO build
    FOUND_APP=$(find "$OUT_DIR/DerivedData/Build/Products/Release" -maxdepth 1 -name "xVolume.app" | head -n 1)
    [ -n "$FOUND_APP" ] || FOUND_APP=$(find "$OUT_DIR/DerivedData/Build/Products/Release" -maxdepth 1 -name "*.app" | head -n 1)
    cp -R "$FOUND_APP" "$APP_BUNDLE"

    if [ "$ENABLE_DRIVERKIT" -eq 1 ]; then
        echo "Building xVolumeDaemonBundle (app-like daemon bundle) and xVolumeDext (arm64e)..."
        xcodebuild -project apps/xVolume.xcodeproj \
            -scheme 'xVolumeDaemonBundle' \
            -configuration Release \
            -derivedDataPath "$OUT_DIR/DerivedData" \
            -destination 'generic/platform=macOS' \
            CODE_SIGNING_ALLOWED=NO \
            SDK_STAT_CACHE_ENABLE=NO \
            REGISTER_APP_WITH_LAUNCH_SERVICES=NO build
        FOUND_DAEMON_APP="$OUT_DIR/DerivedData/Build/Products/Release/${DAEMON_ID}.app"
        [ -d "$FOUND_DAEMON_APP" ] || {
            echo "ERROR: Built ${DAEMON_ID}.app not found at $FOUND_DAEMON_APP" >&2
            exit 1
        }
        rm -f "$APP_BUNDLE/Contents/MacOS/$DAEMON_BIN_NAME"
        mkdir -p "$APP_BUNDLE/Contents/Helpers"
        cp -R "$FOUND_DAEMON_APP" "$APP_BUNDLE/Contents/Helpers/${DAEMON_ID}.app"
        plutil -replace BundleProgram -string "Contents/Helpers/${DAEMON_ID}.app/Contents/MacOS/$DAEMON_BIN_NAME" \
            "$APP_BUNDLE/Contents/Library/LaunchDaemons/${DAEMON_ID}.plist"

        DEXT_EXTRA_ARGS=()
        if [ "$DRIVERKIT_TEAM_PINNED" -eq 1 ]; then
            TEAM_PINNED_DEXT_PLIST="$OUT_DIR/DriverKitTeamPinned-Info.plist"
            "${PYTHON3_BIN:-/usr/bin/python3}" - "$REPO/apps/xVolumeDext/Info.plist" "$TEAM_PINNED_DEXT_PLIST" "$TEAM_ID" "$VERSION" "$BUILD_NUM" "$ALLOW_27_2_DATABUFFER" <<'PY'
import plistlib, sys
src, dst, team_id, version, build_num, allow_27_2 = sys.argv[1:7]
with open(src, "rb") as f:
    info = plistlib.load(f)
info["CFBundleShortVersionString"] = version
info["CFBundleVersion"] = build_num
info["XVolumeDriverKitAuthMode"] = "team-pinned"
info["XVolumeDriverKitTeamIdentifier"] = team_id
info["XVolumeDriverKitClientIdentifier"] = f"{team_id}.io.wangan.xvolume.daemon"
ctrl = info["IOKitPersonalities"]["xVolumeController"]
if allow_27_2 == "1":
    ctrl["IOMaximumByteCountRead"] = 4096
    ctrl["IOMaximumByteCountWrite"] = 4096
ctrl["XVolumeDMASpecAlignmentByteCount"] = 1
ctrl["UserClientProperties"]["IOServiceDEXTEntitlements"] = [
    "com.apple.developer.team-identifier",
    "com.apple.application-identifier",
]
with open(dst, "wb") as f:
    plistlib.dump(info, f, sort_keys=False)
PY
            DEXT_DEFS="GCC_PREPROCESSOR_DEFINITIONS=\$(inherited) XVOLUME_TEAM_PINNED_USERCLIENT=1 XVOLUME_USERCLIENT_TEAM_ID=\\\"$TEAM_ID\\\""
            if [ "$ALLOW_27_2_DATABUFFER" -eq 1 ]; then
                DEXT_DEFS="$DEXT_DEFS XVOLUME_ALLOW_27_2_DATABUFFER=1"
            fi
            DEXT_EXTRA_ARGS+=("INFOPLIST_FILE=$TEAM_PINNED_DEXT_PLIST" "$DEXT_DEFS")
        fi

        xcodebuild -project apps/xVolume.xcodeproj \
            -scheme 'xVolumeDext' \
            -configuration Release \
            -derivedDataPath "$OUT_DIR/DerivedData-dext" \
            ${DEXT_EXTRA_ARGS[@]+"${DEXT_EXTRA_ARGS[@]}"} \
            CODE_SIGNING_ALLOWED=NO \
            SDK_STAT_CACHE_ENABLE=NO \
            REGISTER_APP_WITH_LAUNCH_SERVICES=NO build
        FOUND_DEXT_PLIST=$(find "$OUT_DIR/DerivedData-dext/Build/Products" \
            -path "*/${DEXT_ID}*/Info.plist" \
            -not -path '*.dSYM/*' -type f | head -n 1)
        [ -n "$FOUND_DEXT_PLIST" ] || {
            echo "ERROR: Built DriverKit dext Info.plist not found under $OUT_DIR/DerivedData-dext/Build/Products" >&2
            exit 1
        }
        FOUND_DEXT_DIR=$(dirname "$FOUND_DEXT_PLIST")
        mkdir -p "$APP_BUNDLE/Contents/Library/SystemExtensions"
        cp -R "$FOUND_DEXT_DIR" "$APP_BUNDLE/Contents/Library/SystemExtensions/${DEXT_ID}.dext"
    fi
else
    echo "Full Xcode not active; building via SwiftPM + swiftc (CommandLineTools SDK)..."
    swift build -c release
    BIN_PATH=$(swift build -c release --show-bin-path)
    SDK_PATH=$(xcrun --sdk macosx --show-sdk-path)
    APP_SDK_PATH="$SDK_PATH"
    if [ ! -f "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib" ] \
       && [ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" ]; then
        APP_SDK_PATH="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
    fi
    TARGET_TRIPLE="arm64-apple-macosx26.0"
    MOD_DIR="$OUT_DIR/modules"
    mkdir -p "$MOD_DIR"

    cat > "$MOD_DIR/CCRC32C.modulemap" <<EOF
module CCRC32C {
    umbrella header "$REPO/Sources/CCRC32C/include/ccrc32c.h"
    export *
}
EOF
    xcrun clang -O2 -isysroot "$APP_SDK_PATH" -target "$TARGET_TRIPLE" \
        -I "$REPO/Sources/CCRC32C/include" \
        -c "$REPO/Sources/CCRC32C/ccrc32c.c" -o "$MOD_DIR/CCRC32C.o"

    XVOLUME_CORE_SRCS=()
    while IFS= read -r f; do XVOLUME_CORE_SRCS+=("$f"); done < <(find Sources/XVolumeCore -name '*.swift' | sort)
    xcrun swiftc -O -swift-version 6 -package-name xVolume -sdk "$APP_SDK_PATH" -target "$TARGET_TRIPLE" \
        -I "$REPO/Sources/CCRC32C/include" \
        -Xcc -fmodule-map-file="$MOD_DIR/CCRC32C.modulemap" \
        -emit-library -emit-module -module-name XVolumeCore \
        -emit-module-path "$MOD_DIR/XVolumeCore.swiftmodule" \
        "$MOD_DIR/CCRC32C.o" "${XVOLUME_CORE_SRCS[@]}" \
        -o "$MOD_DIR/libXVolumeCore.a" -static

    mkdir -p "$APP_BUNDLE/Contents/MacOS"
    mkdir -p "$APP_BUNDLE/Contents/Resources"
    mkdir -p "$APP_BUNDLE/Contents/Library/LaunchDaemons"
    mkdir -p "$APP_BUNDLE/Contents/Extensions/xVolumeFSExtension.appex/Contents/MacOS"
    mkdir -p "$APP_BUNDLE/Contents/PlugIns/xVolume Dock.docktileplugin/Contents/MacOS"
    mkdir -p "$APP_BUNDLE/Contents/PlugIns/xVolume Dock.docktileplugin/Contents/Resources"

    cp "apps/xVolumeApp/LaunchDaemons/${DAEMON_ID}.plist" \
       "$APP_BUNDLE/Contents/Library/LaunchDaemons/${DAEMON_ID}.plist"

    if [ "$ENABLE_DRIVERKIT" -eq 1 ]; then
        DAEMON_APP="$APP_BUNDLE/Contents/Helpers/${DAEMON_ID}.app"
        mkdir -p "$DAEMON_APP/Contents/MacOS"
        cp "$BIN_PATH/$DAEMON_BIN_NAME" "$DAEMON_APP/Contents/MacOS/$DAEMON_BIN_NAME"
        chmod +x "$DAEMON_APP/Contents/MacOS/$DAEMON_BIN_NAME"
        substitute_plist "apps/xvold/Info.plist" \
            "$DAEMON_APP/Contents/Info.plist" \
            "$DAEMON_BIN_NAME" "$DAEMON_ID" "$DAEMON_ID"
        plutil -replace BundleProgram -string "Contents/Helpers/${DAEMON_ID}.app/Contents/MacOS/$DAEMON_BIN_NAME" \
            "$APP_BUNDLE/Contents/Library/LaunchDaemons/${DAEMON_ID}.plist"
        if [ -n "${XVOLUME_PREBUILT_DEXT:-}" ] && [ -d "${XVOLUME_PREBUILT_DEXT}" ]; then
            mkdir -p "$APP_BUNDLE/Contents/Library/SystemExtensions"
            cp -R "${XVOLUME_PREBUILT_DEXT}" "$APP_BUNDLE/Contents/Library/SystemExtensions/${DEXT_ID}.dext"
        else
            echo "ERROR: Building DriverKit mode requires full Xcode (for DriverKit SDK arm64e dext) or XVOLUME_PREBUILT_DEXT=<path>" >&2
            exit 1
        fi
    else
        # 1. Copy daemon binary (FSKit default)
        cp "$BIN_PATH/$DAEMON_BIN_NAME" "$APP_BUNDLE/Contents/MacOS/$DAEMON_BIN_NAME"
        chmod +x "$APP_BUNDLE/Contents/MacOS/$DAEMON_BIN_NAME"
    fi

    # 2. Compile FSKit extension (xVolumeFSExtension)
    echo "Compiling FSKit extension (xVolumeFSExtension)..."
    xcrun swiftc -O -swift-version 6 \
        -sdk "$SDK_PATH" \
        -target "$TARGET_TRIPLE" \
        -application-extension \
        -Xlinker -e -Xlinker _NSExtensionMain \
        -I "$BIN_PATH" \
        -I "$REPO/Sources/CCRC32C/include" \
        -Xcc -fmodule-map-file="$MOD_DIR/CCRC32C.modulemap" \
        -L "$BIN_PATH" \
        -lXVolumeFS -lXVolumeCore \
        -framework FSKit -framework ExtensionFoundation -framework Foundation \
        -parse-as-library \
        apps/xVolumeFSExtension/xVolumeFSExtension.swift \
        -o "$APP_BUNDLE/Contents/Extensions/xVolumeFSExtension.appex/Contents/MacOS/xVolumeFSExtension"

    # 3. Compile DockTilePlugin
    echo "Compiling DockTilePlugin..."
    xcrun swiftc -O -swift-version 6 \
        -sdk "$SDK_PATH" \
        -target "$TARGET_TRIPLE" \
        -emit-library \
        -framework AppKit -framework Foundation \
        apps/DockTilePlugin/Sources/DockTilePlugin.swift \
        -o "$APP_BUNDLE/Contents/PlugIns/xVolume Dock.docktileplugin/Contents/MacOS/xVolume Dock"
    cp "apps/DockTilePlugin/DockIcon.png" \
       "$APP_BUNDLE/Contents/PlugIns/xVolume Dock.docktileplugin/Contents/Resources/DockIcon.png"

    # 4. Compile Container App (xVolume)
    echo "Compiling Container App ($APP_NAME)..."
    APP_SOURCES=()
    while IFS= read -r f; do
        APP_SOURCES+=("$f")
    done < <(find apps/xVolumeApp -name '*.swift' | sort)

    xcrun swiftc -O -swift-version 6 \
        -sdk "$APP_SDK_PATH" \
        -target "$TARGET_TRIPLE" \
        -I "$MOD_DIR" \
        -I "$REPO/Sources/CCRC32C/include" \
        -Xcc -fmodule-map-file="$MOD_DIR/CCRC32C.modulemap" \
        -L "$MOD_DIR" \
        -lXVolumeCore \
        -framework AppKit -framework SwiftUI -framework Combine -framework ServiceManagement -framework SystemExtensions -framework Security -framework CoreServices \
        -parse-as-library \
        "${APP_SOURCES[@]}" \
        -o "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
    rm -rf "$MOD_DIR"

    # 5. Process Info.plist files with Xcode variable substitutions
    substitute_plist "apps/xVolumeApp/Info.plist" \
        "$APP_BUNDLE/Contents/Info.plist" \
        "$APP_NAME" "$APP_ID" "$APP_NAME"

    substitute_plist "apps/xVolumeFSExtension/Info.plist" \
        "$APP_BUNDLE/Contents/Extensions/xVolumeFSExtension.appex/Contents/Info.plist" \
        "xVolumeFSExtension" "$FSKIT_ID" "xVolumeFSExtension"

    substitute_plist "apps/DockTilePlugin/Info.plist" \
        "$APP_BUNDLE/Contents/PlugIns/xVolume Dock.docktileplugin/Contents/Info.plist" \
        "xVolume Dock" "$DOCK_ID" "xVolume Dock"

    # 6. Copy localization bundles (*.lproj) and validate Localizable.strings
    if [ -d "apps/xVolumeApp/Resources" ]; then
        for lproj in apps/xVolumeApp/Resources/*.lproj; do
            [ -d "$lproj" ] || continue
            dst_lproj="$APP_BUNDLE/Contents/Resources/$(basename "$lproj")"
            rm -rf "$dst_lproj"
            cp -R "$lproj" "$dst_lproj"
            if [ -f "$dst_lproj/Localizable.strings" ]; then
                plutil -lint "$dst_lproj/Localizable.strings" >/dev/null
            fi
        done
    fi

    # 7. Build xvolume.icns for Finder / Launchpad / Dock display
    ICON_SRC="apps/DockTilePlugin/DockIcon.png"
    if [ ! -f "$ICON_SRC" ]; then
        ICON_SRC="apps/xVolumeApp/xvolume.icon/Assets/icon.png"
    fi
    if [ -f "$ICON_SRC" ]; then
        ICONSET_DIR="$OUT_DIR/xvolume.iconset"
        rm -rf "$ICONSET_DIR"
        mkdir -p "$ICONSET_DIR"
        for sz in 16 32 128 256 512; do
            sips -z "$sz" "$sz" "$ICON_SRC" --out "$ICONSET_DIR/icon_${sz}x${sz}.png" >/dev/null 2>&1
            sz2=$((sz * 2))
            sips -z "$sz2" "$sz2" "$ICON_SRC" --out "$ICONSET_DIR/icon_${sz}x${sz}@2x.png" >/dev/null 2>&1
        done
        iconutil -c icns "$ICONSET_DIR" -o "$APP_BUNDLE/Contents/Resources/xvolume.icns" >/dev/null 2>&1 || true
        rm -rf "$ICONSET_DIR"
        plutil -replace CFBundleIconFile -string "xvolume" "$APP_BUNDLE/Contents/Info.plist"
        plutil -replace CFBundleIconName -string "xvolume" "$APP_BUNDLE/Contents/Info.plist"
    fi
fi

if [ "$ENABLE_DRIVERKIT" -eq 1 ]; then
    if [ "$DRIVERKIT_TEAM_PINNED" -eq 1 ]; then
        "$REPO/scripts/verify-app-bundle.sh" --driverkit --driverkit-team-pinned "$APP_BUNDLE"
    else
        "$REPO/scripts/verify-app-bundle.sh" --driverkit "$APP_BUNDLE"
    fi
else
    "$REPO/scripts/verify-app-bundle.sh" "$APP_BUNDLE"
fi

# Ensure LaunchServices does not keep the unsigned build or DerivedData products registered
LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [ -x "$LSREG" ]; then
    "$LSREG" -u "$APP_BUNDLE" >/dev/null 2>&1 || true
    [ -n "${FOUND_APP:-}" ] && "$LSREG" -u "$FOUND_APP" >/dev/null 2>&1 || true
    [ -n "${FOUND_DAEMON_APP:-}" ] && "$LSREG" -u "$FOUND_DAEMON_APP" >/dev/null 2>&1 || true
fi

echo "Built and verified unsigned bundle at: $APP_BUNDLE"
