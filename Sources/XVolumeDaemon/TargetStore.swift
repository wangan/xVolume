//
//  TargetStore.swift
//  Where configured targets live.
//
//  Daemon-side rather than app-side: a boot-time auto-attach must read this
//  before anyone logs in, and an app's container is not readable then.
//
//  Secrets are NOT here. `TargetRecord` carries a CHAP *username*; the secret
//  lives in the keychain under the record's id. The file is still 0600 in a
//  0700 directory — record ids have served as credential selectors before,
//  and "this data is harmless" is a claim about code elsewhere.
//

import Foundation
import XVolumeCore

public actor TargetStore {
    /// `/Library/Application Support/...` rather than `~/Library`: root-owned,
    /// readable before login, and the same file for every user of the machine —
    /// which matches the fact that the storage session is a machine-level resource,
    /// not a per-user one.
    public static let defaultURL = URL(fileURLWithPath:
        "/Library/Application Support/io.wangan.xvolume/targets.json")

    public let url: URL
    private var cache: [TargetRecord]?

    public init(url: URL = TargetStore.defaultURL) {
        self.url = url
    }

    public func all() -> [TargetRecord] {
        if let cache { return cache }
        let loaded = load()
        cache = loaded
        return loaded
    }

    /// Describes which Keychain credentials must be purged atomically before a
    /// `TargetStore.save` persists to disk (C-SEC-1).
    public struct CredentialPurgePlan: Sendable, Equatable {
        public let targetID: String
        public let initiator: Bool
        public let mutual: Bool
    }

    /// Insert or update. Returns the record as stored — its id may differ:
    /// identity is (host, port, targetIQN, lun), not the id. Twins would share
    /// a `MountpointTag` (derived from those values) and so a mount point.
    /// When a twin exists the **existing** id wins, keeping the keychain item
    /// and mount point stable.
    @discardableResult
    public func save(
        _ record: TargetRecord,
        beforePersistPurge: ((CredentialPurgePlan) throws -> Void)? = nil
    ) throws -> TargetRecord {
        try saveWithBeforeState(record, beforePersistPurge: beforePersistPurge).stored
    }

    private func computePurgePlans(for incoming: TargetRecord, in records: [TargetRecord]) -> [CredentialPurgePlan] {
        var plans: [CredentialPurgePlan] = []
        if let selfSameTarget = records.first(where: { $0.id == incoming.id && isSameTarget($0, incoming) }) {
            // Preserve the existing record's own ID when editing it in place,
            // while purging any stale duplicate twins left on disk.
            var seenRetired: Set<String> = []
            for other in records where other.id != incoming.id && isSameTarget(other, incoming) {
                if seenRetired.insert(other.id).inserted {
                    plans.append(CredentialPurgePlan(targetID: other.id, initiator: true, mutual: true))
                }
            }
            let initChanged = selfSameTarget.chapUser != incoming.chapUser
            let mutualChanged = selfSameTarget.mutualChapUser != incoming.mutualChapUser
            if initChanged || mutualChanged {
                plans.append(CredentialPurgePlan(targetID: selfSameTarget.id, initiator: initChanged, mutual: mutualChanged))
            }
            return plans
        }
        if let twin = records.first(where: { $0.id != incoming.id && isSameTarget($0, incoming) }) {
            // The incoming record ID is retired into `twin.id` (whether editing an
            // existing separate record B into twin A, or re-adding with a new UUID).
            // Purge all Keychain secrets under the retiring incoming ID AND any
            // other collapsed duplicate twins before persisting.
            var seenRetired: Set<String> = [incoming.id]
            plans.append(CredentialPurgePlan(targetID: incoming.id, initiator: true, mutual: true))
            for other in records where other.id != twin.id && isSameTarget(other, incoming) {
                if seenRetired.insert(other.id).inserted {
                    plans.append(CredentialPurgePlan(targetID: other.id, initiator: true, mutual: true))
                }
            }
            let initChanged = twin.chapUser != incoming.chapUser
            let mutualChanged = twin.mutualChapUser != incoming.mutualChapUser
            if initChanged || mutualChanged {
                plans.append(CredentialPurgePlan(targetID: twin.id, initiator: initChanged, mutual: mutualChanged))
            }
            return plans
        }
        if let existing = records.first(where: { $0.id == incoming.id }) {
            let portalChanged = existing.host.caseInsensitiveCompare(incoming.host) != .orderedSame
                || existing.port != incoming.port
                || existing.targetIQN != incoming.targetIQN
            if portalChanged {
                return [CredentialPurgePlan(targetID: existing.id, initiator: true, mutual: true)]
            }
            let initChanged = existing.chapUser != incoming.chapUser
            let mutualChanged = existing.mutualChapUser != incoming.mutualChapUser
            guard initChanged || mutualChanged else { return [] }
            return [CredentialPurgePlan(targetID: existing.id, initiator: initChanged, mutual: mutualChanged)]
        }
        // Brand-new record: clear any orphaned Keychain items under `incoming.id`.
        return [CredentialPurgePlan(targetID: incoming.id, initiator: true, mutual: true)]
    }

    public func credentialPurgeTargetID(for incoming: TargetRecord) -> String? {
        computePurgePlans(for: incoming, in: all()).first?.targetID
    }

    @discardableResult
    public func saveWithBeforeState(
        _ record: TargetRecord,
        beforePersistPurge: ((CredentialPurgePlan) throws -> Void)? = nil
    ) throws -> (stored: TargetRecord, previous: TargetRecord?) {
        guard !record.id.isEmpty, !record.id.hasPrefix("mutual:") else {
            throw POSIXError(.EINVAL)
        }
        var records = all()
        // Evaluate and execute Keychain credential purges inside the SAME actor
        // turn before persisting so no concurrent `saveTarget` can interleave,
        // and a Keychain deletion error aborts the save before touching disk.
        if let beforePersistPurge {
            for plan in computePurgePlans(for: record, in: records) {
                try beforePersistPurge(plan)
            }
        }

        var incoming = record
        var previous: TargetRecord?

        if let index = records.firstIndex(where: { $0.id == record.id && isSameTarget($0, record) }) {
            previous = records[index]
            records[index] = incoming
            // Collapse any pre-existing stale twins while preserving `record.id`.
            records.removeAll { $0.id != incoming.id && isSameTarget($0, incoming) }
        } else if let index = records.firstIndex(where: { $0.id != record.id && isSameTarget($0, record) }) {
            previous = records[index]
            let retiredID = record.id
            incoming.id = records[index].id
            records[index] = incoming
            // Collapse any *other* twins AND remove the retiring record that was
            // edited into this twin so stale entries never linger in `records`.
            records.removeAll {
                ($0.id != incoming.id && isSameTarget($0, incoming))
                    || ($0.id == retiredID && $0.id != incoming.id)
            }
        } else if let index = records.firstIndex(where: { $0.id == record.id }) {
            previous = records[index]
            records[index] = incoming
        } else {
            records.append(incoming)
        }
        try persist(records)
        return (incoming, previous)
    }

    /// Clears the in-memory cache (used after `removeAllData` removes the
    /// backing directory on disk so all XPC connections immediately observe
    /// the empty state).
    public func resetCache() {
        cache = nil
    }

    /// The configured target with this stable record identifier, if any.
    public func record(id: String) -> TargetRecord? {
        all().first { $0.id == id }
    }

    /// Runs a synchronous operation serialized on the `TargetStore` actor with
    /// the current record for `id`, preventing TOCTOU interleaving between
    /// Keychain credential mutations and `save`/`delete`.
    public func withRecord<T: Sendable>(
        id: String,
        _ body: (TargetRecord?) throws -> T
    ) rethrows -> T {
        try body(all().first { $0.id == id })
    }

    /// The configured target at this portal, if any. Login resolves
    /// credentials through here rather than from the caller, so the daemon
    /// only authenticates to portals the user configured. Same identity
    /// tuple as `save`.
    public func record(host: String, port: UInt16, targetIQN: String, lun: UInt64) -> TargetRecord? {
        all().first {
            $0.host.caseInsensitiveCompare(host) == .orderedSame
                && $0.port == port
                && $0.targetIQN == targetIQN
                && $0.lun == lun
        }
    }

    /// The configured target for this name at this portal, whatever LUN its
    /// record names. For listing a target's units — the step that tells the
    /// user what the LUN should be, so it cannot be keyed on it.
    public func record(host: String, port: UInt16, targetIQN: String) -> TargetRecord? {
        all().first {
            $0.host.caseInsensitiveCompare(host) == .orderedSame
                && $0.port == port
                && $0.targetIQN == targetIQN
        }
    }

    private func isSameTarget(_ a: TargetRecord, _ b: TargetRecord) -> Bool {
        a.host.caseInsensitiveCompare(b.host) == .orderedSame
            && a.port == b.port
            && a.targetIQN == b.targetIQN
            && a.lun == b.lun
    }

    public func delete(
        id: String,
        beforePersistPurge: (() throws -> Void)? = nil
    ) throws {
        var records = all()
        if let beforePersistPurge {
            try beforePersistPurge()
        }
        records.removeAll { $0.id == id }
        try persist(records)
    }

    // MARK: - Disk

    /// A corrupt file returns an empty list rather than refusing to start the
    /// daemon; the broken file is moved aside for inspection, not deleted.
    private func load() -> [TargetRecord] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        do {
            let data = try Data(contentsOf: url)
            let records = try JSONDecoder().decode([TargetRecord].self, from: data)

            // Retire any `workloadProfile` left by the removed workload
            // picker: nothing can clear one now, and a stale value pins that
            // volume's readahead depth. Rewritten to disk, or the next daemon
            // start would pin it again.
            let stale = records.filter { $0.workloadProfile != nil }
            guard stale.isEmpty else {
                let cleaned = records.map { record -> TargetRecord in
                    var r = record
                    r.workloadProfile = nil
                    return r
                }
                // Best-effort: if the rewrite fails the daemon still runs with
                // the cleared values, and tries again next load.
                try? persist(cleaned)
                DaemonLog.lifecycle("cleared a stale workload profile from \(stale.count) "
                              + "target(s); readahead depth is chosen automatically")
                return cleaned
            }
            return records
        } catch {
            let quarantined = url.appendingPathExtension("corrupt")
            try? FileManager.default.removeItem(at: quarantined)
            try? FileManager.default.moveItem(at: url, to: quarantined)
            DaemonLog.error("targets.json was unreadable (\(error)); moved to "
                            + "\(quarantined.lastPathComponent) and starting empty")
            return []
        }
    }

    private static func refuseSymlink(at path: String) throws {
        var st = stat()
        if lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
            throw POSIXError(.ELOOP)
        }
    }

    private func persist(_ records: [TargetRecord]) throws {
        let dir = url.deletingLastPathComponent()
        try Self.refuseSymlink(at: dir.path)
        try Self.refuseSymlink(at: url.path)

        // 0700/0600: nothing unprivileged has any business reading this —
        // every legitimate reader is this daemon or the authenticated XPC
        // channel. If the directory already exists with restrictive mode
        // (e.g. macOS's per-user temporaryDirectory `/var/folders/.../T`),
        // avoid redundant chmod/setAttributes calls that fail with EPERM.
        var dirStat = stat()
        if lstat(dir.path, &dirStat) != 0 {
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try Self.refuseSymlink(at: dir.path)
            if lstat(dir.path, &dirStat) == 0, (dirStat.st_mode & 0o077) != 0 {
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o700], ofItemAtPath: dir.path)
            }
        } else {
            guard (dirStat.st_mode & S_IFMT) == S_IFDIR else {
                throw POSIXError((dirStat.st_mode & S_IFMT) == S_IFLNK ? .ELOOP : .ENOTDIR)
            }
            if (dirStat.st_mode & S_ISVTX) == 0, (dirStat.st_mode & 0o077) != 0 {
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o700], ofItemAtPath: dir.path)
            }
        }

        let encoder = JSONEncoder()
        // Sorted and pretty so the file diffs cleanly and reads by eye.
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(records)

        // Atomic write via a 0600 temp file in the same 0700 directory,
        // avoiding following any symlink at `url`.
        let tempURL = dir.appendingPathComponent(".targets.json.\(UUID().uuidString).tmp")
        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var writeFailed = true
        var fdOpen = true
        defer {
            if fdOpen {
                close(fd)
            }
            if writeFailed {
                unlink(tempURL.path)
            }
        }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                written += n
            }
        }
        guard fchmod(fd, 0o600) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        _ = fsync(fd)
        close(fd)
        fdOpen = false
        try Self.refuseSymlink(at: url.path)
        guard rename(tempURL.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        writeFailed = false
        cache = records
    }
}
