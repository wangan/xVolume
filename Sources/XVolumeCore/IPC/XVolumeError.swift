//
//  XVolumeError.swift
//  One error domain for everything that crosses XPC.
//
//  Swift enums bridge to NSError with the case *index* as code and no user
//  info — useless across the boundary. The GUI needs a sentence, a recovery
//  suggestion, and raw detail; this mapping is where they survive.
//

import Foundation

/// Implemented by protocol plugin error types (`iSCSIKit`, `NVMeKit`, etc.)
/// to map protocol-specific failures into `XVolumeError` without coupling
/// `XVolumeCore` to individual protocol plugins.
public protocol XVolumeErrorConvertible: Error, Sendable {
    func classifyForXVolume(identity: XVolumeError.LoginIdentity?) -> XVolumeError.Classification
}

public enum XVolumeError {
    public static let domain = "io.wangan.xvolume.ErrorDomain"

    /// Stable across versions: they cross a process boundary between an app and
    /// a daemon that can be different builds mid-update, and they end up in bug
    /// reports. Append, never renumber.
    public enum Code: Int, Sendable, CaseIterable {
        case unknown = 0

        // Reaching the target at all.
        case cannotConnect = 10
        case connectionLost = 11
        case targetRequestedLogout = 12
        case redirected = 13

        // Getting logged in.
        case authenticationFailed = 20
        case loginRejected = 21
        case negotiationFailed = 22

        // Using the session.
        case sessionNotActive = 30
        case sessionLoggedOut = 31
        case recoveryExhausted = 32
        case taskTimedOut = 33
        case taskRejected = 34
        case uncertainWriteOutcome = 35

        // The device behind it.
        case deviceNotReady = 40
        case misalignedIO = 41
        case outOfRange = 42
        case checkCondition = 43
        /// An NVMe controller answered with a non-success status; the SCT/SC
        /// pair rides in `senseKey`.
        case nvmeStatus = 44

        case protocolViolation = 50
        case daemonInternal = 60
    }

    public struct Classification: Sendable, Equatable {
        public var code: Code
        public var description: String
        public var recovery: String?
        public var sense: String?

        public init(code: Code, description: String, recovery: String? = nil, sense: String? = nil) {
            self.code = code
            self.description = description
            self.recovery = recovery
            self.sense = sense
        }
    }

    /// User-info key carrying the device's own status bytes: SCSI sense as
    /// hex, or an NVMe "sct/sc/opcode" line. The one piece of evidence that
    /// makes a device error diagnosable, and it is otherwise lost the moment
    /// the error crosses the boundary.
    public static let senseKey = "io.wangan.xvolume.SenseData"
    /// User-info key carrying the original Swift error's description, for the
    /// cases where the mapping below is not specific enough to be useful.
    public static let underlyingKey = "io.wangan.xvolume.Underlying"

    /// Who a login presented itself as — what a target's access list judges.
    public struct LoginIdentity: Sendable, Equatable {
        public var initiatorName: String
        public var chapUser: String?

        public init(initiatorName: String, chapUser: String?) {
            self.initiatorName = initiatorName
            self.chapUser = chapUser
        }
    }

    /// Convert anything the engine throws into an NSError the other side of XPC
    /// can act on.
    public static func nsError(from error: Error, context: String? = nil,
                               presentedAs identity: LoginIdentity? = nil) -> NSError {
        let result = classify(error, identity)

        var info: [String: Any] = [
            NSLocalizedDescriptionKey: context.map { "\($0): \(result.description)" } ?? result.description,
            underlyingKey: String(describing: error),
        ]
        if let recovery = result.recovery { info[NSLocalizedRecoverySuggestionErrorKey] = recovery }
        if let sense = result.sense { info[senseKey] = sense }

        return NSError(domain: domain, code: result.code.rawValue, userInfo: info)
    }

    private static func classify(
        _ error: Error, _ identity: LoginIdentity? = nil
    ) -> Classification {
        if let convertible = error as? any XVolumeErrorConvertible {
            return convertible.classifyForXVolume(identity: identity)
        }

        switch error {
        case let e as SessionError:
            switch e {
            case .notActive:
                return Classification(
                    code: .sessionNotActive,
                    description: "The session is not active.",
                    recovery: "Reconnect to the target."
                )
            case .loggedOut:
                return Classification(
                    code: .sessionLoggedOut,
                    description: "The session has been logged out.",
                    recovery: "Reconnect to the target."
                )
            case .recoveryExhausted(let last):
                return Classification(
                    code: .recoveryExhausted,
                    description: "The connection dropped and could not be re-established: \(last).",
                    recovery: "Check the network path, then reconnect."
                )
            case .taskTimedOut:
                return Classification(
                    code: .taskTimedOut,
                    description: "The target accepted a command and never answered it.",
                    recovery: "The session was abandoned rather than waiting forever, which "
                        + "keeps the filesystem from wedging. Reconnect to try again."
                )
            case .commandFailed(let summary, let detail):
                return Classification(
                    code: .checkCondition,
                    description: "A storage command failed: \(summary).",
                    recovery: nil,
                    sense: detail
                )
            case .uncertainWriteOutcome(let opcode, let reason):
                let opHex = opcode.map { String(format: "0x%02X", $0) } ?? "unknown"
                return Classification(
                    code: .uncertainWriteOutcome,
                    description: "A mutating storage command (opcode \(opHex)) did not receive a completion: \(reason).",
                    recovery: "The command was not replayed automatically because its outcome on the target is uncertain."
                )
            }

        case let e as BlockDeviceError:
            switch e {
            case .notReady:
                return Classification(
                    code: .deviceNotReady,
                    description: "The storage device reports it is not ready.",
                    recovery: "It may still be starting up. Try again in a moment."
                )
            case .misaligned(let offset, let length, let blockSize):
                return Classification(
                    code: .misalignedIO,
                    description: "An unaligned read or write was attempted "
                        + "(offset \(offset), length \(length), block size \(blockSize)).",
                    recovery: "This is a bug in the initiator; please report it."
                )
            case .outOfRange(let lba, let blocks, let capacity):
                return Classification(
                    code: .outOfRange,
                    description: "A read or write ran past the end of the device "
                        + "(block \(lba)+\(blocks) of \(capacity)).",
                    recovery: "This is a bug in the initiator; please report it."
                )
            case .invalidGeometry(let blockSize, let blockCount, let reason):
                // Points at the target: nothing user- or initiator-side to fix.
                return Classification(
                    code: .deviceNotReady,
                    description: "The target described a device that cannot exist: \(reason) "
                        + "(block size \(blockSize), \(blockCount) blocks).",
                    recovery: "The target is misreporting its capacity, or something "
                        + "between this Mac and it is altering the reply. Check the "
                        + "target's LUN configuration."
                )
            case .unmapNotSupported:
                return Classification(
                    code: .checkCondition,
                    description: "The storage device does not advertise or enable UNMAP/TRIM.",
                    recovery: "UNMAP is only dispatched when negotiated via VPD 0xB0/0xB2 and enabled."
                )
            case .operationTimedOut(let detail):
                return Classification(
                    code: .taskTimedOut,
                    description: "A block storage operation timed out (\(detail)).",
                    recovery: "Check the target responsiveness or network connection."
                )
            case .shortTransfer(let expected, let actual):
                return Classification(
                    code: .protocolViolation,
                    description: "The storage device returned an incomplete transfer (\(actual) of \(expected) bytes).",
                    recovery: "The target reported GOOD status with a short transfer or non-zero residual count."
                )
            }

        case let e as TransportError:
            switch e {
            case .closed:
                return Classification(
                    code: .connectionLost,
                    description: "The network connection closed."
                )
            case .connectFailed(let why):
                return Classification(
                    code: .cannotConnect,
                    description: "Could not reach the target: \(why).",
                    recovery: "Check the address and port, and that the storage device "
                        + "is powered on."
                )
            case .interfaceUnavailable(let name, let reason):
                return Classification(
                    code: .cannotConnect,
                    description: "Could not use network interface \(name): \(reason).",
                    recovery: "Reconnect \(name), or change this target's network interface — "
                        + "or set it to Automatic — in its settings."
                )
            }

        case is DeadlineError:
            // In practice the connect or login deadline: an address nothing
            // answers on — a storage device that is off, or a network that is
            // not up yet, which is the usual case right after logging in.
            return Classification(
                code: .cannotConnect,
                description: "The target did not answer in time.",
                recovery: "Check that the storage device is powered on and that this Mac "
                    + "can reach it."
            )

        default:
            // The daemon's own refusals (no saved target, no stored secret) and
            // credential validation are worded to name the fix; keep it.
            return Classification(
                code: .daemonInternal,
                description: error.localizedDescription,
                recovery: (error as? LocalizedError)?.recoverySuggestion
            )
        }
    }

    /// The sentence that says what the target judged, or nothing when the
    /// caller does not know.
    public static func presentedDescription(_ identity: LoginIdentity?) -> String {
        guard let identity else { return "" }
        let chap = identity.chapUser.map { "with CHAP user “\($0)”" } ?? "without CHAP"
        return "This Mac logged in as \(identity.initiatorName), \(chap). "
    }
}
