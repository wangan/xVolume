#!/bin/bash
#
# install-build-tools.sh — xcodegen and create-dmg at pinned versions, each
# verified before anything runs it. CI and release both install through here.
#
#   scripts/install-build-tools.sh <dir> [xcodegen] [create-dmg]
#
# With no tool names, installs both. Each tool's directory is appended to
# $GITHUB_PATH when that is set (so later workflow steps find it) and printed.
#
# Why not `brew install`: the release job runs these with the signing
# certificates, the notary key and the Sparkle private key on the machine, and
# a Homebrew formula is whatever the tap says today. And xcodegen's output is
# what CI's drift check compares the committed .pbxproj against, so a new
# xcodegen arriving unannounced could fail every build over a project nobody
# touched. To move a pin: change the version and its hash or commit here, and
# regenerate the project with that xcodegen in the same change.

set -euo pipefail

XCODEGEN_VERSION=2.46.0
# GitHub's own sha256 digest and REST API asset ID for the release asset `xcodegen.zip`.
XCODEGEN_SHA256=4d9e34b62172d645eed6457cac13fc222569974098ef4ee9c3368bedf0196806
XCODEGEN_ASSET_ID=478866069
SPARKLE_VERSION=2.10.1
# Pinned Sparkle binary artifact (`Sparkle-for-Swift-Package-Manager.zip`) sha256,
# GitHub release asset ID, and SwiftPM sharedBinaryArtifactsCacheDirectory key
# (`artifact.url.absoluteString.spm_mangledToC99ExtendedIdentifier()`).
SPARKLE_SHA256=4c2e48a3e50ebcc2c88a58a4c7264a1a99c3c31857ce754357afb9cdb323022a
SPARKLE_ASSET_ID=673946482
SPARKLE_CACHE_KEY=https___github_com_sparkle_project_Sparkle_releases_download_2_10_1_Sparkle_for_Swift_Package_Manager_zip
CREATE_DMG_TAG=v1.3.0
# The commit the tag names; a tag can be moved, a commit hash cannot.
CREATE_DMG_COMMIT=a2b71d0fda6d0df2a86dc7f67082d4d73e84c59f

dest=${1:?usage: install-build-tools.sh <dir> [xcodegen] [create-dmg] [sparkle]}
shift
tools=("$@")
[ ${#tools[@]} -gt 0 ] || tools=(xcodegen create-dmg)
mkdir -p "$dest"

publish() {
    [ -n "${GITHUB_PATH:-}" ] && echo "$1" >> "$GITHUB_PATH"
    echo "$1"
}

download_verified_zip() {
    local label=$1
    local zip=$2
    local expected_sha256=$3
    local api_url=$4
    local web_url=$5
    local gh_token="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
    local max_attempts=6
    local max_elapsed=180
    local start_ts=$SECONDS
    local attempt=1
    local elapsed remaining max_time connect_timeout target_url rc sleep_sec
    local -a curl_args

    while [ "$attempt" -le "$max_attempts" ]; do
        elapsed=$(( SECONDS - start_ts ))
        remaining=$(( max_elapsed - elapsed ))
        if [ "$remaining" -le 0 ]; then
            echo "$label download budget (${max_elapsed}s) exhausted before attempt $attempt" >&2
            break
        fi
        max_time=35
        if [ "$remaining" -lt "$max_time" ]; then
            max_time=$remaining
        fi
        connect_timeout=15
        if [ "$max_time" -lt "$connect_timeout" ]; then
            connect_timeout=$max_time
        fi
        rm -f "$zip"
        curl_args=(-fsSL --connect-timeout "$connect_timeout" --max-time "$max_time" -o "$zip")
        if [ $(( attempt % 2 )) -eq 1 ]; then
            curl_args+=(-H "Accept: application/octet-stream")
            if [ -n "$gh_token" ]; then
                curl_args+=(-H "Authorization: Bearer $gh_token")
            fi
            target_url="$api_url"
        else
            target_url="$web_url"
        fi
        if curl "${curl_args[@]}" "$target_url"; then
            if echo "$expected_sha256  $zip" | shasum -a 256 -c - >/dev/null 2>&1; then
                break
            fi
            echo "$label download attempt $attempt/$max_attempts: sha256 mismatch on partial response" >&2
        else
            rc=$?
            echo "$label download attempt $attempt/$max_attempts: curl exited $rc ($target_url)" >&2
        fi
        rm -f "$zip"
        elapsed=$(( SECONDS - start_ts ))
        remaining=$(( max_elapsed - elapsed ))
        if [ "$attempt" -ge "$max_attempts" ] || [ "$remaining" -le 0 ]; then
            break
        fi
        sleep_sec=$(( attempt * 3 ))
        if [ "$sleep_sec" -gt "$remaining" ]; then
            sleep_sec=$remaining
        fi
        [ "$sleep_sec" -gt 0 ] && sleep "$sleep_sec"
        attempt=$(( attempt + 1 ))
    done
    [ -f "$zip" ] || { echo "$label download failed after $attempt attempt(s)" >&2; exit 1; }
    echo "$expected_sha256  $zip" | shasum -a 256 -c - >/dev/null \
        || { echo "$label does not match its pinned hash" >&2; exit 1; }
}

for tool in "${tools[@]}"; do
    case "$tool" in
    xcodegen)
        zip="$dest/xcodegen-$XCODEGEN_VERSION.zip"
        download_verified_zip \
            "xcodegen $XCODEGEN_VERSION" \
            "$zip" \
            "$XCODEGEN_SHA256" \
            "https://api.github.com/repos/yonaskolb/XcodeGen/releases/assets/$XCODEGEN_ASSET_ID" \
            "https://github.com/yonaskolb/XcodeGen/releases/download/$XCODEGEN_VERSION/xcodegen.zip"
        rm -rf "$dest/xcodegen-$XCODEGEN_VERSION"
        unzip -q "$zip" -d "$dest/xcodegen-$XCODEGEN_VERSION"
        # Run from where it unpacked: xcodegen finds its setting presets
        # relative to its own binary.
        bin=$(find "$dest/xcodegen-$XCODEGEN_VERSION" -type f -name xcodegen -perm -100 | head -1)
        [ -n "$bin" ] || { echo "no xcodegen binary in the $XCODEGEN_VERSION release" >&2; exit 1; }
        publish "$(dirname "$bin")"
        ;;
    sparkle)
        zip="$dest/Sparkle-$SPARKLE_VERSION.zip"
        download_verified_zip \
            "sparkle $SPARKLE_VERSION" \
            "$zip" \
            "$SPARKLE_SHA256" \
            "https://api.github.com/repos/sparkle-project/Sparkle/releases/assets/$SPARKLE_ASSET_ID" \
            "https://github.com/sparkle-project/Sparkle/releases/download/$SPARKLE_VERSION/Sparkle-for-Swift-Package-Manager.zip"
        cache_dir="${SWIFTPM_CACHE_DIR:-$HOME/Library/Caches/org.swift.swiftpm}/artifacts"
        mkdir -p "$cache_dir"
        cached_zip="$cache_dir/$SPARKLE_CACHE_KEY"
        cp -f "$zip" "$cached_zip"
        echo "$SPARKLE_SHA256  $cached_zip" | shasum -a 256 -c - >/dev/null \
            || { echo "cached sparkle $SPARKLE_VERSION does not match its pinned hash" >&2; exit 1; }
        echo "$cached_zip"
        ;;
    create-dmg)
        dir="$dest/create-dmg"
        rm -rf "$dir"
        git -c advice.detachedHead=false clone -q --depth 1 --branch "$CREATE_DMG_TAG" \
            https://github.com/create-dmg/create-dmg "$dir"
        got=$(git -C "$dir" rev-parse HEAD)
        [ "$got" = "$CREATE_DMG_COMMIT" ] \
            || { echo "create-dmg $CREATE_DMG_TAG is $got, pinned $CREATE_DMG_COMMIT" >&2; exit 1; }
        # The script finds its support/ directory beside itself.
        publish "$dir"
        ;;
    *)
        echo "unknown tool: $tool" >&2
        exit 2
        ;;
    esac
done
