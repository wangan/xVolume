#!/usr/bin/env python3
"""Build the standalone DriverKit activator app, CLI helper, and DriverKit dext.

This is deliberately separate from scripts/stage-and-sign-app.sh. It never
installs, activates, modifies Apple resources, changes SIP, or opens a NAS.
Unsigned staging is the default. Signing requires three genuine provisioning
profiles, the explicit team, and an exact Apple Development leaf pin.
"""
import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess

APP_ID = "io.wangan.xvolume"
CLIENT_ID = APP_ID + ".daemon"
DEXT_ID = APP_ID + ".dext"
ALLOW_ANY = "com.apple.developer.driverkit.allow-any-userclient-access"
USER_ACCESS = "com.apple.developer.driverkit.userclient-access"
TEAM_KEY = "com.apple.developer.team-identifier"
APP_KEY = "com.apple.application-identifier"
REPO = Path(__file__).resolve().parents[1]


def run(argv, env, log):
    with log.open("ab") as out:
        subprocess.run([str(a) for a in argv], env=env, cwd=REPO,
                       stdout=out, stderr=subprocess.STDOUT, check=True)


def write_plist(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(plistlib.dumps(value))


def profile(path, bundle_id, team, pin, required):
    raw = subprocess.check_output(["/usr/bin/security", "cms", "-D", "-i", str(path)])
    p = plistlib.loads(raw)
    e = p.get("Entitlements", {})
    def require(condition, message):
        if not condition:
            raise ValueError(message)
    require(p.get("TeamIdentifier") == [team], "Profile team mismatch")
    require(e.get(APP_KEY) == f"{team}.{bundle_id}", "Profile must authorize the exact App ID")
    require(e.get(TEAM_KEY) == team, "Missing profile-bound team identity")
    require(p.get("ExpirationDate", datetime.datetime.min) > datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None), "Expired profile")
    # Device-bound macOS App Development profiles can omit get-task-allow.
    # Their exact Apple Development leaf is verified again after signing.
    # DriverKit's team-pinned Allow Any route must explicitly authorize debugging.
    require(p.get("ProvisionedDevices") and p.get("ProvisionsAllDevices") is not True,
            "Device-bound development profile required")
    require("OSX" in p.get("Platform", []), "macOS profile required")
    if bundle_id == DEXT_ID:
        require(e.get("get-task-allow") is True, "DriverKit development profile required")
    if "application-identifier" in e:
        require(e["application-identifier"] == f"{team}.{bundle_id}", "Conflicting application identifier alias")
    require(pin.lower() in [hashlib.sha1(x).hexdigest() for x in p.get("DeveloperCertificates", [])], "Pinned certificate not authorized by profile")
    require(USER_ACCESS not in e, "Standalone helper must not self-assert the pending client entitlement")
    require("com.apple.developer.driverkit.communicates-with-drivers" not in e, "iPadOS entitlement forbidden")
    require(ALLOW_ANY not in e or bundle_id == DEXT_ID, "Allow Any is dext-only")
    hardware = json.loads(subprocess.check_output(["/usr/sbin/system_profiler", "SPHardwareDataType", "-json"]))
    device = hardware["SPHardwareDataType"][0]["provisioning_UDID"]
    require(device in p["ProvisionedDevices"], "Profile does not authorize this Mac")
    for key in required:
        require(e.get(key) is True, f"Profile does not authorize {key}=true")
    return e


def validate_transfer_overrides(max_segment_bytes, dma_alignment, max_segment_count=None):
    if max_segment_bytes is not None:
        if max_segment_bytes < 512 or max_segment_bytes > 65536 or (max_segment_bytes % 512) != 0:
            raise ValueError("max-segment-bytes must be a multiple of 512 in 512..65536")
    if dma_alignment is not None:
        if dma_alignment < 1 or dma_alignment > 16384 or (dma_alignment & (dma_alignment - 1)) != 0:
            raise ValueError("dma-alignment must be a power of two in 1..16384")
    if max_segment_count is not None:
        if max_segment_count < 1 or max_segment_count > 256:
            raise ValueError("max-segment-count must be in 1..256")


def effective_controller_byte_limit(allow_27_2_databuffer, max_segment_bytes):
    if max_segment_bytes is not None:
        return max_segment_bytes
    if allow_27_2_databuffer:
        return 4096
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--team-id", required=True)
    parser.add_argument("--developer-dir", type=Path, required=True)
    parser.add_argument("--build-number", type=int, default=1,
                        help="1..9999; increment for every installed standalone DriverKit update")
    parser.add_argument("--allow-27-2-databuffer",
                        dest="allow_27_2_databuffer", action="store_true",
                        help="Opt in standalone DriverKit dext to UserGetDataBuffer on macOS 27.0-27.2")
    parser.add_argument("--max-segment-bytes", type=int,
                        help="Optional compile-time XVOLUME_MAX_SEGMENT_BYTES_OVERRIDE (512..65536, multiple of 512)")
    parser.add_argument("--dma-alignment", type=int,
                        help="Optional compile-time XVOLUME_DMA_ALIGNMENT_BYTES_OVERRIDE (power of two in 1..16384)")
    parser.add_argument("--max-segment-count", type=int,
                        help="Optional compile-time XVOLUME_MAX_SEGMENT_COUNT_OVERRIDE (1..256)")
    parser.add_argument("--sign", action="store_true")
    parser.add_argument("--certificate-sha1")
    parser.add_argument("--app-profile", type=Path)
    parser.add_argument("--client-profile", type=Path)
    parser.add_argument("--dext-profile", type=Path)
    args = parser.parse_args()
    if not re.fullmatch(r"[A-Z0-9]{10}", args.team_id):
        parser.error("Explicit 10-character Apple Developer Team ID required")
    if not 1 <= args.build_number <= 9999:
        parser.error("Build number must be 1..9999")
    try:
        validate_transfer_overrides(args.max_segment_bytes, args.dma_alignment, args.max_segment_count)
    except ValueError as exc:
        parser.error(str(exc))
    if args.sign and (not re.fullmatch(r"[0-9a-fA-F]{40}", args.certificate_sha1 or "") or
                      not all([args.app_profile, args.client_profile, args.dext_profile])):
        parser.error("Signing requires an exact certificate pin and all three profiles")
    out = args.out.resolve()
    if out.exists():
        parser.error("Output must be a new directory; existing products are never overwritten")
    if out == Path("/Applications") or Path("/Applications") in out.parents:
        parser.error("Build output must not be inside /Applications")
    out.mkdir(parents=True)
    env = dict(os.environ, DEVELOPER_DIR=str(args.developer_dir), SWIFT_DETERMINISTIC_HASHING="1")
    log = out / "build.log"
    app = out / "xVolume DriverKit.app"
    contents = app / "Contents"
    helper = contents / "Helpers" / f"{CLIENT_ID}.app"
    (contents / "MacOS").mkdir(parents=True)
    (helper / "Contents/MacOS").mkdir(parents=True)
    version = str(args.build_number)
    profiles = None
    if args.sign:
        profiles = [
            profile(args.app_profile, APP_ID, args.team_id, args.certificate_sha1,
                    ["com.apple.developer.system-extension.install"]),
            profile(args.client_profile, CLIENT_ID, args.team_id, args.certificate_sha1, []),
            profile(args.dext_profile, DEXT_ID, args.team_id, args.certificate_sha1,
                    ["com.apple.developer.driverkit", "com.apple.developer.driverkit.family.scsicontroller", ALLOW_ANY]),
        ]

    # Build the actual protocol/bridge implementation, with an explicit standalone
    # flag. The shipping schemes and their signing gates stay unchanged.
    # SwiftPM can rewrite originHash even with a scratch directory. Resolve in
    # a source snapshot so a build never rewrites the checkout's lockfile.
    package = out / "Package"
    package.mkdir()
    for name in ["Package.swift", "Package.resolved"]:
        shutil.copy2(REPO / name, package / name)
    for name in ["Sources", "Tests"]:
        shutil.copytree(REPO / name, package / name)
    # Xcode resolves the local Swift package even for a dext-only scheme.
    # Copy its project too, so that resolution cannot rewrite the real root.
    shutil.copytree(REPO / "apps", package / "apps",
                    ignore=shutil.ignore_patterns("build", "xcuserdata", "project.xcworkspace"))
    run(["/usr/bin/xcrun", "swift", "build", "--build-system", "native", "--package-path", package, "-c", "release", "--scratch-path", out / "SwiftPM",
         "-Xswiftc", "-DXVOLUME_DRIVERKIT", "-Xswiftc", "-DXVOLUME_DRIVERKIT_STANDALONE",
         "--product", "xvolctl"], env, log)
    bins = subprocess.check_output(["/usr/bin/xcrun", "swift", "build", "--build-system", "native", "--package-path", str(package), "-c", "release", "--scratch-path", str(out / "SwiftPM"),
                                   "--show-bin-path"], env=env, cwd=REPO, text=True).strip()
    shutil.copy2(Path(bins) / "xvolctl", helper / "Contents/MacOS/xvolctl")
    run(["/usr/bin/xcrun", "swiftc", "-O", "-swift-version", "5",
         package / "apps/xVolumeDextActivator/DextActivator.swift", "-framework", "SystemExtensions",
         "-o", contents / "MacOS/xVolumeDextActivator"], env, log)

    # Distinct personality marker prevents the two drivers from matching each
    # other's bootstrap provider even while both extensions are loaded.
    info = plistlib.loads((package / "apps/xVolumeDext/Info.plist").read_bytes())
    info = json.loads(json.dumps(info).replace("io.wangan.xvolume.dext", DEXT_ID)
                      .replace("xVolumeVirtualHBA", "xVolumeStandaloneVirtualHBA"))
    info["CFBundleShortVersionString"] = "0.9.0"
    info["CFBundleVersion"] = version
    info["XVolumeDriverKitStandalone"] = True
    info["XVolumeDriverKitAuthMode"] = "team-pinned"
    info["XVolumeDriverKitTeamIdentifier"] = args.team_id
    info["XVolumeDriverKitClientIdentifier"] = f"{args.team_id}.{CLIENT_ID}"
    controller_personality = info["IOKitPersonalities"]["xVolumeController"]
    byte_limit = effective_controller_byte_limit(args.allow_27_2_databuffer, args.max_segment_bytes)
    if byte_limit is not None:
        # IOSCSIParallelInterfaceController::AllocateSCSIParallelTasks copies segment
        # keys from ReportHBAConstraints, whereas IOSCSIParallelInterfaceDevice queries
        # IOMaximumByteCountRead/Write directly on the controller IOService. Injecting
        # them in the personality guarantees they exist before target probe begins.
        controller_personality["IOMaximumByteCountRead"] = byte_limit
        controller_personality["IOMaximumByteCountWrite"] = byte_limit
    controller_personality["XVolumeDMASpecAlignmentByteCount"] = (
        args.dma_alignment if args.dma_alignment is not None else 1
    )
    props = controller_personality["UserClientProperties"]
    # This kernel property checks presence only. Exact values are enforced in
    # the C++ implementation compiled with XVOLUME_TEAM_PINNED_USERCLIENT=1.
    props["IOServiceDEXTEntitlements"] = [TEAM_KEY, APP_KEY]
    standalone_info = out / "DriverKitStandaloneDext-Info.plist"
    write_plist(standalone_info, info)
    dext_defs = ('GCC_PREPROCESSOR_DEFINITIONS=$(inherited) XVOLUME_TEAM_PINNED_USERCLIENT=1 '
                 f'XVOLUME_USERCLIENT_TEAM_ID=\\\"{args.team_id}\\\"')
    if args.allow_27_2_databuffer:
        dext_defs += ' XVOLUME_ALLOW_27_2_DATABUFFER=1'
    if args.max_segment_bytes is not None:
        dext_defs += f' XVOLUME_MAX_SEGMENT_BYTES_OVERRIDE={args.max_segment_bytes}'
    if args.dma_alignment is not None:
        dext_defs += f' XVOLUME_DMA_ALIGNMENT_BYTES_OVERRIDE={args.dma_alignment}'
    if args.max_segment_count is not None:
        dext_defs += f' XVOLUME_MAX_SEGMENT_COUNT_OVERRIDE={args.max_segment_count}'
    run(["/usr/bin/xcodebuild", "-project", package / "apps/xVolume.xcodeproj",
         "-scheme", "xVolumeDext", "-configuration", "Release", "-derivedDataPath", out / "DerivedDext",
         "CODE_SIGNING_ALLOWED=NO", "REGISTER_APP_WITH_LAUNCH_SERVICES=NO", "SDK_STAT_CACHE_ENABLE=NO",
         f"PRODUCT_BUNDLE_IDENTIFIER={DEXT_ID}", f"PRODUCT_NAME={DEXT_ID}", f"EXECUTABLE_NAME={DEXT_ID}",
         f"INFOPLIST_FILE={standalone_info}", dext_defs, "build"], env, log)
    candidates = [p.parent for p in (out / "DerivedDext/Build/Products").rglob("Info.plist")
                  if ".dSYM" not in str(p) and plistlib.loads(p.read_bytes()).get("CFBundleIdentifier") == DEXT_ID]
    if len(candidates) != 1:
        raise RuntimeError(f"Expected exactly one standalone DriverKit dext product, got {len(candidates)}")
    dext = contents / "Library/SystemExtensions" / f"{DEXT_ID}.dext"
    dext.parent.mkdir(parents=True)
    shutil.copytree(candidates[0], dext)
    for bundle, bid, executable in [(app, APP_ID, "xVolumeDextActivator"), (helper, CLIENT_ID, "xvolctl")]:
        write_plist(bundle / "Contents/Info.plist", {
            "CFBundleIdentifier": bid, "CFBundleExecutable": executable,
            "CFBundleName": "xVolume DriverKit", "CFBundlePackageType": "APPL",
            "CFBundleInfoDictionaryVersion": "6.0", "CFBundleShortVersionString": "0.9.0",
            "CFBundleVersion": version, "LSBackgroundOnly": True,
            "XVolumeDriverKitStandalone": True, "XVolumeDriverKitTeamIdentifier": args.team_id,
            "XVolumeDriverKitCertificateSHA1": args.certificate_sha1 or "",
        })
    source_roots = [package / "Sources", package / "apps/xVolumeDext", package / "apps/Shared", package / "apps/xVolumeDextActivator"]
    source_files = [p for root in source_roots for p in root.rglob("*") if p.is_file()]
    source_files += [package / "Package.swift", package / "Package.resolved"]
    provenance = {str(p.relative_to(package)): hashlib.sha256(p.read_bytes()).hexdigest() for p in source_files}
    provenance["scripts/build-driverkit-standalone.py"] = hashlib.sha256(Path(__file__).read_bytes()).hexdigest()
    resources = contents / "Resources"
    resources.mkdir()
    (resources / "driverkit-standalone-source-hashes.json").write_text(json.dumps(provenance, indent=2) + "\n")
    if args.sign:
        for bundle, prof, ent in [(helper, args.client_profile, profiles[1]),
                                  (dext, args.dext_profile, profiles[2]),
                                  (app, args.app_profile, profiles[0])]:
            dest = bundle / "Contents" if (bundle / "Contents").is_dir() else bundle
            shutil.copy2(prof, dest / "embedded.provisionprofile")
            # Claim only the capabilities this component actually needs.
            keys = [APP_KEY, TEAM_KEY]
            if bundle == app:
                keys += ["com.apple.developer.system-extension.install"]
            elif bundle == dext:
                keys += ["com.apple.developer.driverkit", "com.apple.developer.driverkit.family.scsicontroller", ALLOW_ANY,
                         "get-task-allow", "com.apple.security.get-task-allow", "application-identifier"]
            ent_path = out / f"{bundle.name}.entitlements"
            write_plist(ent_path, {k: ent[k] for k in keys if k in ent})
            run(["/usr/bin/codesign", "--force", "--sign", args.certificate_sha1, "--options", "runtime",
                 "--timestamp=none", "--entitlements", ent_path, bundle], env, log)
            requirement = f'anchor apple generic and certificate leaf = H"{args.certificate_sha1}" and certificate leaf[field.1.2.840.113635.100.6.1.2] exists and certificate leaf[subject.OU] = "{args.team_id}"'
            # codesign treats -R as a filename unless the requirement begins
            # with '='; argv separation alone does not select inline syntax.
            run(["/usr/bin/codesign", "--verify", "--strict", "-R", "=" + requirement, bundle], env, log)
        run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app], env, log)
    hashes = {str(p.relative_to(app)): hashlib.sha256(p.read_bytes()).hexdigest()
              for p in [contents / "MacOS/xVolumeDextActivator", helper / "Contents/MacOS/xvolctl", dext / DEXT_ID]}
    receipt = {"app": str(app), "signed": args.sign, "team": args.team_id,
               "buildNumber": version,
               "allow27_2DataBuffer": bool(args.allow_27_2_databuffer),
               "maxSegmentBytesOverride": args.max_segment_bytes,
               "dmaAlignmentBytesOverride": args.dma_alignment,
               "maxSegmentCountOverride": args.max_segment_count,
               "controllerPersonalityMaxByteCount": byte_limit,
               "ids": [APP_ID, CLIENT_ID, DEXT_ID], "sha256": hashes,
               "standaloneDriverKit": True, "installsOrActivates": False, "connectsNAS": False}
    (out / "build-receipt.json").write_text(json.dumps(receipt, indent=2) + "\n")
    print(json.dumps(receipt, indent=2))


if __name__ == "__main__":
    main()
