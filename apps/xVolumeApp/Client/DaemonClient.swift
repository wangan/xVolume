//
//  DaemonClient.swift
//  async/await over the daemon's XPC surface.
//
//  Deliberately async rather than the blocking `DispatchSemaphore` wrapper the
//  FSKit extension uses (xVolumeFSExtension.swift / LUNStore.swift). That wrapper exists
//  because FSKit calls the extension on a thread it must not suspend; doing the
//  same here would block the main thread on a call that can take a 30-second
//  task timeout, which is a beachball at exactly the moment the user is
//  wondering why their storage is slow.
//
//  Every call opens its own connection. A cached one that has gone stale answers
//  liveness questions wrongly and in the direction that looks like success, and
//  these calls are infrequent enough that the setup cost does not matter.
//

import Foundation
import os
import XVolumeCore

extension DaemonConnection {

    // MARK: - Configured targets

    static func listTargets() async throws -> [TargetRecord] {
        try await decode([TargetRecord].self) { proxy, finish in
            proxy.listTargets { data, error in finish(data, error) }
        }
    }

    /// Returns the record as stored. The id can differ from the one sent — see
    /// the protocol note — so anything keyed by it must use the result.
    @discardableResult
    static func saveTarget(_ record: TargetRecord) async throws -> TargetRecord {
        let encoded = try JSONEncoder().encode(record)
        return try await decode(TargetRecord.self) { proxy, finish in
            proxy.saveTarget(encoded) { data, error in finish(data, error) }
        }
    }

    static func deleteTarget(id: String) async throws {
        try await call { proxy, finish in
            proxy.deleteTarget(id: id) { error in
                finish(error.map { .failure($0) } ?? .success(()))
            }
        }
    }

    // MARK: - Credentials
    //
    // One-way by design: there is no `getCHAPSecret`. The GUI can ask whether a
    // secret exists so it can say "saved", and can replace it, but cannot read
    // it back — so a client compromised later cannot recover what an earlier
    // trusted one stored.

    static func setCHAPSecret(targetID: String, secret: String) async throws {
        try await call { proxy, finish in
            proxy.setCHAPSecret(targetID: targetID, secret: secret) { error in
                finish(error.map { .failure($0) } ?? .success(()))
            }
        }
    }

    static func deleteCHAPSecret(targetID: String) async throws {
        try await call { proxy, finish in
            proxy.deleteCHAPSecret(targetID: targetID) { error in
                finish(error.map { .failure($0) } ?? .success(()))
            }
        }
    }

    static func hasCHAPSecret(targetID: String) async throws -> Bool {
        try await call { proxy, finish in
            proxy.hasCHAPSecret(targetID: targetID) { finish(.success($0)) }
        }
    }

    static func setMutualCHAPSecret(targetID: String, secret: String) async throws {
        try await call { proxy, finish in
            proxy.setMutualCHAPSecret(targetID: targetID, secret: secret) { error in
                finish(error.map { .failure($0) } ?? .success(()))
            }
        }
    }

    static func deleteMutualCHAPSecret(targetID: String) async throws {
        try await call { proxy, finish in
            proxy.deleteMutualCHAPSecret(targetID: targetID) { error in
                finish(error.map { .failure($0) } ?? .success(()))
            }
        }
    }

    static func hasMutualCHAPSecret(targetID: String) async throws -> Bool {
        try await call { proxy, finish in
            proxy.hasMutualCHAPSecret(targetID: targetID) { finish(.success($0)) }
        }
    }

    // MARK: - Discovery and sessions

    static func discoverTargets(host: String, port: UInt16,
                                chapUser: String?, chapSecret: String?,
                                interface: InterfaceBinding? = nil)
        async throws -> [DiscoveredTargetInfo] {
        try await decode([DiscoveredTargetInfo].self) { proxy, finish in
            proxy.discoverTargets(host: host, port: NSNumber(value: port),
                                  chapUser: chapUser, chapSecret: chapSecret,
                                  interfaceName: interface?.name,
                                  interfaceFallback: interface?.fallback ?? false) { data, error in
                finish(data, error)
            }
        }
    }

    /// NVMe/TCP discovery: the subsystems a portal's discovery log page lists,
    /// with `targetIQN` carrying each subsystem NQN. No credentials: NVMe-oF
    /// discovery has none, and access is decided per subsystem by host NQN.
    static func discoverSubsystems(host: String, port: UInt16,
                                   interface: InterfaceBinding? = nil)
        async throws -> [DiscoveredTargetInfo] {
        try await decode([DiscoveredTargetInfo].self) { proxy, finish in
            proxy.discoverSubsystems(host: host, port: NSNumber(value: port),
                                     interfaceName: interface?.name,
                                     interfaceFallback: interface?.fallback ?? false) { data, error in
                finish(data, error)
            }
        }
    }

    /// Check reachability and credentials without holding a session. See the
    /// protocol note — this exists because handles are connection-scoped and
    /// this client opens a connection per call.
    /// No credential parameter: the daemon resolves the portal against its own
    /// saved targets and uses that record's CHAP identity. Passing one was the
    /// bug — it let a caller pick which stored secret got spent, and where.
    static func testConnection(host: String, port: UInt16, targetIQN: String,
                               lun: UInt64) async throws -> LUNInfo {
        try await decode(LUNInfo.self) { proxy, finish in
            proxy.testConnection(host: host, port: NSNumber(value: port),
                                 targetIQN: targetIQN,
                                 lun: NSNumber(value: lun)) { data, error in finish(data, error) }
        }
    }

    /// The LUNs (or namespaces) behind a target, with sizes, from a session
    /// the daemon opens and closes itself. Credentials as for discovery:
    /// typed ones when given, otherwise the saved record's.
    static func listUnits(host: String, port: UInt16, targetIQN: String,
                          chapUser: String?, chapSecret: String?,
                          interface: InterfaceBinding? = nil) async throws -> [LUNInfo] {
        try await decode([LUNInfo].self) { proxy, finish in
            proxy.listUnits(host: host, port: NSNumber(value: port), targetIQN: targetIQN,
                            chapUser: chapUser, chapSecret: chapSecret,
                            interfaceName: interface?.name,
                            interfaceFallback: interface?.fallback ?? false) { data, error in
                finish(data, error)
            }
        }
    }

    static func sessions() async throws -> [SessionInfo] {
        try await decode([SessionInfo].self) { proxy, finish in
            proxy.listSessionsDetailed { data, error in finish(data, error) }
        }
    }

    static func sessionLiveMetrics() async throws -> SessionMonitorSnapshot {
        try await decode(SessionMonitorSnapshot.self, timeout: .seconds(4)) { proxy, finish in
            guard let invoke = proxy.listSessionLiveMetrics else {
                finish(nil, Unreachable(reason: "The running xVolume background service does not support lightweight live session metrics yet."))
                return
            }
            invoke { data, error in finish(data, error) }
        }
    }

    // MARK: - Target configuration import

    static func previewTargetImport(data: Data) async throws -> TargetImportReport {
        try await decode(TargetImportReport.self) { proxy, finish in
            guard let invoke = proxy.previewTargetImport else {
                finish(nil, Unreachable(reason: "The running xVolume background service is an older build that does not support target configuration import yet. Reinstall the background service in Setup."))
                return
            }
            invoke(data) { response, error in finish(response, error) }
        }
    }

    static func importTargets(data: Data) async throws -> TargetImportReport {
        try await decode(TargetImportReport.self) { proxy, finish in
            guard let invoke = proxy.importTargets else {
                finish(nil, Unreachable(reason: "The running xVolume background service is an older build that does not support target configuration import yet. Reinstall the background service in Setup."))
                return
            }
            invoke(data) { response, error in finish(response, error) }
        }
    }

    // MARK: - DriverKit virtual SCSI HBA

    static func driverKitStatus() async throws -> DriverKitStatus {
        try await decode(DriverKitStatus.self) { proxy, finish in
            guard let invoke = proxy.driverKitStatus else {
                finish(nil, Unreachable(reason: "The running xVolume background service is an older build without DriverKit management support. Reinstall the background service in Setup."))
                return
            }
            invoke { data, error in finish(data, error) }
        }
    }

    static func listDriverKitAttachments() async throws -> [DriverKitAttachmentInfo] {
        try await decode([DriverKitAttachmentInfo].self) { proxy, finish in
            guard let invoke = proxy.listDriverKitAttachments else {
                finish(nil, Unreachable(reason: "The running xVolume background service is an older build without DriverKit management support."))
                return
            }
            invoke { data, error in finish(data, error) }
        }
    }

    static func attachDriverKit(targetID: String) async throws -> DriverKitAttachmentInfo {
        try await decode(DriverKitAttachmentInfo.self, timeout: .seconds(45)) { proxy, finish in
            guard let invoke = proxy.attachDriverKit else {
                finish(nil, Unreachable(reason: "The running xVolume background service is an older build without DriverKit attach support. Reinstall the background service in Setup."))
                return
            }
            invoke(targetID) { data, error in finish(data, error) }
        }
    }

    static func detachDriverKit(targetID: String, force: Bool) async throws {
        let _: Void = try await call(timeout: .seconds(120)) { proxy, finish in
            guard let invoke = proxy.detachDriverKit else {
                finish(.failure(Unreachable(reason: "The running xVolume background service is an older build without DriverKit detach support.")))
                return
            }
            invoke(targetID, force) { error in
                finish(error.map { .failure($0) } ?? .success(()))
            }
        }
    }

    // MARK: - Plumbing

    /// Shared shape for every call that replies with JSON in `Data`.
    ///
    /// The three failure modes — an error, a nil payload, and a payload that
    /// will not decode — are all real across a version skew between the app and
    /// the daemon, and each needs to be distinguishable in a bug report rather
    /// than collapsed into "something went wrong".
    private static func decode<T: Decodable & Sendable>(
        _ type: T.Type,
        timeout: Duration = .seconds(10),
        _ body: @escaping @Sendable (XVolumeDaemonProtocol,
                                     @escaping @Sendable (Data?, Error?) -> Void) -> Void
    ) async throws -> T {
        let data: Data = try await call(timeout: timeout) { proxy, finish in
            body(proxy) { data, error in
                if let error { finish(.failure(error)) }
                else if let data { finish(.success(data)) }
                else { finish(.failure(Unreachable(reason: "the daemon replied with nothing"))) }
            }
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw Unreachable(reason:
                "the daemon sent a reply this version cannot read (\(error)). "
                + "This usually means the app and the background service are "
                + "different versions; the Setup screen can reinstall it.")
        }
    }
}

/// Persistent, view-scoped read-only XPC channel for live session monitoring.
///
/// Reuses one authenticated `NSXPCConnection` across polling ticks while
/// `SessionsView` is visible and active so `xvold` does NOT re-run
/// `SecCodeCheckValidity` and OpenDirectory admin lookups every 1–2 seconds.
/// Automatically reconnects on interruption and tears down immediately via
/// `close()` when monitoring pauses, hides, or enters the background.
final class DaemonLiveMonitorChannel: @unchecked Sendable {
    private final class ConnectionRef: @unchecked Sendable {
        let raw: NSXPCConnection
        init(_ raw: NSXPCConnection) { self.raw = raw }
    }

    private struct BoxState: Sendable {
        var connection: ConnectionRef?
    }

    private let lock = OSAllocatedUnfairLock(initialState: BoxState())

    deinit {
        close()
    }

    func close() {
        let existing: ConnectionRef? = lock.withLock { s in
            let conn = s.connection
            s.connection = nil
            return conn
        }
        existing?.raw.invalidate()
    }

    private func resetConnectionIfMatching(_ target: ConnectionRef) {
        let toInvalidate: ConnectionRef? = lock.withLock { s in
            guard s.connection === target else { return nil }
            s.connection = nil
            return target
        }
        toInvalidate?.raw.invalidate()
    }

    private func acquireConnection() -> ConnectionRef {
        lock.withLock { s in
            if let existing = s.connection {
                return existing
            }
            let conn = NSXPCConnection(
                machServiceName: xVolumeDaemonServiceName,
                options: .privileged
            )
            conn.remoteObjectInterface = NSXPCInterface(with: XVolumeDaemonProtocol.self)
            let ref = ConnectionRef(conn)
            conn.invalidationHandler = { [weak self, weak ref] in
                guard let self, let ref else { return }
                self.lock.withLock { state in
                    if state.connection === ref { state.connection = nil }
                }
            }
            conn.interruptionHandler = { [weak self, weak ref] in
                guard let self, let ref else { return }
                self.resetConnectionIfMatching(ref)
            }
            conn.resume()
            s.connection = ref
            return ref
        }
    }

    func fetchLiveMetrics(timeout: Duration = .seconds(4)) async throws -> SessionMonitorSnapshot {
        do {
            return try await fetchOnce(timeout: timeout)
        } catch {
            let ns = error as NSError
            let isTransportDrop = (ns.domain == NSCocoaErrorDomain && (ns.code == 4097 || ns.code == 4099))
            guard isTransportDrop else { throw error }
            close()
            return try await fetchOnce(timeout: timeout)
        }
    }

    private func fetchOnce(timeout: Duration) async throws -> SessionMonitorSnapshot {
        let connectionRef = acquireConnection()

        final class ReplyGate: @unchecked Sendable {
            private struct State {
                var continuation: CheckedContinuation<Data, any Error>?
                var settled: Result<Data, any Error>?
            }
            private let lock = OSAllocatedUnfairLock(initialState: State())

            func install(_ cont: CheckedContinuation<Data, any Error>) {
                let immediate: Result<Data, any Error>? = lock.withLock { s in
                    if let done = s.settled { return done }
                    s.continuation = cont
                    return nil
                }
                if let immediate {
                    cont.resume(with: immediate)
                }
            }

            func finish(_ result: Result<Data, any Error>) {
                let cont: CheckedContinuation<Data, any Error>? = lock.withLock { s in
                    guard s.settled == nil else { return nil }
                    s.settled = result
                    let taken = s.continuation
                    s.continuation = nil
                    return taken
                }
                cont?.resume(with: result)
            }
        }

        let gate = ReplyGate()
        let timeoutTask = Task {
            guard (try? await Task.sleep(for: timeout)) != nil else { return }
            let secs = max(0.1, Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18)
            gate.finish(.failure(DaemonConnection.Unreachable(
                reason: String(format: "the daemon did not answer within %.1f s", secs)
            )))
        }
        defer { timeoutTask.cancel() }

        let data: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.install(continuation)
                guard let proxy = connectionRef.raw.remoteObjectProxyWithErrorHandler({ [weak self, weak connectionRef] error in
                    if let self, let connectionRef {
                        self.resetConnectionIfMatching(connectionRef)
                    }
                    gate.finish(.failure(error))
                }) as? XVolumeDaemonProtocol else {
                    resetConnectionIfMatching(connectionRef)
                    gate.finish(.failure(DaemonConnection.Unreachable(
                        reason: "the daemon does not implement the protocol"
                    )))
                    return
                }
                guard let invoke = proxy.listSessionLiveMetrics else {
                    gate.finish(.failure(DaemonConnection.Unreachable(
                        reason: "The running xVolume background service does not support lightweight live session metrics yet."
                    )))
                    return
                }
                invoke { data, error in
                    if let error {
                        gate.finish(.failure(error))
                    } else if let data {
                        gate.finish(.success(data))
                    } else {
                        gate.finish(.failure(DaemonConnection.Unreachable(
                            reason: "the daemon replied with nothing"
                        )))
                    }
                }
            }
        } onCancel: {
            gate.finish(.failure(CancellationError()))
        }

        return try JSONDecoder().decode(SessionMonitorSnapshot.self, from: data)
    }
}
