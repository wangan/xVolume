import Darwin
import Foundation
import XVolumeCore

/// Strictly read-only importer for external `targets.json` configurations into
/// `xVolume`'s `TargetStore`.
///
/// Keychain credentials are NOT imported across files or app identities, so
/// `TargetImportReport.targetsNeedingCredentials` lists every imported target
/// whose CHAP or mutual-CHAP secret must be entered into
/// `io.wangan.xvolume.credentials`.
public enum TargetConfigImporter {
    public static let destinationKeychainService = TargetImportReport.defaultDestinationKeychainService

    /// Maximum JSON payload accepted for target import (4 MiB).
    public static let maxPayloadBytes = 4 * 1024 * 1024

    private struct DedupKey: Hashable {
        let host: String
        let port: UInt16
        let targetIQN: String
        let lun: UInt64

        init(_ record: TargetRecord) {
            self.host = record.host.lowercased()
            self.port = record.port
            self.targetIQN = record.targetIQN
            self.lun = record.lun
        }
    }

    /// Reads `sourceURL` strictly read-only using `O_NOFOLLOW` (rejecting
    /// symlinks, non-regular files, and payloads above `maxPayloadBytes`
    /// without a `lstat`-to-`open` TOCTOU window), deduplicates against
    /// `destinationStore` and within the source payload by
    /// `(host.lowercased(), port, targetIQN, lun)`, and writes new records to
    /// `destinationStore` unless `dryRun` is true.
    public static func importTargets(
        fromFileAt sourceURL: URL,
        destinationURL: URL = TargetStore.defaultURL,
        destinationStore: TargetStore? = nil,
        dryRun: Bool = false
    ) async throws -> TargetImportReport {
        let fd = open(sourceURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 {
            let err = errno
            if err == ENOENT {
                return TargetImportReport(
                    sourcePath: sourceURL.path,
                    destinationPath: destinationURL.path,
                    dryRun: dryRun,
                    sourceExists: false,
                    importedTargets: [],
                    skippedTargets: [],
                    targetsNeedingCredentials: []
                )
            }
            if err == ELOOP {
                throw POSIXError(.ELOOP)
            }
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        defer { close(fd) }

        var sourceStat = stat()
        guard fstat(fd, &sourceStat) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard (sourceStat.st_mode & S_IFMT) == S_IFREG else {
            throw POSIXError(.EINVAL)
        }
        if sourceStat.st_size > off_t(maxPayloadBytes) {
            throw POSIXError(.EFBIG)
        }

        var data = Data()
        if sourceStat.st_size > 0 {
            data.reserveCapacity(Int(sourceStat.st_size))
        }
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.read(fd, base, raw.count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if n == 0 { break }
            if data.count + n > maxPayloadBytes {
                throw POSIXError(.EFBIG)
            }
            data.append(contentsOf: buffer[0..<n])
        }

        return try await importTargets(
            from: data,
            sourceDescription: sourceURL.path,
            destinationURL: destinationURL,
            destinationStore: destinationStore,
            dryRun: dryRun
        )
    }

    /// Parses an in-memory `targets.json` payload, deduplicates against
    /// `destinationStore` and within `data` by
    /// `(host.lowercased(), port, targetIQN, lun)`, and writes new records to
    /// `destinationStore` unless `dryRun` is true.
    public static func importTargets(
        from data: Data,
        sourceDescription: String = "targets.json",
        destinationURL: URL = TargetStore.defaultURL,
        destinationStore: TargetStore? = nil,
        dryRun: Bool = false
    ) async throws -> TargetImportReport {
        guard data.count <= maxPayloadBytes else {
            throw POSIXError(.EFBIG)
        }

        let store = destinationStore ?? TargetStore(url: destinationURL)
        let sourceRecords = try JSONDecoder().decode([TargetRecord].self, from: data)

        let existingRecords = await store.all()
        var seenKeys = Set(existingRecords.map(DedupKey.init))
        var existingIDs = Set(existingRecords.map(\.id))

        var importedTargets: [TargetImportSummary] = []
        var skippedTargets: [TargetImportSummary] = []
        var needingCredentials: [TargetImportSummary] = []

        for var record in sourceRecords {
            if record.protocolKind == nil {
                record.protocolKind = VolumeProtocolKind.infer(targetName: record.targetIQN)
            }
            let needsCredentials =
                !(record.chapUser?.isEmpty ?? true)
                || !(record.mutualChapUser?.isEmpty ?? true)

            let key = DedupKey(record)
            if seenKeys.contains(key) {
                skippedTargets.append(
                    TargetImportSummary(record: record, needsCredentialReentry: needsCredentials)
                )
                continue
            }

            seenKeys.insert(key)
            if record.id.isEmpty || record.id.hasPrefix("mutual:") || existingIDs.contains(record.id) {
                var freshID = UUID().uuidString
                while existingIDs.contains(freshID) {
                    freshID = UUID().uuidString
                }
                record.id = freshID
            }
            existingIDs.insert(record.id)

            let finalRecord: TargetRecord
            if dryRun {
                finalRecord = record
            } else {
                finalRecord = try await store.save(record)
            }
            let summary = TargetImportSummary(
                record: finalRecord,
                needsCredentialReentry: needsCredentials
            )
            importedTargets.append(summary)
            if needsCredentials {
                needingCredentials.append(summary)
            }
        }

        return TargetImportReport(
            sourcePath: sourceDescription,
            destinationPath: destinationURL.path,
            dryRun: dryRun,
            sourceExists: true,
            importedTargets: importedTargets,
            skippedTargets: skippedTargets,
            targetsNeedingCredentials: needingCredentials
        )
    }
}

private extension TargetImportSummary {
    init(record: TargetRecord, needsCredentialReentry: Bool) {
        self.init(
            id: record.id,
            displayName: record.displayName,
            host: record.host,
            port: record.port,
            targetIQN: record.targetIQN,
            lun: record.lun,
            protocolKind: record.effectiveProtocolKind,
            chapUser: record.chapUser,
            mutualChapUser: record.mutualChapUser,
            needsCredentialReentry: needsCredentialReentry
        )
    }
}
