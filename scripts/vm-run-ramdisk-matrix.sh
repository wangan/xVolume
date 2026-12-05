#!/bin/bash
# vm-run-ramdisk-matrix.sh — Host-side orchestrator for isolated DriverKit
# `XVOLUME_DEXT_RAM_DISK=1` filesystem validation inside a SIP-off Apple Silicon
# macOS guest VM over SSH.
#
# Safety guarantees:
# - Never modifies any tracked/untracked file in the host repository.
# - Never touches host SIP, Keychain, xcode-select, systemextensionsctl,
#   diskutil, xvolctl, mounts, NAS, SMB, or Time Machine.
# - Verifies over SSH that the remote machine is a VM (`kern.hv_vmm_present=1`)
#   with SIP disabled (`csrutil status`) before deploying or running checks.
# - Automatically restores the APFS CoW VM snapshot via `vz-macos-vm snapshot-restore`
#   if a check wedges SSH (or leaves a blocked VFS mount when --vm-dir is given).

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

VM_SSH="${VM_SSH:-}"
VM_PASS="${XVOLUME_VM_PASS:-}"
VM_DIR="${VM_DIR:-}"
SNAPSHOT_NAME="${SNAPSHOT_NAME:-baseline}"
VZ_BIN="${VZ_BIN:-}"
OUT_DIR="${OUT_DIR:-/tmp/xvolume-vm-ramdisk-matrix-$(date +%Y%m%d-%H%M%S)}"
BUILD_WHERE="${BUILD_WHERE:-host}"
XVOLUME_MAX_SEGMENT_BYTES="${XVOLUME_MAX_SEGMENT_BYTES:-}"
XVOLUME_DMA_ALIGNMENT_BYTES="${XVOLUME_DMA_ALIGNMENT_BYTES:-}"
ALLOW_27_2_DATABUFFER="${ALLOW_27_2_DATABUFFER:-1}"
FS_LIST="${FS_LIST:-exfat exfat-part apfs}"
ENABLE_DTRACE="${ENABLE_DTRACE:-0}"
STEP_TIMEOUT_SEC="${STEP_TIMEOUT_SEC:-150}"
BUILD_NUMBER="${BUILD_NUMBER:-}"
RESTORE_ON_BLOCK="${RESTORE_ON_BLOCK:-1}"

VM_TEAM_ID="XVOLVM0001"
APP_ID="io.wangan.xvolume"
CLIENT_ID="${APP_ID}.daemon"
DEXT_ID="${APP_ID}.dext"
GUEST_APP_PATH="/Applications/xVolume DriverKit.app"
GUEST_CTL_PATH="${GUEST_APP_PATH}/Contents/Helpers/${CLIENT_ID}.app/Contents/MacOS/xvolctl"

usage() {
  cat <<'EOF'
Usage:
  VM_SSH=user@ip scripts/vm-run-ramdisk-matrix.sh [options]

Options:
  --vm-ssh <user@ip>            Guest VM SSH target (or env VM_SSH)
  --vm-dir <dir>                Host vz-macos-vm bundle directory for automatic
                                APFS CoW snapshot-restore + headless reboot on wedge
  --snapshot <name>             Snapshot name in <vm-dir>/snapshots/<name> (default: baseline)
  --vz-bin <path>               Path to compiled vz-macos-vm binary
  --out-dir <dir>               Host directory for logs and matrix-summary.json
  --build-where <host|guest|skip>
                                Build unsigned RAM-disk bundle on host via DEVELOPER_DIR (default),
                                build inside guest VM, or skip deploy if already active
  --max-segment-bytes <bytes>   Override XVOLUME_MAX_SEGMENT_BYTES_OVERRIDE (default: auto 4096 on <27.3, 65536 on 27.3+)
  --dma-alignment <bytes>       Override XVOLUME_DMA_ALIGNMENT_BYTES_OVERRIDE (default: auto 1)
  --no-27-2-databuffer          Omit XVOLUME_ALLOW_27_2_DATABUFFER=1 (for 27.3+ only)
  --fs-list "<fs...>"           Space-separated FS list (default: "exfat exfat-part apfs")
  --dtrace                      Stream optional IOSCSIParallelFamily + APFS dtrace trace per step
  --step-timeout <seconds>      Per-step SSH timeout before declaring wedge (default: 150)
  --build-number <1..9999>      Explicit CFBundleVersion override for the RAM-disk dext
  --developer-dir <path>        Process-scoped DEVELOPER_DIR override
  -h, --help                    Show this help message

Environment variables:
  VM_SSH, XVOLUME_VM_PASS, VM_DIR, SNAPSHOT_NAME, VZ_BIN, OUT_DIR, BUILD_WHERE,
  XVOLUME_MAX_SEGMENT_BYTES, XVOLUME_DMA_ALIGNMENT_BYTES, ALLOW_27_2_DATABUFFER,
  FS_LIST, ENABLE_DTRACE, STEP_TIMEOUT_SEC, DEVELOPER_DIR
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --vm-ssh)
      [[ $# -ge 2 ]] || { echo "ERROR: --vm-ssh requires user@ip" >&2; exit 64; }
      VM_SSH="$2"; shift 2 ;;
    --vm-dir)
      [[ $# -ge 2 ]] || { echo "ERROR: --vm-dir requires path" >&2; exit 64; }
      VM_DIR="$2"; shift 2 ;;
    --snapshot)
      [[ $# -ge 2 ]] || { echo "ERROR: --snapshot requires name" >&2; exit 64; }
      SNAPSHOT_NAME="$2"; shift 2 ;;
    --vz-bin)
      [[ $# -ge 2 ]] || { echo "ERROR: --vz-bin requires path" >&2; exit 64; }
      VZ_BIN="$2"; shift 2 ;;
    --out-dir)
      [[ $# -ge 2 ]] || { echo "ERROR: --out-dir requires path" >&2; exit 64; }
      OUT_DIR="$2"; shift 2 ;;
    --build-where)
      [[ $# -ge 2 ]] || { echo "ERROR: --build-where requires host|guest|skip" >&2; exit 64; }
      BUILD_WHERE="$2"; shift 2 ;;
    --max-segment-bytes)
      [[ $# -ge 2 ]] || { echo "ERROR: --max-segment-bytes requires integer" >&2; exit 64; }
      XVOLUME_MAX_SEGMENT_BYTES="$2"; shift 2 ;;
    --dma-alignment)
      [[ $# -ge 2 ]] || { echo "ERROR: --dma-alignment requires power-of-two integer" >&2; exit 64; }
      XVOLUME_DMA_ALIGNMENT_BYTES="$2"; shift 2 ;;
    --no-27-2-databuffer)
      ALLOW_27_2_DATABUFFER="0"; shift ;;
    --fs-list)
      [[ $# -ge 2 ]] || { echo "ERROR: --fs-list requires quoted list" >&2; exit 64; }
      FS_LIST="$2"; shift 2 ;;
    --dtrace)
      ENABLE_DTRACE="1"; shift ;;
    --step-timeout)
      [[ $# -ge 2 ]] || { echo "ERROR: --step-timeout requires seconds" >&2; exit 64; }
      STEP_TIMEOUT_SEC="$2"; shift 2 ;;
    --build-number)
      [[ $# -ge 2 ]] || { echo "ERROR: --build-number requires integer" >&2; exit 64; }
      BUILD_NUMBER="$2"; shift 2 ;;
    --developer-dir)
      [[ $# -ge 2 ]] || { echo "ERROR: --developer-dir requires path" >&2; exit 64; }
      DEVELOPER_DIR="$2"; shift 2 ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      usage >&2
      exit 64 ;;
  esac
done

if [[ -z "$VM_SSH" ]]; then
  echo "ERROR: VM_SSH (or --vm-ssh <user@ip>) is required." >&2
  usage >&2
  exit 64
fi

case "$BUILD_WHERE" in
  host|guest|skip) ;;
  *)
    echo "ERROR: Invalid --build-where '$BUILD_WHERE' (expected host, guest, or skip)" >&2
    exit 64 ;;
esac

if [[ -n "$XVOLUME_MAX_SEGMENT_BYTES" ]]; then
  if ! [[ "$XVOLUME_MAX_SEGMENT_BYTES" =~ ^[0-9]+$ ]] || \
     (( XVOLUME_MAX_SEGMENT_BYTES < 512 || XVOLUME_MAX_SEGMENT_BYTES > 65536 || XVOLUME_MAX_SEGMENT_BYTES % 512 != 0 )); then
    echo "ERROR: XVOLUME_MAX_SEGMENT_BYTES must be a multiple of 512 in 512..65536 (e.g. 4096, 16384, 65536)" >&2
    exit 64
  fi
fi

if [[ -n "$XVOLUME_DMA_ALIGNMENT_BYTES" ]]; then
  if ! [[ "$XVOLUME_DMA_ALIGNMENT_BYTES" =~ ^[0-9]+$ ]] || \
     (( XVOLUME_DMA_ALIGNMENT_BYTES < 1 || XVOLUME_DMA_ALIGNMENT_BYTES > 16384 || (XVOLUME_DMA_ALIGNMENT_BYTES & (XVOLUME_DMA_ALIGNMENT_BYTES - 1)) != 0 )); then
    echo "ERROR: XVOLUME_DMA_ALIGNMENT_BYTES must be a power of two in 1..16384 (e.g. 1, 4096)" >&2
    exit 64
  fi
fi

mkdir -p "$OUT_DIR"

SSH_OPTS=(
  -o BatchMode=yes
  -o ConnectTimeout=8
  -o ServerAliveInterval=5
  -o ServerAliveCountMax=3
  -o StrictHostKeyChecking=accept-new
)

vm_ssh() {
  ssh "${SSH_OPTS[@]}" "$VM_SSH" "$@"
}

vm_sudo_cmd() {
  local cmd="$1"
  if [[ -n "$VM_PASS" ]]; then
    vm_ssh "printf '%s\n' '$VM_PASS' | sudo -S bash -lc $(printf '%q' "$cmd")"
  else
    vm_ssh "sudo -n bash -lc $(printf '%q' "$cmd")"
  fi
}

ssh_is_alive() {
  ssh -o BatchMode=yes -o ConnectTimeout=6 "$VM_SSH" true >/dev/null 2>&1
}

wait_for_ssh() {
  local timeout_sec="${1:-180}"
  local elapsed=0
  echo "== Waiting for guest SSH ($VM_SSH, timeout=${timeout_sec}s)..."
  while (( elapsed < timeout_sec )); do
    if ssh_is_alive; then
      return 0
    fi
    sleep 5
    elapsed=$(( elapsed + 5 ))
  done
  echo "ERROR: Timed out waiting for SSH on $VM_SSH after ${timeout_sec}s" >&2
  return 1
}

ensure_vz_bin() {
  if [[ -n "$VZ_BIN" && -x "$VZ_BIN" ]]; then
    return 0
  fi
  if [[ -x "$REPO_ROOT/.build/vz-macos-vm" ]]; then
    VZ_BIN="$REPO_ROOT/.build/vz-macos-vm"
    return 0
  fi
  VZ_BIN="$OUT_DIR/bin/vz-macos-vm"
  DEVELOPER_DIR="$DEVELOPER_DIR" "$SCRIPT_DIR/build-vz-macos-vm.sh" --output "$VZ_BIN"
}

# Verify that $VM_SSH is genuinely a SIP-off virtual machine, never the host Mac!
verify_guest_safety_gates() {
  echo "== Verifying guest VM safety gates on $VM_SSH"
  local vmm csr
  vmm="$(vm_ssh 'sysctl -n kern.hv_vmm_present 2>/dev/null || echo 0' | tr -d '[:space:]')"
  if [[ "$vmm" != "1" ]]; then
    echo "REFUSING TO RUN: Remote target $VM_SSH reports kern.hv_vmm_present=$vmm (expected 1 inside a VM)!" >&2
    exit 1
  fi
  csr="$(vm_ssh 'csrutil status 2>&1 || true')"
  printf '%s\n' "$csr" > "$OUT_DIR/guest-csrutil-status.txt"
  if ! printf '%s\n' "$csr" | grep -qi "disabled"; then
    echo "REFUSING TO RUN: Guest VM SIP is not disabled ($csr). Boot with 'vz-macos-vm boot --recovery' and run 'csrutil disable' first." >&2
    exit 1
  fi
  vm_ssh 'sw_vers; uname -a; systemextensionsctl list || true' > "$OUT_DIR/guest-preflight.txt" 2>&1
}

compute_next_build_number() {
  if [[ -n "$BUILD_NUMBER" ]]; then
    echo "$BUILD_NUMBER"
    return 0
  fi
  local max_ver
  max_ver="$(
    vm_ssh "systemextensionsctl list 2>/dev/null || true" | python3 -c '
import re, sys
nums = [int(m.group(1)) for m in re.finditer(r"\([^/)]+/([0-9]+)\)", sys.stdin.read())]
print(max(nums) + 1 if nums else 100)
'
  )"
  echo "$max_ver"
}

stage_unsigned_ramdisk_app_on_host() {
  local build_num="$1"
  local stage_root="$OUT_DIR/host-stage-v${build_num}"
  local pkg_dir="$stage_root/Package"
  local app_dir="$stage_root/unsigned/xVolume DriverKit.app"
  local contents="$app_dir/Contents"
  local helper="$contents/Helpers/${CLIENT_ID}.app"
  local build_log="$stage_root/build.log"

  rm -rf "$stage_root"
  mkdir -p "$pkg_dir" "$contents/MacOS" "$helper/Contents/MacOS"

  cp "$REPO_ROOT/Package.swift" "$pkg_dir/Package.swift"
  cp "$REPO_ROOT/Package.resolved" "$pkg_dir/Package.resolved"
  cp -R "$REPO_ROOT/Sources" "$pkg_dir/Sources"
  cp -R "$REPO_ROOT/Tests" "$pkg_dir/Tests"
  rsync -a --exclude build --exclude xcuserdata --exclude project.xcworkspace \
    "$REPO_ROOT/apps/" "$pkg_dir/apps/"

  echo "== Building isolated DriverKit RAM-disk bundle (v${build_num}, maxSeg=${XVOLUME_MAX_SEGMENT_BYTES:-auto-4096-pre27.3/65536-swio}, align=${XVOLUME_DMA_ALIGNMENT_BYTES:-auto-1}) -> $app_dir"
  DEVELOPER_DIR="$DEVELOPER_DIR" /usr/bin/xcrun swift build \
    --package-path "$pkg_dir" \
    -c release \
    --scratch-path "$stage_root/SwiftPM" \
    -Xswiftc -DXVOLUME_DRIVERKIT \
    -Xswiftc -DXVOLUME_DRIVERKIT_STANDALONE \
    --product xvolctl >>"$build_log" 2>&1

  local bin_dir
  bin_dir="$(DEVELOPER_DIR="$DEVELOPER_DIR" /usr/bin/xcrun swift build \
    --package-path "$pkg_dir" \
    -c release \
    --scratch-path "$stage_root/SwiftPM" \
    --show-bin-path)"
  cp "$bin_dir/xvolctl" "$helper/Contents/MacOS/xvolctl"

  DEVELOPER_DIR="$DEVELOPER_DIR" /usr/bin/xcrun swiftc \
    -O -swift-version 5 \
    "$pkg_dir/apps/xVolumeDextActivator/DextActivator.swift" \
    -framework SystemExtensions \
    -o "$contents/MacOS/xVolumeDextActivator" >>"$build_log" 2>&1

  local standalone_info="$stage_root/DriverKitStandaloneDext-Info.plist"
  python3 - "$pkg_dir/apps/xVolumeDext/Info.plist" "$standalone_info" "$build_num" "$VM_TEAM_ID" "$APP_ID" "$CLIENT_ID" "$DEXT_ID" "$contents/Info.plist" "$helper/Contents/Info.plist" <<'PY'
import json, pathlib, plistlib, sys
src_plist, dst_plist, ver, team, app_id, client_id, dext_id, app_info, helper_info = sys.argv[1:]
info = plistlib.loads(pathlib.Path(src_plist).read_bytes())
info = json.loads(
    json.dumps(info)
    .replace("io.wangan.xvolume.dext", dext_id)
    .replace("xVolumeVirtualHBA", "xVolumeStandaloneVirtualHBA")
)
info["CFBundleShortVersionString"] = "0.9.0"
info["CFBundleVersion"] = ver
info["XVolumeDriverKitStandalone"] = True
info["XVolumeDriverKitAuthMode"] = "team-pinned"
info["XVolumeDriverKitTeamIdentifier"] = team
info["XVolumeDriverKitClientIdentifier"] = f"{team}.{client_id}"
props = info["IOKitPersonalities"]["xVolumeController"]["UserClientProperties"]
props["IOServiceDEXTEntitlements"] = [
    "com.apple.developer.team-identifier",
    "com.apple.application-identifier",
]
pathlib.Path(dst_plist).write_bytes(plistlib.dumps(info))

for target_path, bid, exe in [
    (app_info, app_id, "xVolumeDextActivator"),
    (helper_info, client_id, "xvolctl"),
]:
    pathlib.Path(target_path).write_bytes(plistlib.dumps({
        "CFBundleIdentifier": bid,
        "CFBundleExecutable": exe,
        "CFBundleName": "xVolume DriverKit",
        "CFBundlePackageType": "APPL",
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleShortVersionString": "0.9.0",
        "CFBundleVersion": ver,
        "LSBackgroundOnly": True,
        "XVolumeDriverKitStandalone": True,
        "XVolumeDriverKitTeamIdentifier": team,
    }))
PY

  local defs="GCC_PREPROCESSOR_DEFINITIONS=\$(inherited) XVOLUME_DEXT_RAM_DISK=1 XVOLUME_TEAM_PINNED_USERCLIENT=1 XVOLUME_USERCLIENT_TEAM_ID=\\\"${VM_TEAM_ID}\\\""
  if [[ "$ALLOW_27_2_DATABUFFER" == "1" ]]; then
    defs="$defs XVOLUME_ALLOW_27_2_DATABUFFER=1"
  fi
  if [[ -n "$XVOLUME_MAX_SEGMENT_BYTES" ]]; then
    defs="$defs XVOLUME_MAX_SEGMENT_BYTES_OVERRIDE=${XVOLUME_MAX_SEGMENT_BYTES}"
  fi
  if [[ -n "$XVOLUME_DMA_ALIGNMENT_BYTES" ]]; then
    defs="$defs XVOLUME_DMA_ALIGNMENT_BYTES_OVERRIDE=${XVOLUME_DMA_ALIGNMENT_BYTES}"
  fi

  DEVELOPER_DIR="$DEVELOPER_DIR" /usr/bin/xcodebuild \
    -project "$pkg_dir/apps/xVolume.xcodeproj" \
    -scheme "xVolumeDext" \
    -configuration Release \
    -derivedDataPath "$stage_root/DerivedDext" \
    CODE_SIGNING_ALLOWED=NO \
    REGISTER_APP_WITH_LAUNCH_SERVICES=NO \
    "PRODUCT_BUNDLE_IDENTIFIER=$DEXT_ID" \
    "PRODUCT_NAME=$DEXT_ID" \
    "EXECUTABLE_NAME=$DEXT_ID" \
    "INFOPLIST_FILE=$standalone_info" \
    "$defs" \
    build >>"$build_log" 2>&1

  local built_dext
  built_dext="$(find "$stage_root/DerivedDext/Build/Products" -name "${DEXT_ID}.dext" -type d | grep -v '\.dSYM' | head -n 1)"
  if [[ -z "$built_dext" || ! -d "$built_dext" ]]; then
    echo "ERROR: Could not locate built ${DEXT_ID}.dext (see $build_log)" >&2
    exit 1
  fi
  mkdir -p "$contents/Library/SystemExtensions"
  cp -R "$built_dext" "$contents/Library/SystemExtensions/${DEXT_ID}.dext"
  printf '%s\n' "$app_dir"
}

sign_and_activate_in_guest() {
  local build_num="$1"
  local remote_stage="/tmp/xvolume-ramdisk-stage-v${build_num}"

  if [[ "$BUILD_WHERE" == "host" ]]; then
    local staged_app
    staged_app="$(stage_unsigned_ramdisk_app_on_host "$build_num")"
    vm_ssh "rm -rf '$remote_stage' && mkdir -p '$remote_stage'"
    rsync -a --delete -e "ssh ${SSH_OPTS[*]}" "$staged_app/" "$VM_SSH:$remote_stage/app.bundle/"
  elif [[ "$BUILD_WHERE" == "guest" ]]; then
    echo "== Syncing repository to guest ~/xvolume-vm-ramdisk for in-guest build"
    vm_ssh "mkdir -p ~/xvolume-vm-ramdisk"
    rsync -a --delete \
      --exclude .build --exclude .git --exclude apps/build --exclude .swiftpm \
      -e "ssh ${SSH_OPTS[*]}" "$REPO_ROOT/" "$VM_SSH:~/xvolume-vm-ramdisk/repo/"
    vm_ssh "bash -lc '
      set -euo pipefail
      STAGE=\"$remote_stage\"
      REPO=\"\$HOME/xvolume-vm-ramdisk/repo\"
      rm -rf \"\$STAGE\"
      mkdir -p \"\$STAGE/app.bundle/Contents/MacOS\" \"\$STAGE/app.bundle/Contents/Helpers/${CLIENT_ID}.app/Contents/MacOS\" \"\$STAGE/app.bundle/Contents/Library/SystemExtensions\"
      swift build --package-path \"\$REPO\" -c release -Xswiftc -DXVOLUME_DRIVERKIT -Xswiftc -DXVOLUME_DRIVERKIT_STANDALONE --product xvolctl
      BIN=\$(swift build --package-path \"\$REPO\" -c release --show-bin-path)
      cp \"\$BIN/xvolctl\" \"\$STAGE/app.bundle/Contents/Helpers/${CLIENT_ID}.app/Contents/MacOS/xvolctl\"
      swiftc -O -swift-version 5 \"\$REPO/apps/xVolumeDextActivator/DextActivator.swift\" -framework SystemExtensions -o \"\$STAGE/app.bundle/Contents/MacOS/xVolumeDextActivator\"
      python3 - \"\$REPO/apps/xVolumeDext/Info.plist\" \"\$STAGE/standalone-info.plist\" \"$build_num\" \"$VM_TEAM_ID\" \"$APP_ID\" \"$CLIENT_ID\" \"$DEXT_ID\" \"\$STAGE/app.bundle/Contents/Info.plist\" \"\$STAGE/app.bundle/Contents/Helpers/${CLIENT_ID}.app/Contents/Info.plist\" <<\"PY\"
import json, pathlib, plistlib, sys
src_plist, dst_plist, ver, team, app_id, client_id, dext_id, app_info, helper_info = sys.argv[1:]
info = plistlib.loads(pathlib.Path(src_plist).read_bytes())
info = json.loads(json.dumps(info).replace(\"io.wangan.xvolume.dext\", dext_id).replace(\"xVolumeVirtualHBA\", \"xVolumeStandaloneVirtualHBA\"))
info[\"CFBundleShortVersionString\"] = \"0.9.0\"
info[\"CFBundleVersion\"] = ver
info[\"XVolumeDriverKitStandalone\"] = True
info[\"XVolumeDriverKitAuthMode\"] = \"team-pinned\"
info[\"XVolumeDriverKitTeamIdentifier\"] = team
info[\"XVolumeDriverKitClientIdentifier\"] = f\"{team}.{client_id}\"
info[\"IOKitPersonalities\"][\"xVolumeController\"][\"UserClientProperties\"][\"IOServiceDEXTEntitlements\"] = [\"com.apple.developer.team-identifier\", \"com.apple.application-identifier\"]
pathlib.Path(dst_plist).write_bytes(plistlib.dumps(info))
for p, b, e in [(app_info, app_id, \"xVolumeDextActivator\"), (helper_info, client_id, \"xvolctl\")]:
    pathlib.Path(p).write_bytes(plistlib.dumps({\"CFBundleIdentifier\": b, \"CFBundleExecutable\": e, \"CFBundleName\": \"xVolume DriverKit\", \"CFBundlePackageType\": \"APPL\", \"CFBundleInfoDictionaryVersion\": \"6.0\", \"CFBundleShortVersionString\": \"0.9.0\", \"CFBundleVersion\": ver, \"LSBackgroundOnly\": True, \"XVolumeDriverKitStandalone\": True, \"XVolumeDriverKitTeamIdentifier\": team}))
PY
      DEFS=\"GCC_PREPROCESSOR_DEFINITIONS=\\\$(inherited) XVOLUME_DEXT_RAM_DISK=1 XVOLUME_TEAM_PINNED_USERCLIENT=1 XVOLUME_USERCLIENT_TEAM_ID=\\\\\\\"${VM_TEAM_ID}\\\\\\\"\"
      if [[ \"${ALLOW_27_2_DATABUFFER}\" == \"1\" ]]; then
        DEFS=\"\$DEFS XVOLUME_ALLOW_27_2_DATABUFFER=1\"
      fi
      if [[ -n \"${XVOLUME_MAX_SEGMENT_BYTES}\" ]]; then
        DEFS=\"\$DEFS XVOLUME_MAX_SEGMENT_BYTES_OVERRIDE=${XVOLUME_MAX_SEGMENT_BYTES}\"
      fi
      if [[ -n \"${XVOLUME_DMA_ALIGNMENT_BYTES}\" ]]; then
        DEFS=\"\$DEFS XVOLUME_DMA_ALIGNMENT_BYTES_OVERRIDE=${XVOLUME_DMA_ALIGNMENT_BYTES}\"
      fi
      xcodebuild -project \"\$REPO/apps/xVolume.xcodeproj\" -scheme xVolumeDext -configuration Release -derivedDataPath \"\$STAGE/DerivedDext\" CODE_SIGNING_ALLOWED=NO REGISTER_APP_WITH_LAUNCH_SERVICES=NO PRODUCT_BUNDLE_IDENTIFIER=${DEXT_ID} PRODUCT_NAME=${DEXT_ID} EXECUTABLE_NAME=${DEXT_ID} INFOPLIST_FILE=\"\$STAGE/standalone-info.plist\" \"\$DEFS\" build
      DEXT_BUILT=\$(find \"\$STAGE/DerivedDext/Build/Products\" -name \"${DEXT_ID}.dext\" -type d | grep -v \"\\.dSYM\" | head -n 1)
      cp -R \"\$DEXT_BUILT\" \"\$STAGE/app.bundle/Contents/Library/SystemExtensions/${DEXT_ID}.dext\"
    '"
  fi

  echo "== Signing ad-hoc inside SIP-off guest VM and activating ${DEXT_ID} v${build_num}"
  vm_sudo_cmd "
    set -euo pipefail
    STAGE='$remote_stage'
    APP_DST='$GUEST_APP_PATH'
    systemextensionsctl developer on >/dev/null 2>&1 || true

    cat > \"\$STAGE/app.entitlements\" <<'EOF'
<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\"><dict>
  <key>com.apple.developer.system-extension.install</key><true/>
  <key>com.apple.developer.team-identifier</key><string>${VM_TEAM_ID}</string>
  <key>com.apple.application-identifier</key><string>${VM_TEAM_ID}.${APP_ID}</string>
</dict></plist>
EOF

    cat > \"\$STAGE/client.entitlements\" <<'EOF'
<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\"><dict>
  <key>com.apple.developer.team-identifier</key><string>${VM_TEAM_ID}</string>
  <key>com.apple.application-identifier</key><string>${VM_TEAM_ID}.${CLIENT_ID}</string>
</dict></plist>
EOF

    cat > \"\$STAGE/dext.entitlements\" <<'EOF'
<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\"><dict>
  <key>com.apple.developer.driverkit</key><true/>
  <key>com.apple.developer.driverkit.family.scsicontroller</key><true/>
  <key>com.apple.developer.driverkit.allow-any-userclient-access</key><true/>
  <key>com.apple.developer.team-identifier</key><string>${VM_TEAM_ID}</string>
  <key>com.apple.application-identifier</key><string>${VM_TEAM_ID}.${DEXT_ID}</string>
  <key>get-task-allow</key><true/>
</dict></plist>
EOF

    /usr/bin/codesign --force --sign - --timestamp=none --entitlements \"\$STAGE/client.entitlements\" \"\$STAGE/app.bundle/Contents/Helpers/${CLIENT_ID}.app\"
    /usr/bin/codesign --force --sign - --timestamp=none --entitlements \"\$STAGE/dext.entitlements\" \"\$STAGE/app.bundle/Contents/Library/SystemExtensions/${DEXT_ID}.dext\"
    /usr/bin/codesign --force --sign - --timestamp=none --entitlements \"\$STAGE/app.entitlements\" \"\$STAGE/app.bundle\"

    mkdir -p \"\$APP_DST\"
    rsync -a --delete \"\$STAGE/app.bundle/\" \"\$APP_DST/\"
  "

  local act_rc=0
  vm_ssh "'$GUEST_APP_PATH/Contents/MacOS/xVolumeDextActivator' activate /tmp/xvolume-ramdisk-activation.json" \
    > "$OUT_DIR/activation-v${build_num}.log" 2>&1 || act_rc=$?
  vm_ssh "cat /tmp/xvolume-ramdisk-activation.json 2>/dev/null || true" > "$OUT_DIR/activation-v${build_num}.json"

  if (( act_rc == 2 )) || vm_ssh "systemextensionsctl list | grep '${DEXT_ID}' | grep -q -v 'activated enabled'"; then
    echo "== sysextd staged upgrade or requires reboot (rc=$act_rc); rebooting guest VM..."
    vm_sudo_cmd "reboot" >/dev/null 2>&1 || true
    sleep 15
    wait_for_ssh 180
  elif (( act_rc != 0 )); then
    echo "ERROR: Dext activation failed inside guest (rc=$act_rc). Check $OUT_DIR/activation-v${build_num}.json (if 'needs_user_approval', approve once in GUI System Settings -> Login Items & Extensions)." >&2
    exit 1
  fi

  vm_ssh "systemextensionsctl list" > "$OUT_DIR/systemextensions-active.txt"
  echo "== RAM-disk dext active:"
  grep "${DEXT_ID}" "$OUT_DIR/systemextensions-active.txt" || true
}

stop_local_vz_vm_if_locked() {
  [[ -n "$VM_DIR" ]] || return 0
  local lock_file="$VM_DIR/vm.lock"
  [[ -f "$lock_file" ]] || return 0
  local pid
  pid="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pid", 0))' "$lock_file" 2>/dev/null || echo 0)"
  if [[ "$pid" =~ ^[0-9]+$ ]] && (( pid > 0 )) && kill -0 "$pid" 2>/dev/null; then
    echo "== Stopping local vz-macos-vm PID $pid..."
    kill -TERM "$pid" 2>/dev/null || true
    for _ in $(seq 1 10); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 1
    done
    if kill -0 "$pid" 2>/dev/null; then
      echo "== Guest kernel wedged; sending second SIGTERM (vm.stop) and fallback SIGKILL to PID $pid..."
      kill -TERM "$pid" 2>/dev/null || true
      sleep 3
      kill -KILL "$pid" 2>/dev/null || true
      sleep 1
    fi
  fi
}

restore_vm_snapshot_and_reboot() {
  local reason="$1"
  local step_tag="$2"
  if [[ -z "$VM_DIR" ]]; then
    echo "WARNING: Cannot auto-restore VM snapshot ($reason) because --vm-dir was not provided." >&2
    return 1
  fi
  ensure_vz_bin
  echo "== Restoring APFS CoW snapshot '$SNAPSHOT_NAME' in $VM_DIR (reason: $reason)..."
  stop_local_vz_vm_if_locked
  "$VZ_BIN" snapshot-restore --vm-dir "$VM_DIR" --name "$SNAPSHOT_NAME" --force-unlock \
    > "$OUT_DIR/snapshot-restore-${step_tag}.json"

  local boot_log="$OUT_DIR/vz-boot-after-${step_tag}.log"
  echo "== Booting restored VM headless ($boot_log)..."
  nohup "$VZ_BIN" boot --vm-dir "$VM_DIR" --headless >"$boot_log" 2>&1 &
  sleep 5
  wait_for_ssh 180

  if [[ "$BUILD_WHERE" != "skip" ]]; then
    if ! vm_ssh "test -x '$GUEST_CTL_PATH'" 2>/dev/null || \
       ! vm_ssh "ioreg -r -c IOSCSIPeripheralDeviceType00 -l 2>/dev/null | grep -q 'BSD Name'" 2>/dev/null; then
      echo "== Re-deploying RAM-disk dext onto restored clean snapshot..."
      local next_ver
      next_ver="$(compute_next_build_number)"
      sign_and_activate_in_guest "$next_ver"
    fi
  fi
}

collect_guest_telemetry() {
  local phase="$1"
  local step_dir="$2"
  local interval="${3:-1}"
  if ! ssh_is_alive; then
    echo "SSH-UNREACHABLE during $phase telemetry" > "$step_dir/telemetry-${phase}-unreachable.txt"
    return 1
  fi
  vm_ssh "'$GUEST_CTL_PATH' dext stats --interval $interval" \
    > "$step_dir/dext-stats-${phase}.log" 2>&1 || true
  vm_ssh "ioreg -r -c IOUserSCSIParallelInterfaceController -l; echo '---'; ioreg -r -c IOSCSIPeripheralDeviceType00 -l" \
    > "$step_dir/ioreg-${phase}.log" 2>&1 || true
}

start_optional_dtrace() {
  local step_dir="$1"
  [[ "$ENABLE_DTRACE" == "1" ]] || { echo ""; return 0; }
  local dtrace_log="$step_dir/dtrace-ioscsiparallel.log"
  local dscript='
#pragma D option quiet
#pragma D option switchrate=10ms
#pragma D option bufsize=16m

fbt:com.apple.iokit.IOSCSIParallelFamily:*ParallelTask*:entry,
fbt:com.apple.iokit.IOSCSIParallelFamily:*Complete*:entry
{
  printf("%Y IOSCSIParallelFamily::%s exec=%s pid=%d\n", walltimestamp, probefunc, execname, pid);
}

fbt:com.apple.filesystems.apfs::entry
/execname == "ls" || execname == "stat" || execname == "mount_apfs"/
{
  printf("%Y apfs::%s exec=%s pid=%d\n", walltimestamp, probefunc, execname, pid);
}

sched:::sleep
/execname == "ls" || execname == "stat" || execname == "mount_apfs"/
{
  printf("%Y SLEEP exec=%s pid=%d\n", walltimestamp, execname, pid);
  stack(24);
}
'
  if [[ -n "$VM_PASS" ]]; then
    ssh "${SSH_OPTS[@]}" "$VM_SSH" "printf '%s\n' '$VM_PASS' | sudo -S /usr/sbin/dtrace -Z -n $(printf '%q' "$dscript")" \
      >"$dtrace_log" 2>&1 &
  else
    ssh "${SSH_OPTS[@]}" "$VM_SSH" "sudo -n /usr/sbin/dtrace -Z -n $(printf '%q' "$dscript")" \
      >"$dtrace_log" 2>&1 &
  fi
  echo "$!"
}

stop_optional_dtrace() {
  local dt_pid="$1"
  [[ -n "$dt_pid" ]] || return 0
  if ssh_is_alive; then
    vm_sudo_cmd "pkill -INT -x dtrace || true" >/dev/null 2>&1 || true
  fi
  sleep 2
  kill "$dt_pid" 2>/dev/null || true
  wait "$dt_pid" 2>/dev/null || true
}

run_single_fs_step() {
  local idx="$1"
  local fs_mode="$2"
  local step_tag
  step_tag="$(printf '%02d-%s' "$idx" "$fs_mode")"
  local step_dir="$OUT_DIR/$step_tag"
  mkdir -p "$step_dir"

  echo "=================================================================="
  echo "== Step $step_tag: running scripts/vm-ramdisk-apfs.sh with FS=$fs_mode"
  echo "=================================================================="

  collect_guest_telemetry "before" "$step_dir" 1 || true
  local dt_pid
  dt_pid="$(start_optional_dtrace "$step_dir")"
  [[ -n "$dt_pid" ]] && sleep 4

  local probe_log="$step_dir/vm-ramdisk-apfs.log"
  local ssh_pid=""
  local timed_out=0

  if [[ -n "$VM_PASS" ]]; then
    ssh "${SSH_OPTS[@]}" "$VM_SSH" "printf '%s\n' '$VM_PASS' | sudo -S env FS='$fs_mode' bash -s" \
      < "$SCRIPT_DIR/vm-ramdisk-apfs.sh" >"$probe_log" 2>&1 &
    ssh_pid=$!
  else
    ssh "${SSH_OPTS[@]}" "$VM_SSH" "sudo -n env FS='$fs_mode' bash -s" \
      < "$SCRIPT_DIR/vm-ramdisk-apfs.sh" >"$probe_log" 2>&1 &
    ssh_pid=$!
  fi

  local waited=0
  while kill -0 "$ssh_pid" 2>/dev/null; do
    if (( waited >= STEP_TIMEOUT_SEC )); then
      timed_out=1
      echo "== Step $step_tag exceeded ${STEP_TIMEOUT_SEC}s; terminating stalled SSH client..."
      kill -TERM "$ssh_pid" 2>/dev/null || true
      sleep 2
      kill -KILL "$ssh_pid" 2>/dev/null || true
      break
    fi
    sleep 2
    waited=$(( waited + 2 ))
  done

  local probe_rc=0
  wait "$ssh_pid" 2>/dev/null || probe_rc=$?

  local ssh_ok=1
  if ! ssh_is_alive; then
    ssh_ok=0
  fi

  if (( ssh_ok == 1 )); then
    collect_guest_telemetry "after" "$step_dir" 2 || true
    # Bounded unified-log capture so a hung logd never stalls host collection
    (
      ssh "${SSH_OPTS[@]}" "$VM_SSH" \
        "log show --last 2m --style compact --predicate 'eventMessage CONTAINS \"xVolumeDext\" OR processImagePath CONTAINS \"xVolumeDext\"'" \
        > "$step_dir/dext-unified-log.txt" 2>&1
    ) &
    local log_pid=$!
    sleep 8
    kill "$log_pid" 2>/dev/null || true
    wait "$log_pid" 2>/dev/null || true
  fi

  stop_optional_dtrace "$dt_pid"

  local verdict="PASS"
  local restored_snapshot=false
  if (( ssh_ok == 0 || timed_out == 1 )); then
    verdict="SSH_WEDGED"
  elif grep -qE "(READDIR|GETATTR|RAWREAD)-BLOCKED" "$probe_log" 2>/dev/null; then
    verdict="VFS_BLOCKED"
  elif (( probe_rc != 0 )) || ! grep -q "=== DONE" "$probe_log" 2>/dev/null; then
    verdict="ERROR"
  fi

  echo "== Step $step_tag verdict: $verdict (probe_rc=$probe_rc, ssh_ok=$ssh_ok, timed_out=$timed_out)"

  if [[ "$verdict" == "SSH_WEDGED" ]] || [[ "$verdict" == "VFS_BLOCKED" && "$RESTORE_ON_BLOCK" == "1" && -n "$VM_DIR" ]]; then
    if restore_vm_snapshot_and_reboot "$verdict" "$step_tag"; then
      restored_snapshot=true
    fi
  fi

  python3 - "$step_dir/step-result.json" "$step_tag" "$fs_mode" "$verdict" "$probe_rc" "$ssh_ok" "$timed_out" "$restored_snapshot" "$probe_log" "${XVOLUME_MAX_SEGMENT_BYTES}" "${XVOLUME_DMA_ALIGNMENT_BYTES}" <<'PY'
import json, pathlib, re, sys
out_path, tag, fs_mode, verdict, rc, ssh_ok, timed_out, restored, log_path, max_seg, dma_align = sys.argv[1:]
text = pathlib.Path(log_path).read_text(errors="replace") if pathlib.Path(log_path).exists() else ""
markers = re.findall(r"(?:READDIR|GETATTR|RAWREAD)-(?:COMPLETED|BLOCKED)|UNMOUNT-OK|NO-DISK|NEWFS-FAILED|MOUNT-FAILED", text)
payload = {
    "step": tag,
    "fs": fs_mode,
    "verdict": verdict,
    "probeExitCode": int(rc),
    "sshAliveAfterProbe": bool(int(ssh_ok)),
    "timedOut": bool(int(timed_out)),
    "snapshotRestored": restored == "true",
    "maxSegmentBytesOverride": int(max_seg) if max_seg else None,
    "dmaAlignmentBytesOverride": int(dma_align) if dma_align else None,
    "transferPolicyMode": "override" if (max_seg or dma_align) else "auto-select",
    "markers": markers,
}
pathlib.Path(out_path).write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n")
PY
}

# ---- Main Execution ----
wait_for_ssh 60
verify_guest_safety_gates

if [[ "$BUILD_WHERE" != "skip" ]]; then
  NEXT_VER="$(compute_next_build_number)"
  sign_and_activate_in_guest "$NEXT_VER"
fi

STEP_INDEX=0
for fs in $FS_LIST; do
  STEP_INDEX=$(( STEP_INDEX + 1 ))
  run_single_fs_step "$STEP_INDEX" "$fs"
done

python3 - "$OUT_DIR" <<'PY'
import json, pathlib, sys
out = pathlib.Path(sys.argv[1])
steps = [json.loads(p.read_text()) for p in sorted(out.glob("*/step-result.json"))]
summary = {
    "outDir": str(out),
    "stepCount": len(steps),
    "allPassed": all(s["verdict"] == "PASS" for s in steps),
    "steps": steps,
}
summary_path = out / "matrix-summary.json"
summary_path.write_text(json.dumps(summary, indent=2, sort_keys=True) + "\n")
print(json.dumps(summary, indent=2, sort_keys=True))
PY
