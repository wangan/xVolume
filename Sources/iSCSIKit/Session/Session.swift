import Foundation
import os
import XVolumeCore

/// One iSCSI session: owns the current connection, recovers it on failure
/// (ERL0: drop everything, re-login, resubmit), and runs NOP keepalive.
public actor ISCSISession {
    public typealias TransportFactory = @Sendable () async throws -> any ConnectionTransport
    /// How to reach a portal a login redirect names. nil: redirects are not
    /// followed and surface as `ConnectionError.redirected`.
    public typealias RedirectTransportFactory = @Sendable (TargetPortal) async throws -> any ConnectionTransport

    private let makeTransport: TransportFactory
    private let makeRedirectTransport: RedirectTransportFactory?
    /// Where logins start when a permanent redirect moved the target (§11.13.5);
    /// nil is the configured portal. A temporary redirect never lands here:
    /// EqualLogic picks the member port per login, so the next login must ask
    /// the group address again.
    private var movedTo: TargetPortal?
    private var loginConfig: LoginConfig
    private let policy: SessionPolicy

    private var connection: ISCSIConnection?
    private var loginResult: LoginResult?
    private var keepaliveTask: Task<Void, Never>?
    private var activateTask: Task<LoginResult, any Error>?
    private var activateTaskID: UInt64 = 0
    private var recoveryTask: Task<Void, any Error>?
    private var recoveryTaskID: UInt64 = 0
    private var loggedOut = false
    /// Latched when recovery gives up: the session is dead until an explicit
    /// `activate()`. Without it every later task re-ran the whole recovery
    /// budget (5 attempts × the connect timeout), so a caller behind a dead
    /// target waited a full cycle only to fail — and the periodic flush tick
    /// re-triggered it forever. The log already promises "every I/O on this
    /// session will now fail"; this makes that true and immediate.
    private var recoveryFailed: SessionError?
    /// DefaultTime2Wait from the most recent login, kept past the connection
    /// teardown so recovery can honor it (§7.5).
    private var lastTime2Wait: UInt32 = 0
    /// Diagnostics for tests and status reporting.
    public private(set) var recoveryCount = 0
    /// Monotonically increasing generation counter, incremented each time a
    /// new connection is established so late completions from a superseded
    /// connection can be isolated and rejected.
    public private(set) var connectionGeneration: UInt64 = 0
    /// Lock-protected mirror of active connection state so hot-path `execute`
    /// calls and telemetry/scheduler generation checks run without hopping onto
    /// `ISCSISession`'s actor executor on every I/O.
    private struct ActiveState: Sendable {
        var connection: ISCSIConnection? = nil
        var generation: UInt64 = 0
        var loggedOut: Bool = false
        var recoveryFailed: SessionError? = nil
    }
    private let activeState = OSAllocatedUnfairLock<ActiveState>(initialState: ActiveState())
    public nonisolated var connectionGenerationSnapshot: UInt64 {
        activeState.withLock { $0.generation }
    }

    @inline(__always)
    private func syncActiveState() {
        let snapshot = ActiveState(
            connection: connection,
            generation: connectionGeneration,
            loggedOut: loggedOut,
            recoveryFailed: recoveryFailed
        )
        activeState.withLock { $0 = snapshot }
    }
    /// Count of late task completions rejected because the session had already
    /// transitioned to a newer connection generation.
    public private(set) var staleCompletionCount: UInt64 = 0

    /// Shared deadline watchdog for per-command `execute(_:)` timeouts, eliminating
    /// two unstructured `Task` allocations and a `Task.sleep(30s)` timer per iSCSI command.
    private let deadlineWatchdog = SharedDeadlineWatchdog()

    /// Called for each `SessionEvent`. Set by the daemon to route them into the
    /// unified log; nil everywhere else, so tests and the CLI pay nothing.
    private var onEvent: (@Sendable (SessionEvent) -> Void)?

    deinit {
        deadlineWatchdog.shutdown()
    }

    public func setEventHandler(_ handler: @escaping @Sendable (SessionEvent) -> Void) {
        onEvent = handler
    }

    public func clearEventHandler() {
        onEvent = nil
    }

    public init(
        login: LoginConfig,
        policy: SessionPolicy = SessionPolicy(),
        transportFactory: @escaping TransportFactory,
        redirectTransportFactory: RedirectTransportFactory? = nil
    ) {
        self.loginConfig = login
        self.policy = policy
        self.makeTransport = transportFactory
        self.makeRedirectTransport = redirectTransportFactory
    }

    // MARK: - Lifecycle

    /// Log in (initial activation). Coalesces concurrent callers so only one
    /// transport/login handshake is created at a time.
    @discardableResult
    public func activate() async throws -> LoginResult {
        recoveryFailed = nil
        syncActiveState()
        if let existing = activateTask {
            return try await existing.value
        }
        if connection != nil, let result = loginResult { return result }
        loggedOut = false
        syncActiveState()
        activateTaskID &+= 1
        let myID = activateTaskID
        let task = Task {
            try await self.establish()
        }
        activateTask = task
        defer {
            if activateTaskID == myID { activateTask = nil }
        }
        return try await task.value
    }

    public func logout() async throws {
        loggedOut = true
        onEvent = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        recoveryTaskID &+= 1
        activateTask?.cancel()
        activateTask = nil
        activateTaskID &+= 1
        keepaliveTask?.cancel()
        keepaliveTask = nil
        let existingConnection = connection
        self.connection = nil
        self.loginResult = nil
        syncActiveState()
        guard let connection = existingConnection else { return }
        // Bounded (`SessionPolicy.logoutTimeout`), and closed either way.
        _ = try? await withDeadline(policy.logoutTimeout, onTimeout: { await connection.close() }) {
            try await connection.logout(reason: .closeSession)
        }
        await connection.close()
    }

    public var parameters: OperationalParameters? {
        get async { loginResult?.parameters }
    }

    // MARK: - SCSI task execution

    /// Executes one SCSI task against `connection` guarded by the session's
    /// shared deadline watchdog (zero per-command `Task` / `Task.sleep` allocations).
    /// On expiry, closes `connection` (which immediately unblocks `connection.execute`)
    /// and throws `DeadlineError.timedOut`.
    private nonisolated static func executeWithTaskDeadline(
        on connection: ISCSIConnection,
        task: SCSITask,
        timeout: Duration?,
        watchdog: SharedDeadlineWatchdog
    ) async throws -> SCSITaskResult {
        guard let timeout else {
            return try await connection.execute(task)
        }
        let race = OSAllocatedUnfairLock<(finished: Bool, timedOut: Bool)>(
            initialState: (finished: false, timedOut: false)
        )
        let wdID = watchdog.register(timeout: timeout) {
            let shouldClose = race.withLock { s -> Bool in
                guard !s.finished && !s.timedOut else { return false }
                s.timedOut = true
                return true
            }
            if shouldClose {
                Task { await connection.close() }
            }
        }
        defer {
            race.withLock { $0.finished = true }
            watchdog.unregister(wdID)
        }
        do {
            return try await connection.execute(task)
        } catch {
            if race.withLock({ $0.timedOut }) {
                await connection.close()
                throw DeadlineError.timedOut
            }
            throw error
        }
    }

    private func recordStaleCompletion() {
        staleCompletionCount &+= 1
    }

    private func ensureActiveWithGeneration() async throws -> (ISCSIConnection, UInt64) {
        let conn = try await ensureActive()
        return (conn, connectionGeneration)
    }

    /// Execute a task. Read-only / non-mutating commands transparently recover
    /// the session and retry on connection loss or timeout (bounded by policy).
    /// Mutating commands (WRITE, FLUSH, UNMAP, and any unknown opcode) are
    /// never automatically replayed after dispatch: the session recovers for
    /// subsequent requests and throws `SessionError.uncertainWriteOutcome`.
    ///
    /// Runs `nonisolated` on the steady-state happy path using the lock-protected
    /// `activeState` mirror so each I/O avoids hopping onto and off `ISCSISession`'s
    /// actor executor before/after `ISCSIConnection.execute`.
    public nonisolated func execute(_ task: SCSITask) async throws -> SCSITaskResult {
        let canRetryAfterDispatch = task.isSafeToRetryAfterDispatch
        var attempt = 0
        while true {
            let snap = activeState.withLock { $0 }
            let connection: ISCSIConnection
            let attemptGeneration: UInt64
            if !snap.loggedOut, snap.recoveryFailed == nil, let activeConn = snap.connection {
                connection = activeConn
                attemptGeneration = snap.generation
            } else {
                (connection, attemptGeneration) = try await ensureActiveWithGeneration()
            }
            do {
                let result = try await Self.executeWithTaskDeadline(
                    on: connection,
                    task: task,
                    timeout: policy.taskTimeout,
                    watchdog: deadlineWatchdog
                )
                let currentGeneration = activeState.withLock { $0.generation }
                guard currentGeneration == attemptGeneration else {
                    await recordStaleCompletion()
                    throw IOSchedulerError.staleConnectionGeneration(
                        expected: attemptGeneration,
                        actual: currentGeneration
                    )
                }
                return result
            } catch let error as ConnectionError {
                try Task.checkCancellation()
                if case .taskRejected = error {
                    throw error
                }
                if case .protocolError = error, policy.taskRetries == 0 {
                    throw error
                }
                let isLoggedOut = activeState.withLock { $0.loggedOut }
                guard canRetryAfterDispatch else {
                    if !isLoggedOut, policy.taskRetries > 0 {
                        try? await recover(after: error, failedGeneration: attemptGeneration)
                    } else {
                        await dropConnection(ifGeneration: attemptGeneration)
                    }
                    throw SessionError.uncertainWriteOutcome(
                        opcode: task.opcode,
                        reason: "connection lost before completion delivery (\(error)); mutating command not replayed"
                    )
                }
                guard !isLoggedOut, attempt < policy.taskRetries else { throw error }
                attempt += 1
                // The connection died (or the target killed it). Recover and
                // resubmit — safe only for read-only / non-mutating commands.
                try await recover(after: error, failedGeneration: attemptGeneration)
            } catch is DeadlineError {
                try Task.checkCancellation()
                let isLoggedOut = activeState.withLock { $0.loggedOut }
                guard canRetryAfterDispatch else {
                    if !isLoggedOut, policy.taskRetries > 0 {
                        try? await recover(after: nil, failedGeneration: attemptGeneration)
                    } else {
                        await dropConnection(ifGeneration: attemptGeneration)
                    }
                    throw SessionError.uncertainWriteOutcome(
                        opcode: task.opcode,
                        reason: "command timed out before completion delivery; mutating command not replayed"
                    )
                }
                // The deadline aborted the task at the target. Re-login rather
                // than resubmit on the same connection; when retries run out,
                // drop the connection so the next caller starts fresh instead
                // of queueing behind the wedge.
                guard !isLoggedOut, attempt < policy.taskRetries else {
                    await dropConnection(ifGeneration: attemptGeneration)
                    throw SessionError.taskTimedOut
                }
                attempt += 1
                try await recover(after: nil, failedGeneration: attemptGeneration)
            }
        }
    }

    /// Execute and require GOOD status, else throw with sense attached.
    public nonisolated func executeChecked(_ task: SCSITask) async throws -> SCSITaskResult {
        let result = try await execute(task)
        guard result.isGood else {
            throw SessionError.commandFailed(
                summary: String(format: "SCSI status 0x%02X", result.status),
                detail: result.sense.flatMap(SenseData.init)?.description
            )
        }
        return result
    }

    public func taskManagement(
        _ function: TMFRequestPDU.Function,
        lun: UInt64,
        referencedTaskTag: UInt32 = 0xFFFF_FFFF
    ) async throws -> TMFResponsePDU.Response {
        let connection = try await ensureActive()
        let attemptGeneration = connectionGeneration
        do {
            return try await withDeadline(
                policy.taskTimeout,
                onTimeout: { await self.dropConnection(ifGeneration: attemptGeneration) }
            ) {
                try await connection.taskManagement(
                    function, lun: lun, referencedTaskTag: referencedTaskTag
                )
            }
        } catch is DeadlineError {
            throw SessionError.taskTimedOut
        }
    }

    public func ping() async throws {
        let connection = try await ensureActive()
        let attemptGeneration = connectionGeneration
        try await withDeadline(
            policy.nopTimeout,
            onTimeout: { await self.dropConnection(ifGeneration: attemptGeneration) }
        ) {
            try await connection.ping()
        }
    }

    // MARK: - Recovery

    private func ensureActive() async throws -> ISCSIConnection {
        if loggedOut { throw SessionError.loggedOut }
        if let recoveryFailed { throw recoveryFailed }
        if let connection { return connection }
        let missingGeneration = connectionGeneration
        try await recover(after: nil, failedGeneration: missingGeneration)
        if loggedOut { throw SessionError.loggedOut }
        guard let connection else { throw SessionError.notActive }
        return connection
    }

    @discardableResult
    private func establish() async throws -> LoginResult {
        if loggedOut { throw SessionError.loggedOut }
        let home = makeTransport
        let redirect = makeRedirectTransport
        let outcome = try await RedirectingLogin.login(
            loginConfig, startingAt: movedTo, followRedirects: redirect != nil,
            loginTimeout: policy.loginTimeout
        ) { portal in
            if let portal, let redirect { return try await redirect(portal) }
            return try await home()
        }
        // `logout()` or cancellation may have run while `RedirectingLogin.login`
        // was suspended on the network; close immediately rather than installing
        // a zombie connection after logout.
        if loggedOut {
            await outcome.connection.close()
            throw SessionError.loggedOut
        }
        if Task.isCancelled {
            await outcome.connection.close()
            throw CancellationError()
        }
        if let moved = outcome.movedPermanentlyTo { movedTo = moved }
        let conn = outcome.connection
        connection = conn
        loginResult = outcome.result
        connectionGeneration &+= 1
        syncActiveState()
        lastTime2Wait = outcome.result.parameters.defaultTime2Wait
        startKeepalive(for: conn)
        watchForClose(of: conn)
        return outcome.result
    }

    /// Tear the connection down without re-logging in. The next call to
    /// `ensureActive` builds a fresh session, so a wedge is not inherited by
    /// whoever comes next. When `expectedGeneration` is supplied, a newer
    /// already-recovered connection is never torn down by a stale caller.
    private func dropConnection(ifGeneration expectedGeneration: UInt64? = nil) async {
        if let expected = expectedGeneration, connectionGeneration != expected { return }
        guard let old = connection else { return }
        connection = nil
        loginResult = nil
        syncActiveState()
        keepaliveTask?.cancel()
        keepaliveTask = nil
        await old.close()
    }

    /// The teardown half of recovery. Extracted so it can run *inside* the
    /// recovery task rather than ahead of it — see the note in `recover`.
    private func tearDownForRecovery(ifGeneration expectedGeneration: UInt64) async {
        guard connectionGeneration == expectedGeneration else { return }
        if let old = connection {
            connection = nil
            loginResult = nil
            syncActiveState()
            await old.close()
        }
        keepaliveTask?.cancel()
        keepaliveTask = nil
    }

    /// ERL0 session recovery: tear down, back off, re-login. Coalesces
    /// concurrent callers onto a single recovery task and ignores stale-generation
    /// requests after a newer healthy connection has already been established.
    private func recover(after error: ConnectionError?, failedGeneration: UInt64) async throws {
        if loggedOut { throw SessionError.loggedOut }
        if let recoveryFailed { throw recoveryFailed }
        if let existing = recoveryTask {
            try await existing.value
            return
        }
        // If another caller already recovered past `failedGeneration` and a live
        // connection is active, do NOT tear down the healthy new connection.
        if failedGeneration != connectionGeneration, connection != nil {
            return
        }
        // `recoveryTask` MUST be assigned before the first suspension point.
        // Actor isolation does not span an `await`: with the teardown out here,
        // a second caller reaching the guard while this one was inside
        // `old.close()` also saw nil, and both re-logged-in. Everything that
        // suspends therefore lives inside the task, which is published
        // synchronously below. The NVMe twin had the same hole and was
        // observed taking it in production — see docs/resilience.md.
        let time2Wait = lastTime2Wait
        recoveryTaskID &+= 1
        let myID = recoveryTaskID
        let task = Task { [policy] in
            if self.loggedOut { throw SessionError.loggedOut }
            self.onEvent?(.connectionLost(reason: error.map { "\($0)" } ?? "no active connection"))
            await self.tearDownForRecovery(ifGeneration: failedGeneration)

            var lastError = error.map { "\($0)" } ?? "initial"
            for attempt in 0 ..< policy.maxRecoveryAttempts {
                try Task.checkCancellation()
                if self.loggedOut { throw SessionError.loggedOut }
                self.onEvent?(.recoveryAttempt(number: attempt + 1,
                                               of: policy.maxRecoveryAttempts))
                if attempt > 0 || error != nil {
                    try await Task.sleep(for: Self.recoveryDelay(
                        attempt: attempt, policy: policy, time2Wait: time2Wait))
                }
                try Task.checkCancellation()
                if self.loggedOut { throw SessionError.loggedOut }
                do {
                    _ = try await self.establishForRecovery()
                    self.onEvent?(.recovered(totalRecoveries: self.recoveryCount))
                    return
                } catch is CancellationError {
                    throw CancellationError()
                } catch SessionError.loggedOut {
                    throw SessionError.loggedOut
                } catch {
                    lastError = "\(error)"
                }
            }
            self.onEvent?(.recoveryExhausted(lastError: lastError))
            throw SessionError.recoveryExhausted(lastError: lastError)
        }
        recoveryTask = task
        defer {
            if recoveryTaskID == myID { recoveryTask = nil }
        }
        do {
            try await task.value
        } catch let failure as SessionError {
            if case .recoveryExhausted = failure {
                recoveryFailed = failure
                syncActiveState()
            }
            throw failure
        }
    }

    /// Delay before recovery attempt `attempt` (0-based). The first attempt
    /// respects the negotiated DefaultTime2Wait (§7.5); later attempts are
    /// already past that respite and use plain exponential backoff.
    static func recoveryDelay(attempt: Int, policy: SessionPolicy, time2Wait: UInt32) -> Duration {
        let factor = 1 << min(attempt, 8)
        let backoff = min(policy.recoveryBackoffBase * factor, policy.recoveryBackoffCap)
        guard attempt == 0, policy.honorTime2Wait, time2Wait > 0 else { return backoff }
        return max(backoff, .seconds(Int(time2Wait)))
    }

    private func establishForRecovery() async throws {
        // A recovered session is a new session: a fresh random ISID keeps
        // targets from confusing it with the half-dead old one.
        loginConfig.isid = .random()
        loginConfig.tsih = 0
        _ = try await establish()
        recoveryCount += 1
    }

    private func startKeepalive(for connection: ISCSIConnection) {
        guard let interval = policy.nopInterval else { return }
        keepaliveTask = Task { [policy] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                if Task.isCancelled { return }
                do {
                    try await withDeadline(policy.nopTimeout) {
                        try await connection.ping()
                    }
                } catch {
                    // Dead peer: kill the connection; execute() paths recover.
                    await connection.close()
                    return
                }
            }
        }
    }

    private func watchForClose(of connection: ISCSIConnection) {
        Task { [weak self] in
            _ = await connection.waitClosed()
            await self?.noteClosed(connection)
        }
    }

    private func noteClosed(_ closed: ISCSIConnection) {
        if connection === closed {
            connection = nil
            loginResult = nil
            syncActiveState()
            keepaliveTask?.cancel()
            keepaliveTask = nil
        }
    }
}

// MARK: - Discovery

public enum Discovery {
    /// Run a discovery session on `transport`: login (type Discovery),
    /// SendTargets=All, logout. Returns the advertised targets.
    ///
    /// `timeout` bounds the login and the SendTargets exchange together; a
    /// target that answers neither has its connection closed and the call
    /// throws `DeadlineError.timedOut`. nil waits as long as the target does.
    public static func sendTargets(
        transport: any ConnectionTransport,
        initiatorName: String,
        chap: CHAP.Credentials? = nil,
        timeout: Duration? = SessionPolicy().loginTimeout,
        trace: (@Sendable (String) -> Void)? = nil
    ) async throws -> [DiscoveredTarget] {
        var config = LoginConfig(initiatorName: initiatorName, sessionType: .discovery,
                                 chap: chap, trace: trace)
        config.desired.offerDigests = false
        let connection = ISCSIConnection(transport: transport, login: config)
        let response: TextParameters
        do {
            response = try await withDeadline(timeout, onTimeout: { await connection.close() }) {
                _ = try await connection.login()
                var request = TextParameters()
                request.append("SendTargets", "All")
                return try await connection.textExchange(request)
            }
        } catch {
            await connection.close()
            throw error
        }
        _ = try? await withDeadline(SessionPolicy().logoutTimeout, onTimeout: { await connection.close() }) {
            try await connection.logout(reason: .closeSession)
        }
        await connection.close()
        return parse(response)
    }

    static func parse(_ params: TextParameters) -> [DiscoveredTarget] {
        var result: [DiscoveredTarget] = []
        for (key, value) in params.pairs {
            switch key {
            case "TargetName":
                result.append(DiscoveredTarget(name: value, addresses: []))
            case "TargetAddress":
                if !result.isEmpty {
                    result[result.count - 1].addresses.append(value)
                }
            default:
                break
            }
        }
        return result
    }
}
