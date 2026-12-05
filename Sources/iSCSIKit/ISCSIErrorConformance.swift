//
//  iSCSIKit error mappings into XVolumeCore's XVolumeError domain.
//

import Foundation
import XVolumeCore

extension ConnectionError: XVolumeErrorConvertible {
    public func classifyForXVolume(identity: XVolumeError.LoginIdentity?) -> XVolumeError.Classification {
        switch self {
        case .closed:
            return XVolumeError.Classification(
                code: .connectionLost,
                description: "The connection to the target closed.",
                recovery: "Check that the storage device is powered on and reachable."
            )
        case .connectionLost(let why):
            return XVolumeError.Classification(
                code: .connectionLost,
                description: "The connection to the target was lost: \(why).",
                recovery: "Check the network path to the storage device."
            )
        case .protocolError(let why):
            return XVolumeError.Classification(
                code: .protocolViolation,
                description: "The target sent something unexpected: \(why).",
                recovery: "This usually indicates a bug — on either side. "
                    + "The details are worth reporting."
            )
        case .loginFailed(let negotiation):
            return negotiation.classifyForXVolume(identity: identity)
        case .redirected(let address, let permanent):
            return XVolumeError.Classification(
                code: .redirected,
                description: "The target redirected to \(address)"
                    + (permanent ? " permanently." : " temporarily."),
                recovery: "Use \(address) as the portal address."
            )
        case .taskRejected(let reason):
            return XVolumeError.Classification(
                code: .taskRejected,
                description: "The target rejected a command (\(reason))."
            )
        case .targetRequestedLogout:
            return XVolumeError.Classification(
                code: .targetRequestedLogout,
                description: "The target asked us to log out.",
                recovery: "The storage device may be rebooting or rebalancing."
            )
        }
    }
}

extension NegotiationError: XVolumeErrorConvertible {
    public func classifyForXVolume(identity: XVolumeError.LoginIdentity?) -> XVolumeError.Classification {
        switch self {
        case .authenticationFailed(let why):
            return XVolumeError.Classification(
                code: .authenticationFailed,
                description: "The target rejected our credentials: \(why).",
                recovery: "Check the CHAP username and secret for this target. "
                    + "Many targets also require the secret to be at least 12 characters."
            )
        case .loginFailed(let statusClass, let statusDetail):
            if statusClass == 0x02 && statusDetail == 0x01 {
                return XVolumeError.Classification(
                    code: .authenticationFailed,
                    description: "The target could not authenticate this initiator "
                        + "(status 0x02/0x01).",
                    recovery: XVolumeError.presentedDescription(identity)
                        + "Check the CHAP credentials, and whether this initiator's "
                        + "IQN is allowed to use this target."
                )
            }
            if statusClass == 0x02 && statusDetail == 0x02 {
                return XVolumeError.Classification(
                    code: .loginRejected,
                    description: "The target does not allow this initiator to use it "
                        + "(status 0x02/0x02).",
                    recovery: XVolumeError.presentedDescription(identity)
                        + "On the storage device, check the target's access list: "
                        + "allowed initiator names, allowed addresses, and CHAP accounts. "
                        + "Every condition in an entry has to match."
                )
            }
            return XVolumeError.Classification(
                code: .loginRejected,
                description: String(
                    format: "The target refused the login (status 0x%02X/0x%02X).",
                    statusClass, statusDetail
                ),
                recovery: "Check that the target name is correct and that this "
                    + "initiator is permitted to use it."
            )
        case .keyRejected(let key):
            return XVolumeError.Classification(
                code: .negotiationFailed,
                description: "The target rejected the parameter “\(key)”."
            )
        case .invalidValue(let key, let value):
            return XVolumeError.Classification(
                code: .negotiationFailed,
                description: "The target answered “\(key)” with a value we cannot use: \(value)."
            )
        case .invalidResult(let why), .protocolViolation(let why):
            return XVolumeError.Classification(
                code: .negotiationFailed,
                description: "Login negotiation failed: \(why)."
            )
        }
    }
}

extension CHAP.CredentialError: XVolumeErrorConvertible {
    public func classifyForXVolume(identity: XVolumeError.LoginIdentity?) -> XVolumeError.Classification {
        XVolumeError.Classification(
            code: .daemonInternal,
            description: errorDescription ?? localizedDescription,
            recovery: recoverySuggestion
        )
    }
}

extension ISCSIBlockDeviceError: XVolumeErrorConvertible {
    public func classifyForXVolume(identity: XVolumeError.LoginIdentity?) -> XVolumeError.Classification {
        switch self {
        case .scsiError(let status, let sense):
            return XVolumeError.Classification(
                code: .checkCondition,
                description: String(
                    format: "The storage device reported an error (SCSI status 0x%02X).",
                    status
                ),
                recovery: "The sense data attached to this error identifies the cause.",
                sense: sense?.description
            )
        }
    }
}
