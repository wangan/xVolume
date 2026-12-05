# Releasing

## Cutting a release

> **Current workflow trigger & Sparkle status (`0.9.0`):** Automatic `v*` tag triggers
> are disabled in `.github/workflows/release.yml` (`workflow_dispatch` only); releases
> are run locally via `scripts/release.sh` or triggered manually from the Actions tab.
> Sparkle auto-updates are also disabled by default in `apps/xVolumeApp/Info.plist`
> (`SUFeedURL` and `SUPublicEDKey` are intentionally empty) until a maintainer
> configures a feed and EdDSA key.

```sh
# 1. Bump BOTH numbers in apps/project.yml.
#    MARKETING_VERSION is what humans read. CURRENT_PROJECT_VERSION is what
#    Sparkle compares — forget it and the new release either replaces the old
#    one in the feed or is never offered. scripts/update-appcast.py refuses
#    both mistakes, but it refuses them late, after a build and two
#    notarizations have already run.
$EDITOR apps/project.yml

cd apps && SWIFT_DETERMINISTIC_HASHING=1 xcodegen generate && cd ..   # keep the .pbxproj in step
git commit -am "Release 0.9.0"
git push

# 2. Tag it and run scripts/release.sh locally (or dispatch .github/workflows/release.yml manually).
git tag v0.9.0
git push origin v0.9.0
```

When dispatched (or run locally via `scripts/release.sh --publish`), the release pipeline
archives, exports a Developer ID build, notarizes and staples the app, builds and notarizes
the DMG, signs it for Sparkle (when enabled), creates the GitHub release, and updates the
appcast entry on `main` — in that order, because the feed must never promise a file that is
not there yet.

Watch it in the Actions tab. It takes 20–40 minutes, nearly all of it waiting on
Apple's notary service.

Release notes come from `docs/release-notes/<version>.md` if that file exists,
and otherwise from GitHub's summary of the commits since the last tag.

### Before trusting a tag

The first time — and after rotating any credential — run the workflow by hand
from the Actions tab with **Publish** left off. That builds, signs and notarizes
exactly as a real release would, publishes nothing, and leaves the DMG as a
workflow artifact. It is the only cheap way to find out whether the runner can
resolve the FSKit provisioning profile, which is the step most likely to break
and the one whose failure is worst: an export that silently omits the filesystem
extension produces a DMG that installs fine and cannot mount anything.

## The secrets

Eight repository secrets plus the 10-character Apple Developer Team ID
(`XVOLUME_TEAM_ID` as a repository variable, secret, or `workflow_dispatch`
input), configured under Settings → Secrets and variables → Actions. All secrets
live on the runner for the length of one job, in `$RUNNER_TEMP` and a throwaway
keychain, and are deleted in a step that runs even when the build fails. The
workflow checks for all required items before it does anything else and names
every one that is missing, so a repository with none configured says so in
twenty seconds rather than failing on the first one it happens to need.

Every command below pipes into `gh secret set` rather than through the
clipboard, so no key material lands in a paste buffer. For the short values, run
`gh secret set NAME` with nothing piped in and paste at its hidden prompt —
that keeps them out of shell history too.

```sh
gh variable set XVOLUME_TEAM_ID --body "<TEAM_ID>"
base64 < DeveloperID.p12          | gh secret set DEVELOPER_ID_CERT_P12
base64 < AppleDevelopment.p12     | gh secret set APPLE_DEV_CERT_P12
base64 < AuthKey_XXXXXXXX.p8      | gh secret set ASC_KEY_P8
gh secret set DEVELOPER_ID_CERT_PASSWORD   # paste at the prompt
gh secret set APPLE_DEV_CERT_PASSWORD      # paste at the prompt
gh secret set ASC_KEY_ID                   # paste at the prompt
gh secret set ASC_ISSUER_ID                # paste at the prompt
```

### `DEVELOPER_ID_CERT_P12` and `DEVELOPER_ID_CERT_PASSWORD`

Keychain Access → login → My Certificates → **Developer ID Application: <Your
Name or Organization> (<TEAM_ID>)** → right-click → Export. Choose `.p12` and set a strong
password; that password is the second secret.

```sh
base64 < DeveloperID.p12 | gh secret set DEVELOPER_ID_CERT_P12
rm DeveloperID.p12
```

Export the row with the disclosure triangle — the *identity*, certificate plus
private key. Exporting the certificate alone produces a `.p12` that imports
without error and then cannot sign anything.

If this leaks: revoke the certificate in the developer portal and issue a new
one. Builds already notarized keep working, because notarization tickets outlive
the certificate that produced them.

### `APPLE_DEV_CERT_P12` and `APPLE_DEV_CERT_PASSWORD`

A second, unrelated identity — **Apple Development**, not Developer ID
Application. `xcodebuild archive` always signs with a Development-category
identity no matter what `CODE_SIGN_STYLE` says; Developer ID only gets applied
later, at `-exportArchive`. That's an Xcode constraint, confirmed the hard way
below, not a choice this project made.

Without this secret, the archive step has nothing to reuse, so
`-allowProvisioningUpdates` mints a fresh Apple Development certificate on
every CI run. An ephemeral runner's keychain — and the private key inside it —
dies with the runner, so nothing is ever reused, and each run spent one of
Apple's tiny per-account slots for that certificate type. Four releases in a
row (`v0.5.0`, repeatedly) failed archive with

    error: Choose a certificate to revoke. Your account has reached the
           maximum number of certificates.

before anyone noticed the pattern. Importing one persisted identity fixes it
the same way `DEVELOPER_ID_CERT_P12` already does for export: the archive step
then only needs to *refresh its provisioning profile* via the ASC key each run,
which an API key can do for an ordinary Development profile (unlike a Developer
ID one — see below), and profile refreshes are not quota-limited.

```sh
base64 < AppleDevelopment.p12 | gh secret set APPLE_DEV_CERT_P12
rm AppleDevelopment.p12
```

Same disclosure-triangle pitfall as the Developer ID export above: export the
*identity*, not the bare certificate.

Don't identify the right certificate by its display name. On an Apple ID that
belongs to more than one team, `security find-identity` can print an "Apple
Development" identity's CN with a *different* team's ID in the parenthetical —
observed here as `Apple Development: Example Developer (MEMBERID10)`, an
individual team, on a certificate that is fully usable under, and was in fact
issued for, the `TEAMID1234` organization team. `OU` is the field codesign and
Xcode's provisioning matching actually key off, and it is trustworthy where
the CN is not:

```sh
security find-certificate -c "Apple Development" -p | openssl x509 -noout -subject
```

Look for `OU=<TEAM_ID>` in that line, not a matching parenthetical on the CN.
`release.yml`'s import-verification step checks `OU` for the same reason,
after an earlier version of it checked the CN and rejected a perfectly good
certificate.

Before creating a new one, free a slot: revoke an old Apple Development
certificate for your `<TEAM_ID>` team in the developer portal. The ones minted by
the failed CI runs are identifiable by their creation timestamps matching those
runs — their private keys died with the runner and can never sign anything
again. **Do not revoke every Development certificate on that team** — a
SIP-off VM or another machine building this project locally with automatic
signing may hold a live one for its own dev loop.

Unlike the Developer ID certificate, this one has a normal ~1-year Apple
expiry, so it needs occasional rotation: re-export before it lapses, or the
archive step starts minting again and the account limit resets the clock on
this whole investigation.

If this leaks: revoke it in the developer portal and issue a new one the same
way. It cannot sign a Developer ID release, so the blast radius is a local
build capability, not a shipped one.

**Two things that look like fixes and are not**, so nobody re-runs this
investigation:

- Setting `signingStyle: manual` in the export options, or `CODE_SIGN_STYLE:
  Manual` in `apps/project.yml`, to sidestep automatic signing entirely. The
  profiles in `packaging/profiles/` are Xcode-managed, and manual signing
  refuses those outright: *"is Xcode managed, but signing settings require a
  manually managed profile."* Measured against this exact repo — see the
  comment above the credential switch in `scripts/release.sh`.
- Keeping `CODE_SIGN_STYLE: Automatic` but pinning `CODE_SIGN_IDENTITY:
  "Developer ID Application"` on the shipped targets for Release, to make the
  archive itself use the identity export was already going to apply. Xcode
  rejects the combination outright: *"is automatically signed for development,
  but a conflicting code signing identity Developer ID Application has been
  manually specified."* Measured locally with `xcodebuild archive`, no CI
  round trip needed to find out.

### `ASC_KEY_P8`, `ASC_KEY_ID`, `ASC_ISSUER_ID`

App Store Connect → Users and Access → Integrations → App Store Connect API →
generate a team key with the **Developer** role. The `.p8` downloads exactly
once.

```sh
base64 < AuthKey_XXXXXXXX.p8 | gh secret set ASC_KEY_P8
```

`ASC_KEY_ID` is the `XXXXXXXX` in the filename. `ASC_ISSUER_ID` is the UUID shown
above the key list.

This key authenticates the notary submissions. It does **not** get the app its
provisioning profiles, though this document used to claim it did: an App Store
Connect key cannot create a Developer ID profile, and asking it to is a hard
failure —

    error: exportArchive Team "..." does not have permission to create
           "Developer ID" provisioning profiles.

Instead, supply your team's Developer ID provisioning profiles under
`packaging/profiles/` (see [packaging/profiles/README.md](../packaging/profiles/README.md);
this public repository intentionally does not commit any team's `.provisionprofile`
files). On a maintainer's private release branch or runner, placing the profiles in
`packaging/profiles/` allows the workflow to install them before building. A
`.provisionprofile` holds entitlements and *public* certificates (the same bytes
ship inside every exported `.app` as `Contents/embedded.provisionprofile`).

Changing entitlements invalidates the profiles. Xcode re-mints on the next local
build; copy the fresh ones out of the built app into `packaging/profiles/`:

```sh
cp "build/export/xVolume.app/Contents/embedded.provisionprofile" \
   packaging/profiles/io.wangan.xvolume.provisionprofile
cp "build/export/xVolume.app/Contents/Extensions/xVolumeFSExtension.appex/Contents/embedded.provisionprofile" \
   packaging/profiles/io.wangan.xvolume.fsext.provisionprofile
```

Get this wrong and the app builds, signs, notarizes and ships with a filesystem
extension macOS will not load.

If this leaks: revoke the key in App Store Connect and generate another.

### `SPARKLE_ED_PRIVATE_KEY`

```sh
"$(find ~/Library/Developer/Xcode/DerivedData \
    -path '*/artifacts/sparkle/Sparkle/bin/generate_keys' -type f | head -1)" \
    -x "$TMPDIR/sparkle_key"
gh secret set SPARKLE_ED_PRIVATE_KEY < "$TMPDIR/sparkle_key"
rm -P "$TMPDIR/sparkle_key"
```

Signing from an exported key file was checked against signing from the keychain
and produces a byte-identical signature, so this transfer cannot quietly change
what the app will accept.

**This is the most dangerous secret in the project, and the only one that cannot
be revoked.** Its public half is compiled into `SUPublicEDKey` in every copy of
the app that has ever shipped. Anyone holding the private half can sign an
update that every installed copy will accept as genuine, and the only remedy is
to reach every user out of band and ask them to download a fresh build by hand.
It is here because releases are meant to be one `git push`; the alternative is
signing on a Mac and giving up unattended releases.

Keep an offline backup. Losing it is the same failure from the other side: no
existing installation can ever be updated again.

## Releasing from a Mac instead

`scripts/release.sh` is what CI runs — there is no second implementation — so it
works standalone:

```sh
scripts/release.sh --team-id <TEAM_ID> --publish   # build, notarize, publish, write the feed
git commit -m "Release 0.9.0" appcast.xml && git push
```

Without `--publish` it leaves `appcast.xml` untouched (asserted byte-identical),
writes `build/release-metadata.env`, and prints the commands to publish the GitHub
release and update `appcast.xml` afterwards. Do not commit an updated appcast before
the release exists: the feed is a promise that a file is at a URL, and every installed
copy that checks in between gets a failed download.

`--skip-notarize` exists only for changing `release.sh` itself. Its output is
named `…-UNNOTARIZED.dmg` so it cannot be confused with or overwrite a real
release, and it must never be installed anywhere — macOS behaves differently
around notarization, so an unnotarized build predicts nothing about the shipping
one.

## When it goes wrong

The steps are ordered so that a failure leaves the *quiet* kind of damage.

**Failed before the release was created.** Nothing happened. Delete the tag,
fix, tag again:

```sh
git push --delete origin v0.9.0 && git tag -d v0.9.0
```

**Failed after publishing but before the appcast landed.** The release exists
and no user has been told about it — this is the safe direction, and it is
deliberate. Download `build/release-metadata.env` from the workflow artifacts,
or read it from the log, and finish by hand:

```sh
. release-metadata.env
scripts/update-appcast.py --version "$VERSION" --build "$BUILD_NUMBER" \
    --signature "$ED_SIGNATURE" --length "$ED_LENGTH" \
    --url "$ASSET_URL" --min-system "$MIN_SYSTEM"
git commit -m "Release $VERSION" appcast.xml && git push
```

The signature covers bytes that already exist on the Releases page, so this
needs no rebuild. Rebuilding would in fact be wrong: a second build of the same
source produces a different DMG, and the signature would stop matching.

**The final check failed.** It compares the feed's newest enclosure against the
file GitHub actually serves. If those disagree, the feed is lying to users;
treat it as an outage, not a flake. The known cause is a URL that does not
resolve — GitHub rewrites spaces in asset filenames to periods, which is why the
DMG is called `xVolume-0.9.0.dmg` (hyphenated, no spaces) and not `xVolume 0.9.0.dmg`.

**Never re-upload an asset to an existing release.** The appcast signature
covers the exact bytes, so replacing the file breaks updates for everyone who
has not downloaded it yet, and does it silently. Cut a new version instead.
`--publish` refuses to touch a version that already has a release.
