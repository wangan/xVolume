# Provisioning Profiles for Automated Developer ID Export

> **Do not commit `.provisionprofile` files to this public repository.** They are
> ignored by `.gitignore` and forbidden from Git tracking by `.github/workflows/ci.yml`.
> Supply your team's profiles locally or on a private release branch/runner.

Place the Xcode-generated Developer ID provisioning profiles for your Apple Developer Team (`<TEAM_ID>`) in this directory when running CI exports with `ASC_KEY_PATH` (where portal profile creation is disabled):

- `io.wangan.xvolume.provisionprofile` (`<TEAM_ID>.io.wangan.xvolume`)
- `io.wangan.xvolume.fsext.provisionprofile` (`<TEAM_ID>.io.wangan.xvolume.fsext`, carrying the `com.apple.developer.fskit.fsmodule` entitlement)

When building and signing the DriverKit stack with Apple-approved DriverKit entitlements, also include the formal DriverKit and Daemon profiles (no `.dev` suffixes):

- `io.wangan.xvolume.dext.provisionprofile` (`<TEAM_ID>.io.wangan.xvolume.dext`, carrying `com.apple.developer.driverkit` and `com.apple.developer.driverkit.family.scsicontroller`)
- `io.wangan.xvolume.daemon.provisionprofile` (`<TEAM_ID>.io.wangan.xvolume.daemon`, carrying `com.apple.developer.driverkit.userclient-access = ["io.wangan.xvolume.dext"]`)

Verify local or CI readiness at any time via:

```bash
./scripts/check-signing.sh --team-id <TEAM_ID>
```
