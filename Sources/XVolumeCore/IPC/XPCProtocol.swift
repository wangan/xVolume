import Foundation

// Lives in XVolumeCore rather than XVolumeDaemon so that *both* sides of the wire can
// see it: the daemon implements it, and the FSKit app extension — which links
// XVolumeCore but must not pull in the daemon's session engine — calls it.
//
// Gated to macOS because @objc/NSXPC requires the Objective-C runtime; the rest
// of XVolumeCore stays portable and free of platform I/O.
#if os(macOS)

/// Minimal block-I/O XPC surface exposed to the sandboxed FSKit extension
/// (`io.wangan.xvolume.fsext`). Contains ONLY session lifecycle for
/// already-configured targets and block read/write/flush — never target
/// administration, Keychain mutations, global teardown, or `fskitd` restarts.
@objc public protocol XVolumeBackendIOProtocol {
    /// Log in and establish a session for `targetIQN`. Reply: session handle.
    ///
    /// The portal identifies a target the daemon **already has on file**; there
    /// is deliberately no credential parameter. The daemon resolves
    /// (host, port, targetIQN, lun) against its own `TargetStore` and takes the
    /// CHAP identity from that record, so a client can neither choose which
    /// stored secret is used nor point one at a portal the user never
    /// configured. A portal with no matching record is refused.
    ///
    /// No username or id parameter: a client-supplied lookup key either misses
    /// (silent downgrade to `AuthMethod=None`) or lets a client spend any
    /// stored secret against an attacker's portal.
    func login(
        host: String,
        port: NSNumber,
        targetIQN: String,
        lun: NSNumber,
        reply: @escaping (String?, Error?) -> Void
    )

    func logout(session: String, reply: @escaping (Error?) -> Void)

    /// Geometry. Reply: (blockSize, blockCount).
    func capacity(session: String, reply: @escaping (NSNumber, NSNumber, Error?) -> Void)

    /// Readahead byte budget for this session's target, from its
    /// `WorkloadProfile`. Reply: bytes.
    ///
    /// Keyed on the session handle the daemon already owns — the FSKit
    /// extension holds only a mount URL and deliberately forwards nothing
    /// from it, keeping the lookup on the daemon's side of the trust boundary.
    func readaheadBudget(session: String, reply: @escaping (NSNumber, Error?) -> Void)

    /// Local disk cache size for this session's target, in bytes (0 = off),
    /// resolved at login. Keyed on the session handle for the same reason as
    /// `readaheadBudget`: the extension forwards nothing about the target.
    func localCacheBytes(session: String, reply: @escaping (NSNumber, Error?) -> Void)

    /// Block read. offset/length in bytes, block-aligned. Reply: data.
    func read(session: String, offset: NSNumber, length: NSNumber, reply: @escaping (Data?, Error?) -> Void)

    /// Block write. Reply: error or nil.
    func write(session: String, offset: NSNumber, data: Data, reply: @escaping (Error?) -> Void)

    /// SYNCHRONIZE CACHE. Reply: error or nil.
    func flush(session: String, reply: @escaping (Error?) -> Void)

    /// Traced block read carrying correlated frontend requestID and reception timestamp.
    /// Reply: (payloadData, encodedIORequestTrace, error).
    @objc optional func readTraced(
        session: String,
        offset: NSNumber,
        length: NSNumber,
        requestID: NSNumber,
        frontendReceivedNanos: NSNumber,
        reply: @escaping (Data?, Data?, Error?) -> Void
    )

    /// Traced block write carrying correlated frontend requestID and reception timestamp.
    /// Reply: (encodedIORequestTrace, error).
    @objc optional func writeTraced(
        session: String,
        offset: NSNumber,
        data: Data,
        requestID: NSNumber,
        frontendReceivedNanos: NSNumber,
        reply: @escaping (Data?, Error?) -> Void
    )

    /// Traced SYNCHRONIZE CACHE carrying correlated frontend requestID and reception timestamp.
    /// Reply: (encodedIORequestTrace, error).
    @objc optional func flushTraced(
        session: String,
        requestID: NSNumber,
        frontendReceivedNanos: NSNumber,
        reply: @escaping (Data?, Error?) -> Void
    )

    /// Identity and liveness. Reply carries a JSON-encoded `DaemonInfo`.
    ///
    /// The first call the setup flow makes and the only one that has to work
    /// before anything is configured, so it deliberately touches no session
    /// state and cannot fail for any reason other than the daemon being absent.
    func daemonInfo(reply: @escaping (Data?, Error?) -> Void)
}

/// Full management + block-I/O XPC surface exposed to the container app
/// (`io.wangan.xvolume`). Kept `@objc` and NSSecureCoding-friendly
/// (`Data`/`NSNumber`/`NSString`) so it crosses the XPC boundary.
@objc public protocol XVolumeDaemonProtocol: XVolumeBackendIOProtocol {
    /// Discover targets at a portal. Reply: array of "iqn\taddr,addr" strings.
    func discover(host: String, port: NSNumber, reply: @escaping ([String]?, Error?) -> Void)

    /// Live session handles.
    func listSessions(reply: @escaping ([String]) -> Void)

    /// Make `fskitd` re-read `enabledModules.plist`.
    ///
    /// Needed only on macOS 26.x, where the System Settings switch refuses to
    /// enable a third-party module and the app writes the entry itself. The
    /// write alone changes nothing: `fskitd` caches the enabled set and only
    /// re-reads it when it restarts, so `mount` keeps reporting
    /// "Module … is disabled!" until it does.
    ///
    /// It lives here because signalling a system daemon needs root, and this
    /// process already is. Deliberately takes no arguments: it is one fixed
    /// action, not a "run this as root" primitive. Every caller is pinned by
    /// the code-signing requirement in ClientAuthorization.
    func refreshFSKitEnablement(reply: @escaping (Error?) -> Void)

    // MARK: - Configured targets
    //
    // All of these carry JSON-encoded Codable values as `Data`. See XPCModels
    // for why that is preferred over NSSecureCoding object graphs.

    /// Reply: JSON `[TargetRecord]`.
    func listTargets(reply: @escaping (Data?, Error?) -> Void)
    /// `record` is a JSON `TargetRecord`. Inserts or updates.
    ///
    /// Replies with the record **as stored**, whose id may differ from the one
    /// sent: the store treats (host, port, targetIQN, lun) as identity, and when
    /// the incoming record duplicates an existing target the existing id is
    /// kept. Callers must use the returned id for anything keyed by it —
    /// notably the CHAP secret — or they will file it under an id nothing
    /// refers to.
    func saveTarget(_ record: Data, reply: @escaping (Data?, Error?) -> Void)
    func deleteTarget(id: String, reply: @escaping (Error?) -> Void)

    // MARK: - Credentials
    //
    // Secrets only ever travel *into* the daemon. There is deliberately no call
    // that returns one: a compromised client should not be able to read back
    // what an earlier, trusted one stored.

    func setCHAPSecret(targetID: String, secret: String, reply: @escaping (Error?) -> Void)
    func deleteCHAPSecret(targetID: String, reply: @escaping (Error?) -> Void)
    /// So the UI can show "secret saved" without ever handling the secret.
    func hasCHAPSecret(targetID: String, reply: @escaping (Bool) -> Void)

    /// The *target's* secret, for mutual CHAP: what the target must prove it
    /// knows before we trust the block device it is serving. Stored under a
    /// separate keychain account from the initiator secret so the two cannot
    /// collide for one target.
    func setMutualCHAPSecret(targetID: String, secret: String, reply: @escaping (Error?) -> Void)
    func deleteMutualCHAPSecret(targetID: String, reply: @escaping (Error?) -> Void)
    func hasMutualCHAPSecret(targetID: String, reply: @escaping (Bool) -> Void)

    // MARK: - Discovery and inspection

    /// SendTargets against a portal, with optional CHAP. Reply: JSON
    /// `[DiscoveredTargetInfo]`. `interfaceName` pins the connection (nil or
    /// empty: macOS routing); `interfaceFallback` is prefer (true) versus
    /// strict (false). Taken from the caller because no record exists yet.
    func discoverTargets(host: String, port: NSNumber, chapUser: String?,
                         chapSecret: String?, interfaceName: String?, interfaceFallback: Bool,
                         reply: @escaping (Data?, Error?) -> Void)

    /// NVMe/TCP discovery: read the discovery log page at this portal. Reply:
    /// JSON `[DiscoveredTargetInfo]`, `targetIQN` carrying each subsystem
    /// NQN. Its own method rather than a flag on `discoverTargets`: discovery
    /// happens before there is a name to tell the protocols apart by.
    /// `interfaceName`/`interfaceFallback` as for `discoverTargets`.
    func discoverSubsystems(host: String, port: NSNumber, interfaceName: String?,
                            interfaceFallback: Bool, reply: @escaping (Data?, Error?) -> Void)

    /// REPORT LUNS, or for an NVMe session the active namespace list, against
    /// an established session. Reply: JSON `[LUNInfo]` (`lun` = NSID).
    func reportLUNs(session: String, reply: @escaping (Data?, Error?) -> Void)

    /// Every live session with its negotiated parameters, recovery count and
    /// cache state. Reply: JSON `[SessionInfo]`.
    func listSessionsDetailed(reply: @escaping (Data?, Error?) -> Void)

    /// Lightweight, zero-CoW live metrics snapshot for active sessions and
    /// DriverKit HBA pipeline counters, safe to poll while the Sessions monitor
    /// is visible without impacting I/O hot paths. Reply: JSON `SessionMonitorSnapshot`.
    @objc optional func listSessionLiveMetrics(reply: @escaping (Data?, Error?) -> Void)

    /// Log in, read the geometry, and log out again — entirely inside the
    /// daemon, so a client can check reachability/credentials without holding
    /// a session (handles are owned by the XPC connection that created them,
    /// so client-side login-then-logout leaks a session per attach). Resolves
    /// credentials like `login` and refuses a portal not on file — anything
    /// else is a credential oracle. Reply: a JSON `LUNInfo`.
    func testConnection(host: String, port: NSNumber, targetIQN: String, lun: NSNumber,
                        reply: @escaping (Data?, Error?) -> Void)

    /// The LUNs (or namespaces) behind a target, each with its size, from a
    /// session the daemon opens and closes itself — the target sheet's LUN
    /// picker. Credentials: a typed `chapUser`/`chapSecret` is used and
    /// validated the way `discoverTargets` takes one, since this too runs
    /// before anything is saved; otherwise a saved record for this name at
    /// this portal (any LUN) lends its identity the way `login` resolves it;
    /// otherwise the session is unauthenticated, discovery's exposure.
    /// `interfaceName`/`interfaceFallback` as for `discoverTargets`. Reply:
    /// JSON `[LUNInfo]`.
    func listUnits(host: String, port: NSNumber, targetIQN: String,
                   chapUser: String?, chapSecret: String?,
                   interfaceName: String?, interfaceFallback: Bool,
                   reply: @escaping (Data?, Error?) -> Void)

    /// Delete everything the daemon owns: targets file, its directory, every
    /// stored CHAP secret. Must run while the daemon still exists — the
    /// secrets live in *its* keychain context and are unreachable after
    /// unregistration.
    func removeAllData(reply: @escaping (Error?) -> Void)

    // MARK: - Target configuration import (.managementApp only)

    /// Read-only preview of target records encoded in `data` (`targets.json`
    /// payload) that would be imported or skipped (`dryRun: true`). Reply: JSON
    /// `TargetImportReport`.
    @objc optional func previewTargetImport(_ data: Data, reply: @escaping (Data?, Error?) -> Void)

    /// Execute read-only import of target records encoded in `data` into
    /// `xVolume`'s `TargetStore` (`dryRun: false`). Never reads external
    /// Keychain secrets. Reply: JSON `TargetImportReport`.
    @objc optional func importTargets(_ data: Data, reply: @escaping (Data?, Error?) -> Void)

    // MARK: - DriverKit virtual SCSI HBA management (.managementApp only)

    /// Live readiness, authorization mode, controller safety constraints, and
    /// stats snapshot for `io.wangan.xvolume.dext`. Reply: JSON `DriverKitStatus`.
    @objc optional func driverKitStatus(reply: @escaping (Data?, Error?) -> Void)

    /// Currently active DriverKit target attachments (0 or 1 in single-target mode),
    /// with live BSD disk name and mounted volume paths. Reply: JSON `[DriverKitAttachmentInfo]`.
    @objc optional func listDriverKitAttachments(reply: @escaping (Data?, Error?) -> Void)

    /// Log in to the saved target identified by `targetID` (resolving CHAP secrets
    /// inside the daemon) and publish it through `io.wangan.xvolume.dext`.
    /// Reply: JSON `DriverKitAttachmentInfo`.
    @objc optional func attachDriverKit(targetID: String, reply: @escaping (Data?, Error?) -> Void)

    /// Safely unmount any volumes backed by `io.wangan.xvolume.dext` while keeping
    /// the userspace SCSI pump alive (`DextPreDetachUnmountCoordinator`), then
    /// unpublish Target 0, flush, and log out. When `force == false` and a volume
    /// is busy, leaves the volume mounted and replies with an EBUSY error.
    @objc optional func detachDriverKit(targetID: String, force: Bool, reply: @escaping (Error?) -> Void)
}

/// The Mach service name the daemon registers and clients connect to.
public let xVolumeDaemonServiceName = "io.wangan.xvolume.daemon"

#endif // os(macOS)
