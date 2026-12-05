import Foundation
import XVolumeCore
import XVolumeDaemon

// xvold — the xVolume storage initiator daemon: a launchd LaunchDaemon vending the
// block-I/O + session-management XPC service to the app and the FSKit
// extension (xvolctl connects in debug builds only). launchd registers the
// Mach service and hands us the listener via NSXPCListener(machServiceName:).

#if canImport(Network)
let initiatorName = DaemonCore.defaultInitiatorName(
    hostIdentifier: Host.current().localizedName ?? "mac"
)

// Write-through (FUA on every WRITE) defaults on: the FSKit frontend receives no
// barrier signal, so durability cannot be deferred to a flush we never get. Settable
// at runtime because it roughly halves write throughput, and because turning it
// off is how the crash-consistency negative control is run.
//   XVOLUME_WRITE_THROUGH=0  -> disable
let writeThrough = (ProcessInfo.processInfo.environment["XVOLUME_WRITE_THROUGH"] ?? "1") != "0"

// A task unanswered for this long is aborted and retried on a fresh session
// rather than waited on forever. Without it, a target that accepts commands
// and never answers them wedges APFS instead of failing an I/O — and the NOP
// keepalive does not notice, because such a target still answers pings.
//   XVOLUME_TASK_TIMEOUT_SEC=0  -> wait forever
var policy = SessionPolicy()
if let raw = ProcessInfo.processInfo.environment["XVOLUME_TASK_TIMEOUT_SEC"], let seconds = Int(raw) {
    policy.taskTimeout = seconds > 0 ? .seconds(seconds) : nil
}

// The NVMe host identity is derived from the platform UUID: nothing to
// persist, nothing removeAllData can lose, nothing a hostname change moves.
let nvmeHost = HostIdentity.nvmeHost()

let core = DaemonCore(
    initiatorName: initiatorName,
    writeThrough: writeThrough,
    policy: policy,
    hostIdentity: nvmeHost
) { host, port, binding in
    try await NetworkTransport.connect(host: host, port: port, binding: binding)
}

let driverKit = DriverKitSessionManager(core: core)
let delegate = XVolumeListenerDelegate(core: core, driverKit: driverKit)
let listener = NSXPCListener(machServiceName: xVolumeDaemonServiceName)
listener.delegate = delegate
listener.resume()

// Graceful SIGTERM/SIGINT handler so launchd stop/upgrade cleanly unmounts any
// active DriverKit volumes before unpublishing Target 0, then flushes and logs
// out all active sessions instead of terminating mid-I/O with dirty caches.
final class ShutdownCoordinator: @unchecked Sendable {
    let listener: NSXPCListener
    let core: DaemonCore
    let driverKit: DriverKitSessionManager
    private let once = DispatchSemaphore(value: 1)

    init(listener: NSXPCListener, core: DaemonCore, driverKit: DriverKitSessionManager) {
        self.listener = listener
        self.core = core
        self.driverKit = driverKit
    }

    func handleTerminationSignal(_ name: String) {
        guard once.wait(timeout: .now()) == .success else { return }
        DaemonLog.lifecycle("xvold: received \(name); draining active DriverKit volumes and sessions before exit")
        listener.invalidate()
        let done = DispatchSemaphore(value: 0)
        let coreRef = core
        let driverKitRef = driverKit
        Task.detached {
            await driverKitRef.detachAllForShutdown(force: true)
            await coreRef.logoutAll()
            done.signal()
        }
        if done.wait(timeout: .now() + 15.0) == .timedOut {
            DaemonLog.error("xvold: graceful shutdown timed out after 15s; exiting")
        }
        exit(0)
    }
    func installSignalHandlers(on queue: DispatchQueue) -> [DispatchSourceSignal] {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        let sigterm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
        sigterm.setEventHandler { [self] in
            self.handleTerminationSignal("SIGTERM")
        }
        sigterm.resume()
        let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: queue)
        sigint.setEventHandler { [self] in
            self.handleTerminationSignal("SIGINT")
        }
        sigint.resume()
        return [sigterm, sigint]
    }
}

let shutdownQueue = DispatchQueue(label: "io.wangan.xvolume.daemon.shutdown")
let shutdownCoordinator = ShutdownCoordinator(listener: listener, core: core, driverKit: driverKit)
let signalSources = shutdownCoordinator.installSignalHandlers(on: shutdownQueue)
_ = signalSources

// Built in pieces: the Swift type checker fails on this as a single
// interpolated expression (it reports "failed to produce diagnostic").
let wtLabel = writeThrough ? "on" : "off"
let toLabel = policy.taskTimeout.map { "\($0)" } ?? "none"
var banner = "xvold: listening on " + xVolumeDaemonServiceName
banner += " (writeThrough=" + wtLabel + ", taskTimeout=" + toLabel + ")"
DaemonLog.lifecycle(banner)
DaemonLog.lifecycle("xvold: initiator " + initiatorName + ", NVMe host " + nvmeHost.nqn)
dispatchMain()
#else
FileHandle.standardError.write(Data("xvold requires macOS\n".utf8))  // DaemonLog is macOS-only
exit(1)
#endif
