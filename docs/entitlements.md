# Entitlements & code signing

The two backends have very different signing stories, and conflating them costs
months. **The FSKit backend needs no Apple approval and can ship today. The DriverKit
backend (the dext) needs an entitlement grant that takes weeks to months.**

An earlier version of this document claimed both were restricted. That was wrong,
and it is worth knowing how to check rather than taking either claim on faith.

## How to check whether an entitlement is gated

Xcode caches the developer portal's capability table locally:

```sh
/Applications/Xcode*.app/Contents/SharedFrameworks/DVTPortal.framework/\
Versions/A/Resources/DVTPortalCachedPortalCapabilities.json
```

Each capability records `distributionApprovalRequired`, `canRequestFromPortal`,
`editable` and `isPublic`. A freely-addable capability looks like `APP_GROUPS`:
approval not required, editable, public. A gated one is either
`distributionApprovalRequired: true` or `canRequestFromPortal: true` with
`editable: false` — meaning you may only ask, not enable.

Measured on Xcode 26 beta:

| Capability | approvalRequired | canRequestFromPortal | editable | verdict |
|---|---|---|---|---|
| `FSKIT_MODULE` | false | false | **true** | **free — just enable it** |
| `SYSTEM_EXTENSION_INSTALL` | false | false | true | free |
| `DriverKit Family SCSI Controller` | false | **true** | false | must request |
| `DriverKit Family SCSIController (development)` | **true** | false | true | must request |
| `DriverKit (development)` | **true** | false | true | must request |
| `DriverKit Allow Any UserClient (development)` | **true** | false | true | must request |

The JSON is a cached snapshot, so confirm against the live portal when it matters.

## What each target needs

| Target | Entitlement | Gated? |
|--------|-------------|--------|
| xVolumeFSExtension | `com.apple.developer.fskit.fsmodule` | no |
| xVolumeFSExtension | `com.apple.security.app-sandbox` | no |
| xVolumeFSExtension | `com.apple.security.network.client` | no |
| xVolumeFSExtension | `…temporary-exception.mach-lookup.global-name` (the daemon) | no |
| xVolumeApp | `com.apple.developer.system-extension.install` | no (dext only — droppable in v1) |
| xVolumeDext | `com.apple.developer.driverkit` | **yes** |
| xVolumeDext | `com.apple.developer.driverkit.family.scsicontroller` | **yes** |
| xVolumeDaemonBundle (`io.wangan.xvolume.daemon`, DriverKit mode only) | `com.apple.developer.driverkit.userclient-access` (`["io.wangan.xvolume.dext"]`) | **yes** |

Bundle ids are all under `io.wangan.xvolume` (`.dext`, `.fsext`, `.daemon`). `com.apple.developer.driverkit.allow-any-userclient-access` is intentionally NOT used in the production bundle, and the iPadOS boolean `com.apple.developer.driverkit.communicates-with-drivers` is never substituted for macOS `userclient-access`; instead, `xVolumeDext` requires `com.apple.developer.driverkit.userclient-access` naming `io.wangan.xvolume.dext` and `xVolumeUserClient` verifies `CopyClientEntitlements()` fail-closed in `Start`, `CopyClientMemoryForType`, and `ExternalMethod`.

### App-like daemon bundle for DriverKit mode (Apple TN3125)

Per Apple Technical Note **TN3125 ("Inside Code Signing: Provisioning Profiles")** and **"Signing a daemon with a restricted entitlement"**, a standalone Mach-O command-line executable (`Contents/MacOS/xvold`) cannot claim a restricted entitlement such as `com.apple.developer.driverkit.userclient-access` with SIP enabled, because a bare binary has no bundle structure in which `amfid` can locate `Contents/embedded.provisionprofile`.

Accordingly, `apps/project.yml` and `scripts/stage-and-sign-app.sh` support two daemon packaging modes:

- **FSKit mode (default)**: `xvold` is staged at `Contents/MacOS/xvold` with `BundleProgram = Contents/MacOS/xvold` and empty entitlements (`{}`). No daemon provisioning profile is required.
- **DriverKit mode (`--driverkit` / `XVolumeDaemonBundle`, DriverKit userclient caller)**: `xvold` is built and staged as an app-like helper bundle at `Contents/Helpers/io.wangan.xvolume.daemon.app` (`CFBundleIdentifier = io.wangan.xvolume.daemon`, `CFBundleExecutable = xvold`, `Contents/embedded.provisionprofile`, `Contents/MacOS/xvold`), and the embedded LaunchDaemon plist sets `BundleProgram = Contents/Helpers/io.wangan.xvolume.daemon.app/Contents/MacOS/xvold`.
- **SystemExtension wrapper name invariant**: When `xVolumeDext` (`PRODUCT_NAME = io.wangan.xvolume.dext`, `WRAPPER_EXTENSION = dext`) is embedded inside the host app, it **must** keep Xcode's exact product directory name `Contents/Library/SystemExtensions/io.wangan.xvolume.dext.dext`. Renaming the directory to a single `.dext` causes `sysextd` activation to fail with `OSSystemExtensionErrorDomain 4`.

Note `FSKIT_MODULE` carries `profileKey: com.apple.developer.fskit.fsmodule` with
`isRequiredInPlist: true` — the appex needs an **embedded provisioning profile**
carrying the capability. It is not a free-floating entitlement you can simply
write into the plist.

## Shipping the FSKit backend (no Apple approval)

1. developer.apple.com → Identifiers → register explicit macOS App IDs for
   `io.wangan.xvolume` and `io.wangan.xvolume.fsext`.
2. On the `.fsext` App ID, enable **FSKit Module** in the capability list.
3. Create two **Developer ID Application** provisioning profiles (not
   Development) — one per App ID — and download them.
4. Build the `xVolume` scheme, which contains the app and the FSKit
   extension. `scripts/release.sh` archives, signs, notarizes and staples it.

## Apple Development certificate-pinned signing vs Developer ID distribution

By default, `ClientAuthorization.requirement(forTeamIdentifier:)` enforces Developer ID Application OIDs (`1.2.840.113635.100.6.2.6` and `1.2.840.113635.100.6.1.13`) so that a production release daemon rejects arbitrary Apple Development certificates on the same team.

For local hardware signing with an **Apple Development** certificate and Apple-issued development provisioning profiles (`scripts/stage-and-sign-app.sh --apple-dev-pin-sha1 <sha1>`):

- The staged bundle injects `XVolumeTeamIdentifier` and `XVolumeAppleDevelopmentCertificateSHA1` into the App, FSKit extension, and (for DriverKit mode) `io.wangan.xvolume.daemon.app` `Info.plist`.
- At runtime, `ClientAuthorization.resolveRequirement` inspects `xvold`'s own code signature via `SecCodeCopySelf` / `SecCodeCopySigningInformation` and only enables the Apple Development XPC requirement when `xvold` itself is validly signed by an `anchor apple generic` leaf certificate whose SHA-1 and `subject.OU` (Team ID) match `XVolumeAppleDevelopmentCertificateSHA1` and `XVolumeTeamIdentifier`.
- Both XPC peers (`io.wangan.xvolume` and `io.wangan.xvolume.fsext`) must then be signed by that exact same Apple Development leaf certificate (`certificate leaf = H"<sha1>"`) and Team ID. If `XVolumeAppleDevelopmentCertificateSHA1` is absent, existing Developer ID and local self-signed paths remain unchanged; if it is malformed or does not match `xvold`'s own signature, authorization fails closed (`nil`).

### DriverKit authorization paths under SIP

- **Production path (`--driverkit-auth production`, default in `stage-and-sign-app.sh` & `verify-app-bundle.sh`)**: Requires `io.wangan.xvolume.daemon`'s profile to carry `com.apple.developer.driverkit.userclient-access = ["io.wangan.xvolume.dext"]` and strictly forbids `allow-any-userclient-access` on every component.
- **Team-pinned Apple Development path (`--driverkit-auth team-pinned`, SIP enabled)**: Per Apple DTS DevForums 774297, enabling `DriverKit Allow Any UserClient (development)` on a device-bound macOS Development profile for `io.wangan.xvolume.dext` (with `get-task-allow = true`) lets `/Applications/xVolume.app` activate and use DriverKit with **SIP enabled** before `userclient-access` distribution approval is granted. The `.daemon` bundle claims **no** unapproved client entitlement; instead, `xVolumeDext` is compiled with `XVOLUME_TEAM_PINNED_USERCLIENT=1` and `XVOLUME_USERCLIENT_TEAM_ID`, and `xVolumeUserClient.cpp` verifies fail-closed via `CopyClientEntitlements()` that `com.apple.developer.team-identifier == <TEAM_ID>` and `com.apple.application-identifier == <TEAM_ID>.io.wangan.xvolume.daemon` on `Start`, `CopyClientMemoryForType`, and `ExternalMethod`. `verify-app-bundle.sh --driverkit-team-pinned` enforces mutual exclusion with Developer ID signatures so `allow-any` can never ship in a release build.

**Do not request the DriverKit entitlements while doing this.** They are attached
to your team as an entitlement *group*, and a provisioning profile can select only
one group — asking for both entangles the FSKit App ID in a review queue for no
benefit.

## Requesting the grant for the DriverKit backend (the dext), when its time comes

1. <https://developer.apple.com/system-extensions/> → "request an entitlement".
   Describe the product (a software iSCSI initiator presenting a virtual SCSI HBA)
   and that it has no hardware/PCI transport.
2. Request **all** of the dext's entitlements in a single group, for the reason
   above.
3. Apple attaches the group to your team profile; create an App ID +
   provisioning profile for each bundle id.
4. Expect weeks-to-months and be specific. Precedent (forum thread 837879) needed
   DTS escalation to get the SCSI-controller family granted.

## Developing the dext before the grant

On the **test VM** (see [vm-setup.md](vm-setup.md)), self-assert the entitlements:

```sh
# Inside the VM, one time:
sudo systemextensionsctl developer on      # ease reload cycles, skip /Applications check
csrutil disable                             # from recoveryOS — required to self-assert
                                            # restricted entitlements
```

Then build the `xVolumeDext` scheme with your Development Team set and automatic
signing. With SIP off + developer mode, the dext loads with self-signed
development entitlements.

**The SIP-off VM is the wrong rig for testing anything about the FSKit backend's
distribution.** SIP-off is precisely what lets unapproved entitlements pass, so it
cannot tell you whether a shipped build works. FSKit enablement, Gatekeeper,
notarization and `SMAppService` must all be tested with SIP **on**.

## Signing

`DEVELOPMENT_TEAM` is intentionally left blank (`""`) in `apps/project.yml` and
supplied at build/release time (via `XVOLUME_TEAM_ID` / `--team-id` or your local
Xcode signing setting). Release builds use **Automatic** signing
(`CODE_SIGN_STYLE: Automatic` in `apps/project.yml` and `signingStyle: automatic`
in `packaging/ExportOptions-DeveloperID.plist`) exported as Developer ID; see
`scripts/release.sh` for the full archive → export → notarize → staple pipeline
and the per-binary signature assertions it makes.
