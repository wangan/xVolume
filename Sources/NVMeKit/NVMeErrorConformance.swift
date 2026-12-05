//
//  NVMeErrorConformance.swift
//  NVMeKit error types and XVolumeError mappings.
//

import Foundation
import XVolumeCore

public enum NVMeConnectionError: Error, Equatable, Sendable {
    case closed
    case connectionLost(String)
    case protocolError(String)
}

public enum NVMeBlockDeviceError: Error, Equatable, Sendable {
    case nvmeStatus(sct: UInt8, sc: UInt8, opcode: UInt8)
}

extension NVMeConnectionError: XVolumeErrorConvertible {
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
        }
    }
}

extension NVMeBlockDeviceError: XVolumeErrorConvertible {
    public func classifyForXVolume(identity: XVolumeError.LoginIdentity?) -> XVolumeError.Classification {
        switch self {
        case .nvmeStatus(let sct, let sc, let opcode):
            let status = String(format: "sct 0x%02x sc 0x%02x opcode 0x%02x", sct, sc, opcode)
            switch (opcode, sct, sc) {
            case (0x7F, 0x01, 0x84):   // Fabrics Connect: Invalid Host
                return XVolumeError.Classification(
                    code: .nvmeStatus,
                    description: "The subsystem refused this Mac's host NQN.",
                    recovery: "Add this Mac's host NQN (shown when editing the target) to the "
                        + "subsystem's allowed hosts on the NAS.",
                    sense: status
                )
            case (0x7F, 0x01, 0x91):   // Fabrics Connect: Authentication Required
                return XVolumeError.Classification(
                    code: .nvmeStatus,
                    description: "The subsystem requires in-band authentication (DH-HMAC-CHAP), "
                        + "which this version does not support.",
                    recovery: "Turn off host authentication for this subsystem on the NAS.",
                    sense: status
                )
            case (0x7F, 0x01, 0x82):   // Fabrics Connect: Invalid Parameters
                return XVolumeError.Classification(
                    code: .nvmeStatus,
                    description: "The subsystem rejected the connection parameters.",
                    recovery: "Check that the subsystem NQN is correct and that the NAS is "
                        + "serving it on this address and port.",
                    sense: status
                )
            case (_, 0x00, 0x0B):      // Invalid Namespace or Format
                return XVolumeError.Classification(
                    code: .nvmeStatus,
                    description: "The subsystem has no namespace with that ID.",
                    recovery: "Namespace IDs start at 1. Use Discover, or check the namespace "
                        + "list for this subsystem on the NAS.",
                    sense: status
                )
            case (_, 0x00, 0x82):      // Namespace Not Ready
                return XVolumeError.Classification(
                    code: .deviceNotReady,
                    description: "The namespace is not ready.",
                    recovery: "It may still be starting up. Try again in a moment.",
                    sense: status
                )
            default:
                return XVolumeError.Classification(
                    code: .nvmeStatus,
                    description: String(
                        format: "The NVMe controller returned status 0x%02X/0x%02X "
                            + "for opcode 0x%02X.", sct, sc, opcode
                    ),
                    recovery: "The status bytes attached to this error identify the cause.",
                    sense: status
                )
            }
        }
    }
}

extension NVMeTCPError: XVolumeErrorConvertible {
    public func classifyForXVolume(identity: XVolumeError.LoginIdentity?) -> XVolumeError.Classification {
        XVolumeError.Classification(
            code: .protocolViolation,
            description: "The NVMe/TCP target sent something unexpected: \(self)."
        )
    }
}
