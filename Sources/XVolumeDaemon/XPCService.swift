#if canImport(Network)
import Foundation
import os
import XVolumeCore
import iSCSIKit

/// XPC reply blocks are safe to invoke from any thread but aren't typed
/// Sendable; wrap them to cross into a Task without a data-race diagnostic.
private struct SendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// Bridges the @objc XPC protocol to the async `DaemonCore`. One instance per
/// XPC connection. Runs on macOS where NSXPCConnection is available.
public final class XVolumeXPCService: NSObject, XVolumeDaemonProtocol, @unchecked Sendable {
    private let core: DaemonCore
    private let targets: TargetStore
    private let driverKit: DriverKitSessionManager
    private let role: ClientAuthorization.XPCClientRole
    private let isAdminPeer: Bool

    /// What the extension asks for after login, resolved once from the record.
    private struct SessionBudgets {
        var readahead: Int
        var localCache: Int
    }

    private struct OwnershipState {
        var invalidationEpoch: UInt64 = 0
        var handles: Set<String> = []
        var budgets: [String: SessionBudgets] = [:]
    }

    /// Handles created on *this* connection plus monotonic invalidation epoch so
    /// an in-flight `login()` racing `connectionInvalidated()` can never leak
    /// an active session or wedge `DaemonCore.claimedUnits`.
    private let ownership = OSAllocatedUnfairLock(initialState: OwnershipState())

    public init(
        core: DaemonCore,
        targets: TargetStore = TargetStore(),
        driverKit: DriverKitSessionManager? = nil,
        role: ClientAuthorization.XPCClientRole = .managementApp,
        isAdminPeer: Bool = true
    ) {
        self.core = core
        self.targets = targets
        self.driverKit = driverKit ?? DriverKitSessionManager(core: core)
        self.role = role
        self.isAdminPeer = isAdminPeer
    }

    private func claimIfEpochMatches(
        _ handle: String,
        expectedEpoch: UInt64,
        budgets value: SessionBudgets
    ) -> Bool {
        ownership.withLock { state in
            guard state.invalidationEpoch == expectedEpoch else { return false }
            _ = state.handles.insert(handle)
            state.budgets[handle] = value
            return true
        }
    }

    private func release(_ handle: String) {
        ownership.withLock { state in
            _ = state.handles.remove(handle)
            state.budgets[handle] = nil
        }
    }

    /// Refuses rather than silently doing nothing: a client using a handle it
    /// does not own is a bug in that client, and it should hear about it.
    private func checkOwned(_ handle: String) -> NSError? {
        guard ownership.withLock({ $0.handles.contains(handle) }) else {
            return XVolumeError.nsError(
                from: SessionError.notActive,
                context: "Session \(handle) does not belong to this connection")
        }
        return nil
    }

    /// Enforces least-privilege role separation (`fsext` may only invoke block
    /// I/O methods) and admin authorization for root-owned target/Keychain
    /// mutations on multi-user systems.
    private func checkManagementAccess(requireAdmin: Bool, context: String) -> NSError? {
        guard role == .managementApp else {
            return XVolumeError.nsError(
                from: POSIXError(.EACCES),
                context: "\(context) is not permitted for the FSKit extension")
        }
        if requireAdmin && !isAdminPeer {
            return XVolumeError.nsError(
                from: POSIXError(.EACCES),
                context: "\(context) requires an administrator account")
        }
        return nil
    }

    public func discover(host: String, port: NSNumber, reply: @escaping ([String]?, Error?) -> Void) {
        if let denied = checkManagementAccess(requireAdmin: false, context: "Discovering targets") {
            reply(nil, denied)
            return
        }
        let portVal = port.uint16Value
        let box = SendableBox(reply)
        Task {
            do {
                let targets = try await core.discover(host: host, port: portVal)
                box.value(targets.map { "\($0.name)\t\($0.addresses.joined(separator: ","))" }, nil)
            } catch {
                box.value(nil, XVolumeError.nsError(from: error,
                                                  context: "Discovering targets at \(host)"))
            }
        }
    }

    /// Resolve a portal to the configured target and *that* target's
    /// credentials — the whole authorization model for login:
    /// - an unknown portal is refused, so the daemon only authenticates to
    ///   targets the user set up (`mount(8)` needs no root);
    /// - the CHAP identity comes from the record, so a client cannot choose
    ///   which stored secret is spent or where it goes;
    /// - a configured username with no secret throws, because a nil credential
    ///   makes `LoginStateMachine.start()` offer `AuthMethod=None`.
    private func credentials(host: String, port: UInt16, targetIQN: String, lun: UInt64)
        async throws -> (record: TargetRecord, chap: CHAP.Credentials?) {
        guard let record = await targets.record(host: host, port: port,
                                                targetIQN: targetIQN, lun: lun) else {
            throw DaemonAuthError.notConfigured(host: host, port: port,
                                                targetIQN: targetIQN, lun: lun)
        }
        guard let user = record.chapUser, !user.isEmpty else {
            return (record, nil)   // deliberately unauthenticated: the user configured no CHAP
        }
        guard let secret = KeychainStore.chapSecret(for: record.id) else {
            throw DaemonAuthError.secretMissing(user: user, target: record.displayName)
        }
        var chap = CHAP.Credentials(name: user, secret: secret)
        // Mutual CHAP only when both halves are configured — a mutual user
        // with no secret throws rather than silently going one-way. Gated on
        // CHAP.mutualIsOffered (see the note there); the record and keychain
        // item are left intact so re-enabling the flag restores the setup.
        if CHAP.mutualIsOffered, let mutualUser = record.mutualChapUser, !mutualUser.isEmpty {
            guard let mutualSecret = KeychainStore.chapSecret(for: record.id, kind: .mutual) else {
                throw DaemonAuthError.mutualSecretMissing(user: mutualUser,
                                                          target: record.displayName)
            }
            chap.mutualName = mutualUser
            chap.mutualSecret = mutualSecret
        } else if let mutualUser = record.mutualChapUser, !mutualUser.isEmpty {
            DaemonLog.auth("\(record.displayName): ignoring the stored mutual CHAP user "
                           + "“\(mutualUser)” — mutual CHAP is switched off in this build")
        }
        return (record, chap)
    }

    public func login(
        host: String, port: NSNumber, targetIQN: String, lun: NSNumber,
        reply: @escaping (String?, Error?) -> Void
    ) {
        if role == .managementApp && !isAdminPeer {
            reply(nil, XVolumeError.nsError(
                from: POSIXError(.EACCES),
                context: "Logging in to \(targetIQN) requires an administrator account"))
            return
        }
        let loginEpoch = ownership.withLock { $0.invalidationEpoch }
        let portVal = port.uint16Value
        let lunVal = lun.uint64Value
        let box = SendableBox(reply)
        Task {
            var presented: XVolumeError.LoginIdentity?
            do {
                let (record, chap) = try await self.credentials(
                    host: host, port: portVal,
                    targetIQN: targetIQN, lun: lunVal)
                guard self.ownership.withLock({ $0.invalidationEpoch == loginEpoch }) else {
                    throw SessionError.notActive
                }
                presented = self.identity(targetIQN: targetIQN, chap: chap)
                // The filesystem's session: it holds the unit for its life.
                // `testConnection` below is a read-only probe and does not.
                let handle = try await core.login(
                    host: host, port: portVal,
                    targetIQN: targetIQN, lun: lunVal, chap: chap,
                    protocolKind: record.effectiveProtocolKind,
                    flushPolicy: FlushPolicy(intervalSeconds: record.flushIntervalSeconds),
                    binding: record.interfaceBinding,
                    claimingUnit: true,
                    optimizeSequentialWrites: record.usesSequentialWriteOptimization
                )
                let sessionBudgets = SessionBudgets(
                    readahead: WorkloadProfile.pinnedBudgetBytes(stored: record.workloadProfile) ?? 0,
                    localCache: record.localCacheBytes
                )
                guard self.claimIfEpochMatches(handle, expectedEpoch: loginEpoch, budgets: sessionBudgets) else {
                    // The client disconnected while `core.login` was awaiting TCP/login:
                    // immediately tear down the session so `claimedUnits` is not wedged.
                    try? await core.logout(handle)
                    throw SessionError.notActive
                }
                box.value(handle, nil)
            } catch {
                box.value(nil, XVolumeError.nsError(from: error,
                                                  context: "Connecting to \(targetIQN)",
                                                  presentedAs: presented))
            }
        }
    }

    /// Who a login presents itself as, for the alert when the target refuses
    /// it: the target's own log names this, and the user is comparing the two.
    /// nil for NVMe, whose refusals already name the host NQN.
    private func identity(targetIQN: String, chap: CHAP.Credentials?) -> XVolumeError.LoginIdentity? {
        guard !VolumeProtocolKind.infer(targetName: targetIQN).isNVMe else { return nil }
        return XVolumeError.LoginIdentity(initiatorName: core.initiatorName, chapUser: chap?.name)
    }

    /// The client's XPC connection dropped (crash, kill, or a clean close
    /// without logout). Release every handle this connection owned, exactly
    /// as an explicit logout would: without this a client that dies mid-
    /// session leaks a live controller, its periodic flush timer, and a
    /// registry entry no surviving client may touch (they are refused by
    /// `checkOwned`). Runs on an XPC queue, so it hands the teardown to a
    /// detached task and returns at once — `core.logout` on a wedged session
    /// can take a full recovery cycle, which must not block the connection's
    /// invalidation.
    public func connectionInvalidated() {
        let handles = ownership.withLock { state -> [String] in
            state.invalidationEpoch &+= 1
            let snapshot = Array(state.handles)
            state.handles.removeAll()
            state.budgets.removeAll()
            return snapshot
        }
        guard !handles.isEmpty else { return }
        let box = SendableBox(handles)
        Task { [core] in
            for handle in box.value {
                do { try await core.logout(handle) }
                catch { DaemonLog.error("releasing \(handle) after its connection dropped: \(error)") }
            }
        }
    }

    public func logout(session: String, reply: @escaping (Error?) -> Void) {
        if let denied = checkOwned(session) { reply(denied); return }
        release(session)
        let box = SendableBox(reply)
        Task {
            do { try await core.logout(session); box.value(nil) }
            catch { box.value(XVolumeError.nsError(from: error, context: "Disconnecting")) }
        }
    }

    public func capacity(session: String, reply: @escaping (NSNumber, NSNumber, Error?) -> Void) {
        if let denied = checkOwned(session) { reply(0, 0, denied); return }
        let box = SendableBox(reply)
        Task {
            do {
                let (bs, count) = try await core.capacity(session)
                box.value(NSNumber(value: bs), NSNumber(value: count), nil)
            } catch {
                box.value(0, 0, XVolumeError.nsError(from: error,
                                                   context: "Reading the device size"))
            }
        }
    }

    public func readaheadBudget(session: String, reply: @escaping (NSNumber, Error?) -> Void) {
        if let denied = checkOwned(session) { reply(0, denied); return }
        // 0 means nothing pinned, adapt — also the right answer for a missing
        // entry; failing a mount over a tuning parameter would be worse.
        let bytes = ownership.withLock { $0.budgets[session]?.readahead } ?? 0
        reply(NSNumber(value: bytes), nil)
    }

    public func localCacheBytes(session: String, reply: @escaping (NSNumber, Error?) -> Void) {
        if let denied = checkOwned(session) { reply(0, denied); return }
        // 0 is off — also the answer for a missing entry: a mount must never
        // fail for a cache.
        let bytes = ownership.withLock { $0.budgets[session]?.localCache } ?? 0
        reply(NSNumber(value: bytes), nil)
    }

    public func read(session: String, offset: NSNumber, length: NSNumber, reply: @escaping (Data?, Error?) -> Void) {
        if let denied = checkOwned(session) { reply(nil, denied); return }
        let byteOffset = offset.uint64Value
        let byteLength = length.intValue
        let box = SendableBox(reply)
        Task {
            do {
                let data = try await core.read(session, offset: byteOffset, length: byteLength)
                box.value(data, nil)
            } catch {
                box.value(nil, XVolumeError.nsError(from: error, context: "Reading"))
            }
        }
    }

    public func readTraced(
        session: String,
        offset: NSNumber,
        length: NSNumber,
        requestID: NSNumber,
        frontendReceivedNanos: NSNumber,
        reply: @escaping (Data?, Data?, Error?) -> Void
    ) {
        if let denied = checkOwned(session) { reply(nil, nil, denied); return }
        let box = SendableBox(reply)
        let byteOffset = offset.uint64Value
        let byteLength = length.intValue
        let reqID = requestID.uint64Value
        let recvNanos = frontendReceivedNanos.uint64Value
        Task {
            do {
                let (data, trace) = try await core.readTraced(
                    session,
                    offset: byteOffset,
                    length: byteLength,
                    frontendReceivedNanos: recvNanos > 0 ? recvNanos : nil,
                    correlatedRequestID: reqID > 0 ? reqID : nil
                )
                let traceData = try? JSONEncoder().encode(trace)
                box.value(data, traceData, nil)
            } catch {
                box.value(nil, nil, XVolumeError.nsError(from: error, context: "Reading"))
            }
        }
    }

    public func write(session: String, offset: NSNumber, data: Data, reply: @escaping (Error?) -> Void) {
        if let denied = checkOwned(session) { reply(denied); return }
        let byteOffset = offset.uint64Value
        let box = SendableBox(reply)
        Task {
            do { try await core.write(session, offset: byteOffset, data: data); box.value(nil) }
            catch { box.value(XVolumeError.nsError(from: error, context: "Writing")) }
        }
    }

    public func writeTraced(
        session: String,
        offset: NSNumber,
        data: Data,
        requestID: NSNumber,
        frontendReceivedNanos: NSNumber,
        reply: @escaping (Data?, Error?) -> Void
    ) {
        if let denied = checkOwned(session) { reply(nil, denied); return }
        let box = SendableBox(reply)
        let byteOffset = offset.uint64Value
        let reqID = requestID.uint64Value
        let recvNanos = frontendReceivedNanos.uint64Value
        Task {
            do {
                let trace = try await core.writeTraced(
                    session,
                    offset: byteOffset,
                    data: data,
                    frontendReceivedNanos: recvNanos > 0 ? recvNanos : nil,
                    correlatedRequestID: reqID > 0 ? reqID : nil
                )
                let traceData = try? JSONEncoder().encode(trace)
                box.value(traceData, nil)
            } catch {
                box.value(nil, XVolumeError.nsError(from: error, context: "Writing"))
            }
        }
    }

    public func flush(session: String, reply: @escaping (Error?) -> Void) {
        if let denied = checkOwned(session) { reply(denied); return }
        let box = SendableBox(reply)
        Task {
            do { try await core.flush(session); box.value(nil) }
            catch { box.value(XVolumeError.nsError(from: error, context: "Flushing")) }
        }
    }

    public func flushTraced(
        session: String,
        requestID: NSNumber,
        frontendReceivedNanos: NSNumber,
        reply: @escaping (Data?, Error?) -> Void
    ) {
        if let denied = checkOwned(session) { reply(nil, denied); return }
        let box = SendableBox(reply)
        let reqID = requestID.uint64Value
        let recvNanos = frontendReceivedNanos.uint64Value
        Task {
            do {
                let trace = try await core.flushTraced(
                    session,
                    frontendReceivedNanos: recvNanos > 0 ? recvNanos : nil,
                    correlatedRequestID: reqID > 0 ? reqID : nil
                )
                let traceData = try? JSONEncoder().encode(trace)
                box.value(traceData, nil)
            } catch {
                box.value(nil, XVolumeError.nsError(from: error, context: "Flushing"))
            }
        }
    }

    /// Synchronous and stateless on purpose: it must answer even when the
    /// session engine is wedged — this call is what tells "daemon alive but
    /// stuck" apart from "daemon not running". The two identities are the
    /// core's own `nonisolated` constants, so reading them never waits on it.
    public func daemonInfo(reply: @escaping (Data?, Error?) -> Void) {
        // Bundle.main inside <app>/Contents/MacOS resolves to the containing
        // .app, so this reports the shipping app's version; loose `swift run`
        // has no Info.plist, hence "local".
        let info = Bundle.main.infoDictionary
        let relaxed: Bool
        #if DEBUG
        relaxed = true
        #else
        relaxed = false
        #endif
        let payload = DaemonInfo(
            version: info?["CFBundleShortVersionString"] as? String ?? "local",
            build: info?["CFBundleVersion"] as? String ?? "0",
            pid: ProcessInfo.processInfo.processIdentifier,
            authorizationRelaxed: relaxed,
            hostNQN: core.hostNQN,
            initiatorName: core.initiatorName,
            // Which copy launchd runs, so the app can tell a daemon registered
            // from another copy of itself (docs/daemon-registration.md).
            bundlePath: DaemonPlacement.bundlePath(ofBundleAt: Bundle.main.bundleURL),
            driverKitCompiled: true,
            driverKitAuthMode: DriverKitSessionManager.detectedDaemonAuthMode(
                infoDictionary: info,
                bundlePath: Bundle.main.bundlePath
            )
        )
        do {
            reply(try JSONEncoder().encode(payload), nil)
        } catch {
            reply(nil, error)
        }
    }

    /// The mount table and the restart, swapped by tests so that no test can
    /// read this Mac's mounts as empty and then really kill fskitd.
    nonisolated(unsafe) static var mountTable: () -> [MountTableEntry] = { MountTable.read() }
    nonisolated(unsafe) static var restartFSKit: () throws -> Int32 = {
        // killall, not `launchctl kickstart -k`: SIP forbids launchctl job
        // control on Apple's daemons, while signalling as root is allowed and
        // launchd respawns on demand (docs/fskit-notes.md). The
        // argument list is a literal; nothing from the client reaches it.
        let killall = Process()
        killall.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        killall.arguments = ["fskitd"]
        try killall.run()
        killall.waitUntilExit()
        return killall.terminationStatus
    }

    public func refreshFSKitEnablement(reply: @escaping (Error?) -> Void) {
        if let denied = checkManagementAccess(requireAdmin: true, context: "Turning on the filesystem extension") {
            reply(denied)
            return
        }
        // Killing fskitd kills every FSKit extension instance on the Mac, in
        // every account, and their volumes go down mid-write
        // (docs/open-questions.md item 14: seen 2026-10-22 and again
        // 2026-11-02, a second account's first Setup taking the first
        // account's attached volume with it). Root sees every account's
        // mounts, so the refusal belongs here, where the kill is; Setup
        // checks first only to say it in its own words.
        let mounted = FSKitRestart.mountsItWouldDisconnect(Self.mountTable())
        guard mounted.isEmpty else {
            let refused = FSKitRestart.Refused(mounted: mounted)
            DaemonLog.error("refreshFSKitEnablement refused: would disconnect "
                            + refused.mounted.joined(separator: "; "))
            reply(XVolumeError.nsError(from: refused, context: "Turning on the filesystem extension"))
            return
        }
        do {
            let status = try Self.restartFSKit()
            // Exit 1 (nothing matched) is fine: fskitd is on-demand, and the
            // next mount starts a fresh one that reads the new file.
            DaemonLog.lifecycle("refreshFSKitEnablement: killall fskitd exited \(status)")
            reply(nil)
        } catch {
            DaemonLog.error("refreshFSKitEnablement failed: \(error)")
            reply(error)
        }
    }

    public func listSessions(reply: @escaping ([String]) -> Void) {
        guard role == .managementApp else {
            reply([])
            return
        }
        let box = SendableBox(reply)
        Task { box.value(await core.sessionHandles()) }
    }

    // MARK: - Configured targets

    public func listTargets(reply: @escaping (Data?, Error?) -> Void) {
        if let denied = checkManagementAccess(requireAdmin: false, context: "Reading saved targets") {
            reply(nil, denied)
            return
        }
        let box = SendableBox(reply)
        Task {
            do { box.value(try JSONEncoder().encode(await targets.all()), nil) }
            catch { box.value(nil, XVolumeError.nsError(from: error, context: "Reading saved targets")) }
        }
    }

    public func saveTarget(_ record: Data, reply: @escaping (Data?, Error?) -> Void) {
        if let denied = checkManagementAccess(requireAdmin: true, context: "Saving the target") {
            reply(nil, denied)
            return
        }
        let box = SendableBox(reply)
        Task {
            do {
                let incoming = try JSONDecoder().decode(TargetRecord.self, from: record)
                guard !incoming.id.isEmpty, !incoming.id.hasPrefix("mutual:") else {
                    throw POSIXError(.EINVAL)
                }
                // C-SEC-1: Evaluate and purge Keychain secrets atomically inside
                // `targets.save` BEFORE persisting so no concurrent `saveTarget`
                // can interleave and a Keychain deletion error aborts the save
                // without modifying `targets.json`.
                let stored = try await targets.save(incoming) { plan in
                    if plan.initiator && plan.mutual {
                        try KeychainStore.deleteAllSecrets(for: plan.targetID)
                    } else if plan.initiator {
                        try KeychainStore.deleteCHAPSecret(for: plan.targetID, kind: .initiator)
                    } else if plan.mutual {
                        try KeychainStore.deleteCHAPSecret(for: plan.targetID, kind: .mutual)
                    }
                }
                box.value(try JSONEncoder().encode(stored), nil)
            } catch {
                box.value(nil, XVolumeError.nsError(from: error, context: "Saving the target"))
            }
        }
    }

    public func deleteTarget(id: String, reply: @escaping (Error?) -> Void) {
        if let denied = checkManagementAccess(requireAdmin: true, context: "Deleting the target") {
            reply(denied)
            return
        }
        let box = SendableBox(reply)
        Task {
            do {
                // Both secret halves go with the target: an orphaned keychain
                // item would be inherited by a later target reusing the id.
                // Secrets first, atomically inside `targets.delete` so no
                // concurrent `setCHAPSecret` can write an orphan between purge
                // and removal, and a refusal leaves the record in place so the
                // removal can be retried.
                try await targets.delete(id: id) {
                    try KeychainStore.deleteAllSecrets(for: id)
                }
                box.value(nil)
            } catch {
                box.value(XVolumeError.nsError(from: error, context: "Deleting the target"))
            }
        }
    }

    // MARK: - Credentials

    public func setCHAPSecret(targetID: String, secret: String, reply: @escaping (Error?) -> Void) {
        let context = "Saving the CHAP secret"
        if let denied = checkManagementAccess(requireAdmin: true, context: context) {
            reply(denied)
            return
        }
        guard !targetID.isEmpty, !targetID.hasPrefix("mutual:") else {
            reply(XVolumeError.nsError(from: POSIXError(.EINVAL), context: context))
            return
        }
        let box = SendableBox(reply)
        Task {
            do {
                let storeError: Error? = try await targets.withRecord(id: targetID) { record in
                    guard let record else {
                        throw POSIXError(.ENOENT)
                    }
                    _ = try CHAP.Credentials.validated(
                        name: record.chapUser ?? "",
                        secret: secret
                    )
                    if let existingMutual = KeychainStore.chapSecret(for: targetID, kind: .mutual),
                       existingMutual == secret {
                        throw CHAP.CredentialError.sameSecretBothDirections
                    }
                    return Self.storeSecret(secret, for: targetID, kind: .initiator, context: context)
                }
                box.value(storeError)
            } catch {
                box.value(XVolumeError.nsError(from: error, context: context))
            }
        }
    }

    public func deleteCHAPSecret(targetID: String, reply: @escaping (Error?) -> Void) {
        let context = "Removing the CHAP secret"
        if let denied = checkManagementAccess(requireAdmin: true, context: context) {
            reply(denied)
            return
        }
        let box = SendableBox(reply)
        Task {
            do {
                try await targets.withRecord(id: targetID) { _ in
                    try KeychainStore.deleteCHAPSecret(for: targetID)
                }
                box.value(nil)
            } catch {
                box.value(XVolumeError.nsError(from: error, context: context))
            }
        }
    }

    /// Store, then read back and compare. Both halves matter: the store's
    /// status is what says *why* a write was refused, and only an exact
    /// read-back proves the new secret is the one in force — a non-nil
    /// read-back was satisfied by the old secret surviving a failed rotation.
    static func storeSecret(_ secret: String, for targetID: String,
                            kind: KeychainStore.Kind, context: String) -> Error? {
        do {
            try KeychainStore.store(secret, for: targetID, kind: kind)
        } catch {
            return XVolumeError.nsError(from: error, context: context)
        }
        guard KeychainStore.chapSecret(for: targetID, kind: kind) == secret else {
            return XVolumeError.nsError(from: KeychainStore.StoreFailure.notPersisted, context: context)
        }
        return nil
    }

    public func hasCHAPSecret(targetID: String, reply: @escaping (Bool) -> Void) {
        guard role == .managementApp else { reply(false); return }
        let box = SendableBox(reply)
        Task {
            box.value(KeychainStore.chapSecret(for: targetID) != nil)
        }
    }

    public func setMutualCHAPSecret(targetID: String, secret: String,
                                    reply: @escaping (Error?) -> Void) {
        let context = "Saving the mutual CHAP secret"
        if let denied = checkManagementAccess(requireAdmin: true, context: context) {
            reply(denied)
            return
        }
        guard !targetID.isEmpty, !targetID.hasPrefix("mutual:") else {
            reply(XVolumeError.nsError(from: POSIXError(.EINVAL), context: context))
            return
        }
        let box = SendableBox(reply)
        Task {
            do {
                let storeError: Error? = try await targets.withRecord(id: targetID) { record in
                    guard let record else {
                        throw POSIXError(.ENOENT)
                    }
                    guard let mutualUser = record.mutualChapUser, !mutualUser.isEmpty else {
                        throw CHAP.CredentialError.emptyName
                    }
                    if let initiatorSecret = KeychainStore.chapSecret(for: targetID, kind: .initiator) {
                        _ = try CHAP.Credentials.validated(
                            name: record.chapUser ?? "",
                            secret: initiatorSecret,
                            mutualName: mutualUser,
                            mutualSecret: secret
                        )
                    } else {
                        let placeholder = secret.hasPrefix("a")
                            ? String(repeating: "b", count: CHAP.Credentials.minimumSecretLength)
                            : String(repeating: "a", count: CHAP.Credentials.minimumSecretLength)
                        _ = try CHAP.Credentials.validated(
                            name: record.chapUser ?? "",
                            secret: placeholder,
                            mutualName: mutualUser,
                            mutualSecret: secret
                        )
                    }
                    return Self.storeSecret(secret, for: targetID, kind: .mutual, context: context)
                }
                box.value(storeError)
            } catch {
                box.value(XVolumeError.nsError(from: error, context: context))
            }
        }
    }

    public func deleteMutualCHAPSecret(targetID: String, reply: @escaping (Error?) -> Void) {
        let context = "Removing the mutual CHAP secret"
        if let denied = checkManagementAccess(requireAdmin: true, context: context) {
            reply(denied)
            return
        }
        let box = SendableBox(reply)
        Task {
            do {
                try await targets.withRecord(id: targetID) { _ in
                    try KeychainStore.deleteCHAPSecret(for: targetID, kind: .mutual)
                }
                box.value(nil)
            } catch {
                box.value(XVolumeError.nsError(from: error, context: context))
            }
        }
    }

    public func hasMutualCHAPSecret(targetID: String, reply: @escaping (Bool) -> Void) {
        guard role == .managementApp else { reply(false); return }
        let box = SendableBox(reply)
        Task {
            box.value(KeychainStore.chapSecret(for: targetID, kind: .mutual) != nil)
        }
    }

    // MARK: - Discovery and inspection

    public func discoverTargets(host: String, port: NSNumber, chapUser: String?,
                                chapSecret: String?, interfaceName: String?,
                                interfaceFallback: Bool,
                                reply: @escaping (Data?, Error?) -> Void) {
        if let denied = checkManagementAccess(requireAdmin: false, context: "Discovering targets at \(host)") {
            reply(nil, denied)
            return
        }
        let portVal = port.uint16Value
        let box = SendableBox(reply)
        Task {
            do {
                // Unlike login, this legitimately takes a secret from the
                // caller: discovery happens before a target is saved, so there
                // is no record to resolve against. Reject partial credentials
                // instead of silently downgrading to unauthenticated discovery.
                let chap: CHAP.Credentials? = try {
                    let hasUser = !(chapUser ?? "").isEmpty
                    let hasSecret = !(chapSecret ?? "").isEmpty
                    if !hasUser && !hasSecret { return nil }
                    return try CHAP.Credentials.validated(
                        name: chapUser ?? "",
                        secret: chapSecret ?? ""
                    )
                }()
                let found = try await core.discover(
                    host: host, port: portVal, chap: chap,
                    binding: InterfaceBinding.named(interfaceName, fallback: interfaceFallback))
                let info = found.map {
                    DiscoveredTargetInfo(targetIQN: $0.name, addresses: $0.addresses)
                }
                box.value(try JSONEncoder().encode(info), nil)
            } catch {
                box.value(nil, XVolumeError.nsError(from: error,
                                                  context: "Discovering targets at \(host)"))
            }
        }
    }

    public func discoverSubsystems(host: String, port: NSNumber, interfaceName: String?,
                                   interfaceFallback: Bool,
                                   reply: @escaping (Data?, Error?) -> Void) {
        if let denied = checkManagementAccess(requireAdmin: false, context: "Discovering NVMe subsystems at \(host)") {
            reply(nil, denied)
            return
        }
        let portVal = port.uint16Value
        let box = SendableBox(reply)
        Task {
            do {
                let found = try await core.discoverSubsystems(
                    host: host, port: portVal,
                    binding: InterfaceBinding.named(interfaceName, fallback: interfaceFallback))
                let info = found.map {
                    DiscoveredTargetInfo(targetIQN: $0.name, addresses: $0.addresses)
                }
                box.value(try JSONEncoder().encode(info), nil)
            } catch {
                box.value(nil, XVolumeError.nsError(from: error,
                                                  context: "Discovering NVMe subsystems at \(host)"))
            }
        }
    }

    public func listUnits(host: String, port: NSNumber, targetIQN: String,
                          chapUser: String?, chapSecret: String?,
                          interfaceName: String?, interfaceFallback: Bool,
                          reply: @escaping (Data?, Error?) -> Void) {
        if let denied = checkManagementAccess(requireAdmin: false, context: "Listing the units of \(targetIQN)") {
            reply(nil, denied)
            return
        }
        let portVal = port.uint16Value
        let box = SendableBox(reply)
        Task {
            var presented: XVolumeError.LoginIdentity?
            do {
                let chap = try await self.listingCredentials(
                    host: host, port: portVal, targetIQN: targetIQN,
                    chapUser: chapUser, chapSecret: chapSecret)
                presented = self.identity(targetIQN: targetIQN, chap: chap)
                let units = try await core.listUnits(
                    host: host, port: portVal, targetIQN: targetIQN, chap: chap,
                    binding: InterfaceBinding.named(interfaceName, fallback: interfaceFallback))
                box.value(try JSONEncoder().encode(units), nil)
            } catch {
                box.value(nil, XVolumeError.nsError(from: error,
                                                  context: "Listing the units of \(targetIQN)",
                                                  presentedAs: presented))
            }
        }
    }

    /// Which CHAP identity a unit listing presents. A secret typed into the
    /// sheet wins, validated as discovery validates one: the user is entering
    /// or changing it, and the sheet runs before Save. Otherwise the saved
    /// record for this name at this portal — whatever LUN it names, since the
    /// LUN is what the listing is for — lends its identity exactly as `login`
    /// resolves it, refusals included. Partial caller credentials fail closed
    /// instead of downgrading to unauthenticated.
    private func listingCredentials(host: String, port: UInt16, targetIQN: String,
                                    chapUser: String?, chapSecret: String?)
        async throws -> CHAP.Credentials? {
        let hasUser = !(chapUser ?? "").isEmpty
        let hasSecret = !(chapSecret ?? "").isEmpty
        if hasUser && hasSecret {
            return try CHAP.Credentials.validated(name: chapUser!, secret: chapSecret!)
        }
        if hasSecret && !hasUser {
            return try CHAP.Credentials.validated(name: "", secret: chapSecret!)
        }
        if let record = await targets.record(host: host, port: port, targetIQN: targetIQN) {
            if hasUser && record.chapUser != chapUser {
                return try CHAP.Credentials.validated(name: chapUser!, secret: "")
            }
            return try await credentials(host: host, port: port, targetIQN: targetIQN,
                                         lun: record.lun).chap
        }
        if hasUser {
            return try CHAP.Credentials.validated(name: chapUser!, secret: "")
        }
        return nil
    }

    public func reportLUNs(session: String, reply: @escaping (Data?, Error?) -> Void) {
        if let denied = checkManagementAccess(requireAdmin: false, context: "Listing LUNs") {
            reply(nil, denied)
            return
        }
        if let denied = checkOwned(session) { reply(nil, denied); return }
        let box = SendableBox(reply)
        Task {
            do { box.value(try JSONEncoder().encode(await core.reportLUNs(session)), nil) }
            catch { box.value(nil, XVolumeError.nsError(from: error, context: "Listing LUNs")) }
        }
    }

    public func testConnection(host: String, port: NSNumber, targetIQN: String,
                               lun: NSNumber,
                               reply: @escaping (Data?, Error?) -> Void) {
        if let denied = checkManagementAccess(requireAdmin: true, context: "Testing connection to \(targetIQN)") {
            reply(nil, denied)
            return
        }
        let portVal = port.uint16Value
        let lunVal = lun.uint64Value
        let box = SendableBox(reply)
        Task {
            var presented: XVolumeError.LoginIdentity?
            do {
                // Same credential resolution as login, deliberately: this is
                // the UI's "are these credentials right?" probe, and resolving
                // any differently would validate something the user never runs —
                // the interface pin included.
                let (record, chap) = try await self.credentials(
                    host: host, port: portVal,
                    targetIQN: targetIQN, lun: lunVal)
                presented = self.identity(targetIQN: targetIQN, chap: chap)
                // No flush policy: a probe lives milliseconds and stays
                // write-through rather than spinning up a flush timer.
                let handle = try await core.login(
                    host: host, port: portVal, targetIQN: targetIQN,
                    lun: lunVal, chap: chap,
                    protocolKind: record.effectiveProtocolKind,
                    binding: record.interfaceBinding)
                let encoded: Data
                do {
                    let (blockSize, blockCount) = try await core.capacity(handle)
                    let info = LUNInfo(lun: lunVal, blockSize: blockSize,
                                       blockCount: blockCount)
                    encoded = try JSONEncoder().encode(info)
                } catch {
                    // Always await logout before replying so no probe session
                    // remains open when the caller proceeds to attach.
                    try? await self.core.logout(handle)
                    throw error
                }
                try? await self.core.logout(handle)
                box.value(encoded, nil)
            } catch {
                box.value(nil, XVolumeError.nsError(from: error,
                                                  context: "Connecting to \(targetIQN)",
                                                  presentedAs: presented))
            }
        }
    }

    public func removeAllData(reply: @escaping (Error?) -> Void) {
        if let denied = checkManagementAccess(requireAdmin: true, context: "Removing saved data") {
            reply(denied)
            return
        }
        let box = SendableBox(reply)
        Task {
            // Secrets first: the list of what to delete lives in the file we
            // are about to remove — so the file stays while any secret does,
            // and running this again can finish the job.
            var refused: [String] = []
            for target in await targets.all() {
                do { try KeychainStore.deleteAllSecrets(for: target.id) }
                catch { refused.append("\(target.displayName): \(error.localizedDescription)") }
            }
            guard refused.isEmpty else {
                DaemonLog.error("removeAllData: kept the target list; the keychain refused "
                                + refused.joined(separator: "; "))
                box.value(XVolumeError.nsError(
                    from: KeychainStore.StoreFailure.notRemoved(refused),
                    context: "Removing saved passwords"))
                return
            }
            do {
                let directory = TargetStore.defaultURL.deletingLastPathComponent()
                if FileManager.default.fileExists(atPath: directory.path) {
                    try FileManager.default.removeItem(at: directory)
                }
                await targets.resetCache()
                DaemonLog.lifecycle("removeAllData: cleared \(directory.path)")
                box.value(nil)
            } catch {
                box.value(XVolumeError.nsError(from: error, context: "Removing saved data"))
            }
        }
    }

    public func listSessionsDetailed(reply: @escaping (Data?, Error?) -> Void) {
        if let denied = checkManagementAccess(requireAdmin: false, context: "Listing sessions") {
            reply(nil, denied)
            return
        }
        let box = SendableBox(reply)
        Task {
            do { box.value(try JSONEncoder().encode(await core.sessionDetails()), nil) }
            catch { box.value(nil, XVolumeError.nsError(from: error, context: "Listing sessions")) }
        }
    }

    public func listSessionLiveMetrics(reply: @escaping (Data?, Error?) -> Void) {
        let context = "Reading live session metrics"
        if let denied = checkManagementAccess(requireAdmin: false, context: context) {
            reply(nil, denied)
            return
        }
        let box = SendableBox(reply)
        Task {
            do {
                let sampledAt = DispatchTime.now().uptimeNanoseconds
                let liveSessions = await core.liveSessionMetrics(sampledAtUptimeNanos: sampledAt)
                let dk = await driverKit.liveMonitorState()
                let payload = SessionMonitorSnapshot(
                    sampledAtUptimeNanos: sampledAt,
                    sessions: liveSessions,
                    driverKitAttachment: dk.attachment,
                    driverKitStats: dk.stats,
                    driverKitSoftwareIOEnabled: dk.softwareIOEnabled
                )
                box.value(try JSONEncoder().encode(payload), nil)
            } catch {
                box.value(nil, XVolumeError.nsError(from: error, context: context))
            }
        }
    }

    // MARK: - Target configuration import

    public func previewTargetImport(_ data: Data, reply: @escaping (Data?, Error?) -> Void) {
        let context = "Previewing target import"
        if let denied = checkManagementAccess(requireAdmin: false, context: context) {
            reply(nil, denied)
            return
        }
        let destinationURL = targets.url
        let box = SendableBox(reply)
        Task {
            do {
                let report = try await TargetConfigImporter.importTargets(
                    from: data,
                    destinationURL: destinationURL,
                    destinationStore: targets,
                    dryRun: true
                )
                box.value(try JSONEncoder().encode(report), nil)
            } catch {
                box.value(nil, XVolumeError.nsError(from: error, context: context))
            }
        }
    }

    public func importTargets(_ data: Data, reply: @escaping (Data?, Error?) -> Void) {
        let context = "Importing targets"
        if let denied = checkManagementAccess(requireAdmin: true, context: context) {
            reply(nil, denied)
            return
        }
        let destinationURL = targets.url
        let box = SendableBox(reply)
        Task {
            do {
                let report = try await TargetConfigImporter.importTargets(
                    from: data,
                    destinationURL: destinationURL,
                    destinationStore: targets,
                    dryRun: false
                )
                DaemonLog.lifecycle(
                    "importTargets: imported=\(report.importedCount) skipped=\(report.skippedCount) needsCredentials=\(report.targetsNeedingCredentials.count)"
                )
                box.value(try JSONEncoder().encode(report), nil)
            } catch {
                box.value(nil, XVolumeError.nsError(from: error, context: context))
            }
        }
    }

    // MARK: - DriverKit virtual SCSI HBA management

    public func driverKitStatus(reply: @escaping (Data?, Error?) -> Void) {
        let context = "Checking DriverKit status"
        if let denied = checkManagementAccess(requireAdmin: false, context: context) {
            reply(nil, denied)
            return
        }
        let box = SendableBox(reply)
        Task {
            do {
                let status = await driverKit.status()
                box.value(try JSONEncoder().encode(status), nil)
            } catch {
                box.value(nil, XVolumeError.nsError(from: error, context: context))
            }
        }
    }

    public func listDriverKitAttachments(reply: @escaping (Data?, Error?) -> Void) {
        let context = "Listing DriverKit attachments"
        if let denied = checkManagementAccess(requireAdmin: false, context: context) {
            reply(nil, denied)
            return
        }
        let box = SendableBox(reply)
        Task {
            do {
                let attachments = await driverKit.listAttachments()
                box.value(try JSONEncoder().encode(attachments), nil)
            } catch {
                box.value(nil, XVolumeError.nsError(from: error, context: context))
            }
        }
    }

    public func attachDriverKit(targetID: String, reply: @escaping (Data?, Error?) -> Void) {
        let context = "Attaching volume via DriverKit"
        if let denied = checkManagementAccess(requireAdmin: true, context: context) {
            reply(nil, denied)
            return
        }
        let box = SendableBox(reply)
        Task {
            do {
                let allTargets = await targets.all()
                guard let matched = allTargets.first(where: { $0.id == targetID }) else {
                    throw DriverKitSessionError.targetNotFound(targetID)
                }
                let (record, chap) = try await self.credentials(
                    host: matched.host,
                    port: matched.port,
                    targetIQN: matched.targetIQN,
                    lun: matched.lun
                )
                let attached = try await driverKit.attach(target: record, chap: chap)
                box.value(try JSONEncoder().encode(attached), nil)
            } catch let dkError as DriverKitSessionError {
                box.value(nil, dkError.toNSError())
            } catch {
                box.value(nil, XVolumeError.nsError(from: error, context: context))
            }
        }
    }

    public func detachDriverKit(targetID: String, force: Bool, reply: @escaping (Error?) -> Void) {
        let context = "Detaching DriverKit volume"
        if let denied = checkManagementAccess(requireAdmin: true, context: context) {
            reply(denied)
            return
        }
        let box = SendableBox(reply)
        Task {
            do {
                try await driverKit.detach(targetID: targetID, force: force)
                box.value(nil)
            } catch let dkError as DriverKitSessionError {
                box.value(dkError.toNSError())
            } catch {
                box.value(XVolumeError.nsError(from: error, context: context))
            }
        }
    }
}

/// XPC listener delegate that hands each connection an XVolumeXPCService sharing
/// one daemon-wide `TargetStore` actor, one `DriverKitSessionManager`, and
/// least-privilege protocol surface.
public final class XVolumeListenerDelegate: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let core: DaemonCore
    private let targets: TargetStore
    private let driverKit: DriverKitSessionManager

    public init(
        core: DaemonCore,
        targets: TargetStore = TargetStore(),
        driverKit: DriverKitSessionManager? = nil
    ) {
        self.core = core
        self.targets = targets
        self.driverKit = driverKit ?? DriverKitSessionManager(core: core)
    }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // Before resume() and before anything is exported: once resumed the
        // peer can start calling, so a later check is a race it can win.
        guard let auth = ClientAuthorization.authorizeWithRole(connection) else { return false }

        let iface: NSXPCInterface
        switch auth.role {
        case .managementApp:
            iface = NSXPCInterface(with: XVolumeDaemonProtocol.self)
        case .fskitExtension:
            iface = NSXPCInterface(with: XVolumeBackendIOProtocol.self)
        }
        let service = XVolumeXPCService(
            core: core,
            targets: targets,
            driverKit: driverKit,
            role: auth.role,
            isAdminPeer: auth.isAdminPeer
        )
        connection.exportedInterface = iface
        connection.exportedObject = service
        // A dead peer surfaces here as invalidation; release its sessions so a
        // crashed client does not leak one. The service never holds the
        // connection, so this strong capture makes no cycle. Set before
        // resume(), so a connection that dies during setup is still cleaned.
        connection.invalidationHandler = { service.connectionInvalidated() }
        connection.resume()
        return true
    }
}
#endif
