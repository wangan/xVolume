import CryptoKit
import Darwin
import Foundation
import Testing
@testable import XVolumeCore
@testable import XVolumeDaemon

@Suite("Target configuration importer")
struct TargetConfigImporterTests {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xvolume-import-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func sha256Hex(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func mtime(of url: URL) throws -> timespec {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return st.st_mtimespec
    }

    @Test("missing source file returns sourceExists=false without creating destination")
    func missingSourceReturnsEmptyReport() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let src = dir.appendingPathComponent("nonexistent/targets.json")
        let dst = dir.appendingPathComponent("dest/targets.json")

        let report = try await TargetConfigImporter.importTargets(
            fromFileAt: src,
            destinationURL: dst,
            dryRun: false
        )
        #expect(report.sourcePath == src.path)
        #expect(report.destinationPath == dst.path)
        #expect(report.keychainService == "io.wangan.xvolume.credentials")
        #expect(!report.dryRun)
        #expect(!report.sourceExists)
        #expect(report.importedCount == 0)
        #expect(report.skippedCount == 0)
        #expect(report.importedTargets.isEmpty)
        #expect(report.skippedTargets.isEmpty)
        #expect(report.targetsNeedingCredentials.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: dst.path))
    }

    @Test("refuses symlink source with ELOOP, directory source with EINVAL, and oversized payload with EFBIG")
    func refusesSymlinkDirectoryAndOversizedSources() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let realFile = dir.appendingPathComponent("real-targets.json")
        try Data("[]".utf8).write(to: realFile)
        let symlink = dir.appendingPathComponent("symlink-targets.json")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: realFile)
        let subdir = dir.appendingPathComponent("subdir", isDirectory: true)
        try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: true)
        let dst = dir.appendingPathComponent("dest/targets.json")

        do {
            _ = try await TargetConfigImporter.importTargets(fromFileAt: symlink, destinationURL: dst)
            Issue.record("Expected ELOOP for symlink source")
        } catch let error as POSIXError {
            #expect(error.code == .ELOOP)
        }

        do {
            _ = try await TargetConfigImporter.importTargets(fromFileAt: subdir, destinationURL: dst)
            Issue.record("Expected EINVAL for directory source")
        } catch let error as POSIXError {
            #expect(error.code == .EINVAL)
        }

        let oversized = Data(repeating: 0x20, count: TargetConfigImporter.maxPayloadBytes + 1)
        do {
            _ = try await TargetConfigImporter.importTargets(from: oversized, destinationURL: dst)
            Issue.record("Expected EFBIG for oversized payload")
        } catch let error as POSIXError {
            #expect(error.code == .EFBIG)
        }

        #expect(!FileManager.default.fileExists(atPath: dst.path))
    }

    @Test("malformed JSON throws DecodingError and leaves destination untouched")
    func malformedJSONThrowsAndDoesNotTouchDestination() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let src = dir.appendingPathComponent("broken.json")
        try Data("{not valid json".utf8).write(to: src)
        let dst = dir.appendingPathComponent("dest/targets.json")

        await #expect(throws: DecodingError.self) {
            _ = try await TargetConfigImporter.importTargets(fromFileAt: src, destinationURL: dst)
        }
        #expect(!FileManager.default.fileExists(atPath: dst.path))

        let missingField = dir.appendingPathComponent("missing-field.json")
        try Data(#"[{"id":"only-id"}]"#.utf8).write(to: missingField)
        await #expect(throws: DecodingError.self) {
            _ = try await TargetConfigImporter.importTargets(fromFileAt: missingField, destinationURL: dst)
        }
        #expect(!FileManager.default.fileExists(atPath: dst.path))
    }

    @Test("preserves source SHA-256 and mtime, deduplicates case-insensitively and intra-source, reports credential re-entry, and supports dryRun + idempotency")
    func fullImportDryRunDedupCredentialsAndReadOnlyGuarantee() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let src = dir.appendingPathComponent("source-targets.json")
        let dst = dir.appendingPathComponent("xvolume/targets.json")

        // Pre-populate destination with one existing record (lowercase host) to verify case-insensitive dedup.
        let destStore = TargetStore(url: dst)
        let preExisting = TargetRecord(
            id: "existing-1",
            displayName: "Existing NAS",
            host: "nas.local",
            port: 3260,
            targetIQN: "iqn.2026-11.io.wangan.xvolume:disk0",
            lun: 0,
            chapUser: "existing-user",
            autoAttach: true
        )
        _ = try await destStore.save(preExisting)

        // Payload omits optional protocolKind / endpointURI / role / additionalPortals.
        let sourceJSON = """
        [
          {
            "id": "src-dup-of-existing",
            "displayName": "Duplicate Existing",
            "host": "NAS.LOCAL",
            "port": 3260,
            "targetIQN": "iqn.2026-11.io.wangan.xvolume:disk0",
            "lun": 0,
            "chapUser": "dup-user",
            "autoAttach": true
          },
          {
            "id": "src-chap",
            "displayName": "iSCSI CHAP",
            "host": "10.0.0.10",
            "port": 3260,
            "targetIQN": "iqn.2026-11.io.wangan.xvolume:lun1",
            "lun": 1,
            "chapUser": "alice",
            "autoAttach": true,
            "flushIntervalSeconds": 10,
            "networkInterface": "en18",
            "interfaceFallback": true,
            "localCacheGB": 4,
            "optimizeSequentialWrites": true
          },
          {
            "id": "src-chap-intra-dup",
            "displayName": "Intra-source Duplicate",
            "host": "10.0.0.10",
            "port": 3260,
            "targetIQN": "iqn.2026-11.io.wangan.xvolume:lun1",
            "lun": 1,
            "chapUser": "alice-dup",
            "autoAttach": false
          },
          {
            "id": "src-mutual-chap",
            "displayName": "Mutual CHAP Only",
            "host": "10.0.0.10",
            "port": 3261,
            "targetIQN": "iqn.2026-11.io.wangan.xvolume:lun1",
            "lun": 1,
            "chapUser": "",
            "mutualChapUser": "target-peer",
            "autoAttach": false
          },
          {
            "id": "src-nvme",
            "displayName": "NVMe Volume",
            "host": "10.0.0.20",
            "port": 4420,
            "targetIQN": "nqn.2026-01.com.example:uuid:1234:vol1",
            "lun": 1,
            "autoAttach": true
          }
        ]
        """
        try Data(sourceJSON.utf8).write(to: src)
        // Pin an older mtime so any accidental write to source would visibly change it.
        var times = [
            timeval(tv_sec: 1_700_000_000, tv_usec: 0),
            timeval(tv_sec: 1_700_000_000, tv_usec: 0),
        ]
        #expect(utimes(src.path, &times) == 0)

        let sourceSHA = try sha256Hex(of: src)
        let sourceMtime = try mtime(of: src)

        let previousBackend = KeychainStore.backend
        final class SpyKeychain: KeychainStore.Backend, @unchecked Sendable {
            var writes = 0
            func store(account: String, service: String, label: String, secret: Data) -> OSStatus {
                writes += 1
                return errSecSuccess
            }
            func fetch(account: String, service: String) -> (status: OSStatus, secret: Data?) {
                (errSecItemNotFound, nil)
            }
            func remove(account: String, service: String) -> OSStatus { errSecItemNotFound }
        }
        let spyKeychain = SpyKeychain()
        KeychainStore.backend = spyKeychain
        defer { KeychainStore.backend = previousBackend }

        // 1. Dry-run previews import without mutating destination or source.
        let dryReport = try await TargetConfigImporter.importTargets(
            fromFileAt: src,
            destinationURL: dst,
            destinationStore: destStore,
            dryRun: true
        )
        #expect(dryReport.dryRun)
        #expect(dryReport.sourceExists)
        #expect(dryReport.importedCount == 3)
        #expect(dryReport.skippedCount == 2)
        #expect(dryReport.importedTargets.map(\.id) == ["src-chap", "src-mutual-chap", "src-nvme"])
        #expect(dryReport.skippedTargets.map(\.id) == ["src-dup-of-existing", "src-chap-intra-dup"])
        #expect(dryReport.targetsNeedingCredentials.map(\.id) == ["src-chap", "src-mutual-chap"])
        #expect(dryReport.importedTargets[0].protocolKind == .iscsi)
        #expect(dryReport.importedTargets[2].protocolKind == .nvmeTCP)
        #expect(await destStore.all().map(\.id) == ["existing-1"])
        #expect(try sha256Hex(of: src) == sourceSHA)
        let dryMtime = try mtime(of: src)
        #expect(dryMtime.tv_sec == sourceMtime.tv_sec && dryMtime.tv_nsec == sourceMtime.tv_nsec)

        // 2. Live import writes the 3 new records and never touches Keychain or source.
        let liveReport = try await TargetConfigImporter.importTargets(
            fromFileAt: src,
            destinationURL: dst,
            destinationStore: destStore,
            dryRun: false
        )
        #expect(!liveReport.dryRun)
        #expect(liveReport.importedCount == 3)
        #expect(liveReport.skippedCount == 2)
        #expect(liveReport.targetsNeedingCredentials.map(\.id) == ["src-chap", "src-mutual-chap"])
        #expect(spyKeychain.writes == 0)

        let stored = await destStore.all()
        #expect(stored.map(\.id) == ["existing-1", "src-chap", "src-mutual-chap", "src-nvme"])
        #expect(stored[1].effectiveProtocolKind == .iscsi)
        #expect(stored[1].networkInterface == "en18")
        #expect(stored[1].localCacheGB == 4)
        #expect(stored[3].effectiveProtocolKind == .nvmeTCP)

        // Reload from disk with a fresh TargetStore to prove persistence.
        let reloaded = await TargetStore(url: dst).all()
        #expect(reloaded.map(\.id) == ["existing-1", "src-chap", "src-mutual-chap", "src-nvme"])

        // Source still completely untouched.
        #expect(try sha256Hex(of: src) == sourceSHA)
        let liveMtime = try mtime(of: src)
        #expect(liveMtime.tv_sec == sourceMtime.tv_sec && liveMtime.tv_nsec == sourceMtime.tv_nsec)

        // 3. Re-running import is idempotent.
        let secondReport = try await TargetConfigImporter.importTargets(
            fromFileAt: src,
            destinationURL: dst,
            destinationStore: destStore,
            dryRun: false
        )
        #expect(secondReport.sourceExists)
        #expect(secondReport.importedCount == 0)
        #expect(secondReport.skippedCount == 5)
        #expect(secondReport.importedTargets.isEmpty)
        #expect(secondReport.targetsNeedingCredentials.isEmpty)
        #expect(await destStore.all().count == 4)
    }

    @Test("mints distinct ID on collision with existing destination target without overwriting it")
    func destinationIDCollisionMintsFreshIDAndPreservesExistingTarget() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let src = dir.appendingPathComponent("source-targets.json")
        let dst = dir.appendingPathComponent("xvolume/targets.json")

        let destStore = TargetStore(url: dst)
        let existing = TargetRecord(
            id: "shared-id",
            displayName: "Existing Target",
            host: "10.0.0.1",
            port: 3260,
            targetIQN: "iqn.2026-11.io.wangan.xvolume:existing",
            lun: 0,
            chapUser: "existing-user",
            autoAttach: true
        )
        _ = try await destStore.save(existing)

        let sourceJSON = """
        [
          {
            "id": "shared-id",
            "displayName": "Colliding ID Target",
            "host": "10.0.0.2",
            "port": 3260,
            "targetIQN": "iqn.2026-11.io.wangan.xvolume:imported",
            "lun": 0,
            "chapUser": "imported-user",
            "autoAttach": false,
            "networkInterface": "en18",
            "localCacheGB": 2
          }
        ]
        """
        try Data(sourceJSON.utf8).write(to: src)

        let dryReport = try await TargetConfigImporter.importTargets(
            fromFileAt: src,
            destinationURL: dst,
            destinationStore: destStore,
            dryRun: true
        )
        #expect(dryReport.importedCount == 1)
        #expect(dryReport.skippedCount == 0)
        let dryID = try #require(dryReport.importedTargets.first?.id)
        #expect(dryID != "shared-id")
        #expect(UUID(uuidString: dryID) != nil)
        #expect(dryReport.targetsNeedingCredentials.map(\.id) == [dryID])
        #expect(await destStore.all() == [existing])

        let liveReport = try await TargetConfigImporter.importTargets(
            fromFileAt: src,
            destinationURL: dst,
            destinationStore: destStore,
            dryRun: false
        )
        #expect(liveReport.importedCount == 1)
        #expect(liveReport.skippedCount == 0)
        let importedID = try #require(liveReport.importedTargets.first?.id)
        #expect(importedID != "shared-id")
        #expect(!importedID.isEmpty)
        #expect(!importedID.hasPrefix("mutual:"))
        #expect(UUID(uuidString: importedID) != nil)
        #expect(liveReport.targetsNeedingCredentials.map(\.id) == [importedID])

        let stored = await destStore.all()
        #expect(stored.count == 2)
        #expect(stored.first(where: { $0.id == "shared-id" }) == existing)

        let imported = try #require(stored.first(where: { $0.id == importedID }))
        #expect(imported.displayName == "Colliding ID Target")
        #expect(imported.host == "10.0.0.2")
        #expect(imported.port == 3260)
        #expect(imported.targetIQN == "iqn.2026-11.io.wangan.xvolume:imported")
        #expect(imported.lun == 0)
        #expect(imported.chapUser == "imported-user")
        #expect(imported.autoAttach == false)
        #expect(imported.networkInterface == "en18")
        #expect(imported.localCacheGB == 2)
        #expect(imported.effectiveProtocolKind == .iscsi)

        let reloaded = await TargetStore(url: dst).all()
        #expect(reloaded.count == 2)
        #expect(reloaded.first(where: { $0.id == "shared-id" }) == existing)
        #expect(reloaded.first(where: { $0.id == importedID }) == imported)
    }

    @Test("mints distinct IDs on intra-source ID collision between distinct targets")
    func intraSourceIDCollisionMintsDistinctIDs() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let src = dir.appendingPathComponent("source-targets.json")
        let dst = dir.appendingPathComponent("xvolume/targets.json")
        let destStore = TargetStore(url: dst)

        let sourceJSON = """
        [
          {
            "id": "dup-source-id",
            "displayName": "First Target",
            "host": "10.0.0.11",
            "port": 3260,
            "targetIQN": "iqn.2026-11.io.wangan.xvolume:alpha",
            "lun": 0,
            "autoAttach": true
          },
          {
            "id": "dup-source-id",
            "displayName": "Second Target",
            "host": "10.0.0.12",
            "port": 3260,
            "targetIQN": "iqn.2026-11.io.wangan.xvolume:beta",
            "lun": 0,
            "autoAttach": false
          }
        ]
        """
        try Data(sourceJSON.utf8).write(to: src)

        let dryReport = try await TargetConfigImporter.importTargets(
            fromFileAt: src,
            destinationURL: dst,
            destinationStore: destStore,
            dryRun: true
        )
        #expect(dryReport.importedCount == 2)
        #expect(dryReport.skippedCount == 0)
        #expect(dryReport.importedTargets[0].id == "dup-source-id")
        #expect(dryReport.importedTargets[1].id != "dup-source-id")
        #expect(UUID(uuidString: dryReport.importedTargets[1].id) != nil)
        #expect(await destStore.all().isEmpty)

        let liveReport = try await TargetConfigImporter.importTargets(
            fromFileAt: src,
            destinationURL: dst,
            destinationStore: destStore,
            dryRun: false
        )
        #expect(liveReport.importedCount == 2)
        #expect(liveReport.skippedCount == 0)
        #expect(liveReport.importedTargets[0].id == "dup-source-id")
        let secondID = liveReport.importedTargets[1].id
        #expect(secondID != "dup-source-id")
        #expect(UUID(uuidString: secondID) != nil)

        let stored = await destStore.all()
        #expect(stored.count == 2)
        #expect(Set(stored.map(\.id)) == Set(["dup-source-id", secondID]))
        #expect(stored.first(where: { $0.id == "dup-source-id" })?.host == "10.0.0.11")
        #expect(stored.first(where: { $0.id == secondID })?.host == "10.0.0.12")

        let reloaded = await TargetStore(url: dst).all()
        #expect(reloaded.count == 2)
        #expect(Set(reloaded.map(\.id)) == Set(["dup-source-id", secondID]))
    }

    @Test("sanitizes empty and mutual:-prefixed IDs consistently in dryRun and live import")
    func invalidSourceIDsAreSanitizedConsistentlyAcrossDryRunAndLive() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let src = dir.appendingPathComponent("source-targets.json")
        let dst = dir.appendingPathComponent("xvolume/targets.json")
        let destStore = TargetStore(url: dst)

        let sourceJSON = """
        [
          {
            "id": "",
            "displayName": "Empty ID Target",
            "host": "10.0.0.21",
            "port": 3260,
            "targetIQN": "iqn.2026-11.io.wangan.xvolume:empty-id",
            "lun": 0,
            "chapUser": "user-empty",
            "autoAttach": true
          },
          {
            "id": "mutual:evil",
            "displayName": "Mutual Prefix ID Target",
            "host": "10.0.0.22",
            "port": 3260,
            "targetIQN": "iqn.2026-11.io.wangan.xvolume:mutual-id",
            "lun": 0,
            "mutualChapUser": "user-mutual",
            "autoAttach": false
          }
        ]
        """
        try Data(sourceJSON.utf8).write(to: src)

        let dryReport = try await TargetConfigImporter.importTargets(
            fromFileAt: src,
            destinationURL: dst,
            destinationStore: destStore,
            dryRun: true
        )
        #expect(dryReport.importedCount == 2)
        #expect(dryReport.skippedCount == 0)
        for target in dryReport.importedTargets {
            #expect(!target.id.isEmpty)
            #expect(!target.id.hasPrefix("mutual:"))
            #expect(UUID(uuidString: target.id) != nil)
        }
        #expect(Set(dryReport.importedTargets.map(\.id)).count == 2)
        #expect(dryReport.targetsNeedingCredentials.map(\.id) == dryReport.importedTargets.map(\.id))
        #expect(await destStore.all().isEmpty)

        let liveReport = try await TargetConfigImporter.importTargets(
            fromFileAt: src,
            destinationURL: dst,
            destinationStore: destStore,
            dryRun: false
        )
        #expect(liveReport.importedCount == 2)
        #expect(liveReport.skippedCount == 0)
        for target in liveReport.importedTargets {
            #expect(!target.id.isEmpty)
            #expect(!target.id.hasPrefix("mutual:"))
            #expect(UUID(uuidString: target.id) != nil)
        }
        #expect(Set(liveReport.importedTargets.map(\.id)).count == 2)
        #expect(liveReport.targetsNeedingCredentials.map(\.id) == liveReport.importedTargets.map(\.id))

        let stored = await destStore.all()
        #expect(stored.count == 2)
        #expect(Set(stored.map(\.id)) == Set(liveReport.importedTargets.map(\.id)))

        let reloaded = await TargetStore(url: dst).all()
        #expect(reloaded.count == 2)
        #expect(Set(reloaded.map(\.id)) == Set(liveReport.importedTargets.map(\.id)))

        // Idempotent re-run after live import skips both tuples.
        let rerun = try await TargetConfigImporter.importTargets(
            fromFileAt: src,
            destinationURL: dst,
            destinationStore: destStore,
            dryRun: false
        )
        #expect(rerun.importedCount == 0)
        #expect(rerun.skippedCount == 2)
    }

    @Test("XPC target import bridge allows managementApp, gates import on admin, and strictly refuses fskitExtension")
    func xpcTargetImportBridgeRoleIsolationAndRoundTrip() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dst = dir.appendingPathComponent("xvolume/targets.json")
        let payloadJSON = """
        [
          {
            "id": "xpc-import-1",
            "displayName": "Office NAS",
            "host": "10.10.0.5",
            "port": 3260,
            "targetIQN": "iqn.2026-11.io.wangan.xvolume:office",
            "lun": 0,
            "chapUser": "nas-user",
            "autoAttach": true
          }
        ]
        """
        let payloadData = Data(payloadJSON.utf8)

        let core = DaemonCore(initiatorName: "iqn.test:xvolume") { _, _, _ in
            throw POSIXError(.ENOTCONN)
        }
        let store = TargetStore(url: dst)

        // 1. FSKit extension role must be refused on BOTH preview and import,
        // and XVolumeBackendIOProtocol itself must not expose either selector.
        #expect(!protocol_conformsToProtocol(XVolumeBackendIOProtocol.self, XVolumeDaemonProtocol.self))
        let fskitService = XVolumeXPCService(core: core, targets: store, role: .fskitExtension, isAdminPeer: false)
        let (fsPreviewData, fsPreviewError) = await withCheckedContinuation { c in
            fskitService.previewTargetImport(payloadData) { c.resume(returning: ($0, $1)) }
        }
        #expect(fsPreviewData == nil)
        #expect(fsPreviewError != nil)

        let (fsImportData, fsImportError) = await withCheckedContinuation { c in
            fskitService.importTargets(payloadData) { c.resume(returning: ($0, $1)) }
        }
        #expect(fsImportData == nil)
        #expect(fsImportError != nil)
        #expect(await store.all().isEmpty)

        // 2. Non-admin management peer may preview (read-only) but cannot mutate TargetStore.
        let nonAdminService = XVolumeXPCService(core: core, targets: store, role: .managementApp, isAdminPeer: false)
        let (nonAdminPreviewData, nonAdminPreviewError) = await withCheckedContinuation { c in
            nonAdminService.previewTargetImport(payloadData) { c.resume(returning: ($0, $1)) }
        }
        #expect(nonAdminPreviewError == nil)
        let nonAdminPreview = try JSONDecoder().decode(TargetImportReport.self, from: try #require(nonAdminPreviewData))
        #expect(nonAdminPreview.dryRun)
        #expect(nonAdminPreview.sourceExists)
        #expect(nonAdminPreview.importedCount == 1)
        #expect(nonAdminPreview.targetsNeedingCredentials.map(\.id) == ["xpc-import-1"])
        #expect(await store.all().isEmpty)

        let (nonAdminImportData, nonAdminImportError) = await withCheckedContinuation { c in
            nonAdminService.importTargets(payloadData) { c.resume(returning: ($0, $1)) }
        }
        #expect(nonAdminImportData == nil)
        #expect(nonAdminImportError != nil)
        #expect(await store.all().isEmpty)

        // 3. Admin management peer succeeds on import and populates TargetStore cleanly.
        let adminService = XVolumeXPCService(core: core, targets: store, role: .managementApp, isAdminPeer: true)
        let (importData, importError) = await withCheckedContinuation { c in
            adminService.importTargets(payloadData) { c.resume(returning: ($0, $1)) }
        }
        #expect(importError == nil)
        let liveReport = try JSONDecoder().decode(TargetImportReport.self, from: try #require(importData))
        #expect(!liveReport.dryRun)
        #expect(liveReport.importedCount == 1)
        #expect(liveReport.skippedCount == 0)
        #expect(liveReport.targetsNeedingCredentials.map(\.id) == ["xpc-import-1"])
        #expect(await store.all().map(\.id) == ["xpc-import-1"])

        // 4. Mixed-case hostname duplicate over XPC is skipped idempotently.
        let mixedCasePayload = Data("""
        [
          {
            "id": "xpc-import-1-dup",
            "displayName": "Office NAS Upper",
            "host": "10.10.0.5",
            "port": 3260,
            "targetIQN": "iqn.2026-11.io.wangan.xvolume:office",
            "lun": 0,
            "autoAttach": false
          },
          {
            "id": "xpc-import-dns-1",
            "displayName": "Lab Host",
            "host": "Storage.Example.Local",
            "port": 3260,
            "targetIQN": "iqn.2026-11.io.wangan.xvolume:lab",
            "lun": 0,
            "autoAttach": false
          },
          {
            "id": "xpc-import-dns-2",
            "displayName": "Lab Host Dup",
            "host": "storage.example.local",
            "port": 3260,
            "targetIQN": "iqn.2026-11.io.wangan.xvolume:lab",
            "lun": 0,
            "autoAttach": false
          }
        ]
        """.utf8)
        let (mixedData, mixedError) = await withCheckedContinuation { c in
            adminService.importTargets(mixedCasePayload) { c.resume(returning: ($0, $1)) }
        }
        #expect(mixedError == nil)
        let mixedReport = try JSONDecoder().decode(TargetImportReport.self, from: try #require(mixedData))
        #expect(mixedReport.importedCount == 1)
        #expect(mixedReport.skippedCount == 2)

        // 5. Malformed JSON and >4 MiB payloads fail cleanly over XPC without mutating store.
        let (badJSONData, badJSONError) = await withCheckedContinuation { c in
            adminService.previewTargetImport(Data("{not-an-array".utf8)) { c.resume(returning: ($0, $1)) }
        }
        #expect(badJSONData == nil)
        #expect(badJSONError != nil)

        let oversizedData = Data(repeating: 0x20, count: TargetConfigImporter.maxPayloadBytes + 1)
        let (bigData, bigError) = await withCheckedContinuation { c in
            adminService.importTargets(oversizedData) { c.resume(returning: ($0, $1)) }
        }
        #expect(bigData == nil)
        #expect(bigError != nil)
        #expect(await store.all().count == 2)
    }

    @Test("rejects oversized (>4 MiB) files and non-regular files (directories) atomically via O_NOFOLLOW")
    func rejectsOversizedAndNonRegularSourceFiles() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dst = dir.appendingPathComponent("xvolume/targets.json")
        let destStore = TargetStore(url: dst)

        // Directory is non-regular -> EINVAL
        do {
            _ = try await TargetConfigImporter.importTargets(
                fromFileAt: dir,
                destinationURL: dst,
                destinationStore: destStore,
                dryRun: true
            )
            Issue.record("Expected directory import to throw POSIXError.EINVAL")
        } catch let err as POSIXError {
            #expect(err.code == .EINVAL)
        }

        // File exceeding 4 MiB -> EFBIG
        let huge = dir.appendingPathComponent("huge-targets.json")
        try Data(repeating: 0x20, count: TargetConfigImporter.maxPayloadBytes + 1).write(to: huge)
        do {
            _ = try await TargetConfigImporter.importTargets(
                fromFileAt: huge,
                destinationURL: dst,
                destinationStore: destStore,
                dryRun: true
            )
            Issue.record("Expected >4 MiB file import to throw POSIXError.EFBIG")
        } catch let err as POSIXError {
            #expect(err.code == .EFBIG)
        }
    }
}
