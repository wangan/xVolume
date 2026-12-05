# DriverKit test VM setup

The DriverKit dext requires SIP disabled to self-assert its restricted
entitlements during development. **Do this in a throwaway macOS VM**, not on
your host — a buggy storage dext can wedge the storage stack, and SIP-off is a
security downgrade you don't want on your daily machine.

## Why a VM

- SIP-off + `systemextensionsctl developer on` lets the dext load without an
  Apple entitlement grant.
- VM snapshots make dext iteration cheap: snapshot before activating, roll back
  if the storage stack hangs.
- The host stays fully protected (SIP on).

## Creating the VM (Apple Silicon)

Use Apple's Virtualization.framework (fastest, native). Options:

- **Built-in zero-dependency CLI (`scripts/vz-macos-vm.swift`)**:
  ```sh
  scripts/build-vz-macos-vm.sh --output .build/vz-macos-vm
  # Place ~17 GiB IPSW and sparse VM directory on an external APFS SSD when host / free space is tight:
  .build/vz-macos-vm check --vm-dir /Volumes/<ExtSSD>/xvolume-vm --ipsw /Volumes/<ExtSSD>/Restore.ipsw
  .build/vz-macos-vm install --ipsw /Volumes/<ExtSSD>/Restore.ipsw --vm-dir /Volumes/<ExtSSD>/xvolume-vm
  # Boot directly into Apple Silicon recoveryOS (`startUpFromMacOSRecovery = true`) to run `csrutil disable`:
  .build/vz-macos-vm boot --vm-dir /Volumes/<ExtSSD>/xvolume-vm --recovery
  # Normal GUI boot with VirtioFS workspace share, then save zero-cost APFS clonefile baseline:
  .build/vz-macos-vm boot --vm-dir /Volumes/<ExtSSD>/xvolume-vm --share "$(pwd)" --share-ro
  .build/vz-macos-vm snapshot-save --vm-dir /Volumes/<ExtSSD>/xvolume-vm --name baseline
  # Automated ExFAT / ExFAT-GPT / APFS RAM-disk matrix with auto CoW rollback on wedge
  # (auto-selects 4096 B + alignment=4096 on <27.3, or 65536 B + alignment=1 on 27.3+;
  # pass --max-segment-bytes / --dma-alignment for explicit compile-time A/B overrides):
  .build/vz-macos-vm boot --vm-dir /Volumes/<ExtSSD>/xvolume-vm --headless &
  VM_SSH=<user>@<vm-ip> scripts/vm-run-ramdisk-matrix.sh --vm-dir /Volumes/<ExtSSD>/xvolume-vm --snapshot baseline --dtrace
  # Optional negative A/B control inside CoW-snapshotted <27.3 VM to reproduce pre-fix wedge:
  VM_SSH=<user>@<vm-ip> scripts/vm-run-ramdisk-matrix.sh --vm-dir /Volumes/<ExtSSD>/xvolume-vm --snapshot baseline --max-segment-bytes 65536 --dma-alignment 1 --dtrace
  ```
- **UTM** (GUI): New → Virtualize → macOS. Install macOS 26/27 from an IPSW.
- **Tart** (CLI, scriptable):
  ```sh
  brew install cirruslabs/cli/tart
  tart create --from-ipsw=latest xvolume-vm
  tart set xvolume-vm --cpu 4 --memory 8192 --disk-size 60
  tart run xvolume-vm
  ```
- Give it **bridged networking** so it can reach your NAS directly.

## Inside the VM, one time

1. Boot into recoveryOS (hold power on Apple Silicon), open Terminal:
   ```sh
   csrutil disable
   ```
   Reboot back to macOS.
2. Enable developer mode for system extensions:
   ```sh
   sudo systemextensionsctl developer on
   ```
3. Install Xcode (or copy the built `.app` over).
4. Sign in to your Apple developer account in Xcode; configure your signing team
   locally in Xcode (or via `--team-id` / `XVOLUME_TEAM_ID`, without committing a
   non-empty `DEVELOPMENT_TEAM` to `apps/project.yml`).

## Build, install, activate (in the VM)

```sh
cd apps
SWIFT_DETERMINISTIC_HASHING=1 xcodegen generate
# Open in Xcode, set signing team locally (do not commit DEVELOPMENT_TEAM), Product → Run the app.
# The app calls OSSystemExtensionRequest.activationRequest; approve in
# System Settings → General → Login Items & Extensions → Driver Extensions.
open xVolume.xcodeproj
```

Verify the dext loaded:
```sh
systemextensionsctl list
log stream --predicate 'sender == "xVolumeDext"'   # our os_log output
ioreg -c IOUserSCSIParallelInterfaceController    # the virtual HBA
```

## Iteration tips

- Snapshot the VM before each activate; roll back if the storage stack hangs.
- The nub-teardown user-client selector (kXVolumeUserClientTeardownNub) is the
  reboot-free upgrade path — without it, replacing an always-matched virtual
  dext needs a reboot (forum thread 836344).
- `sudo dmesg` and `log show --last 5m --predicate 'sender == "xVolumeDext"'` for
  post-mortems after a hang.
