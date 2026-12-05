//
//  NVMeErrorTests.swift
//
//  NVMeKit XVolumeErrorConvertible mappings across XPC.
//

import Foundation
import Testing
@testable import XVolumeCore
@testable import NVMeKit

@Suite("NVMe error mapping across XPC")
struct NVMeErrorTests {

    @Test("NVMeConnectionError maps to expected XVolumeError codes")
    func connectionErrors() {
        let closed = XVolumeError.nsError(from: NVMeConnectionError.closed)
        #expect(closed.domain == XVolumeError.domain)
        #expect(closed.code == XVolumeError.Code.connectionLost.rawValue)

        let lost = XVolumeError.nsError(from: NVMeConnectionError.connectionLost("EPIPE"))
        #expect(lost.code == XVolumeError.Code.connectionLost.rawValue)
        #expect(lost.localizedDescription.contains("EPIPE"))

        let proto = XVolumeError.nsError(from: NVMeConnectionError.protocolError("bad cqe"))
        #expect(proto.code == XVolumeError.Code.protocolViolation.rawValue)
        #expect(proto.localizedDescription.contains("bad cqe"))
    }

    @Test("a Connect refused for the host NQN says what to add on the NAS")
    func nvmeInvalidHostIsActionable() {
        let error = XVolumeError.nsError(from: NVMeBlockDeviceError.nvmeStatus(sct: 1, sc: 0x84, opcode: 0x7F))
        #expect(error.code == XVolumeError.Code.nvmeStatus.rawValue)
        #expect(error.localizedDescription.contains("host NQN"))
        #expect(error.localizedRecoverySuggestion?.contains("allowed hosts") == true)
        #expect((error.userInfo[XVolumeError.senseKey] as? String) == "sct 0x01 sc 0x84 opcode 0x7f")
    }

    @Test("Connect authentication required and invalid parameters give specific guidance")
    func nvmeConnectAuthAndParams() {
        let authReq = XVolumeError.nsError(from: NVMeBlockDeviceError.nvmeStatus(sct: 0x01, sc: 0x91, opcode: 0x7F))
        #expect(authReq.code == XVolumeError.Code.nvmeStatus.rawValue)
        #expect(authReq.localizedDescription.contains("DH-HMAC-CHAP"))
        #expect((authReq.userInfo[XVolumeError.senseKey] as? String) == "sct 0x01 sc 0x91 opcode 0x7f")

        let invalidParams = XVolumeError.nsError(from: NVMeBlockDeviceError.nvmeStatus(sct: 0x01, sc: 0x82, opcode: 0x7F))
        #expect(invalidParams.code == XVolumeError.Code.nvmeStatus.rawValue)
        #expect(invalidParams.localizedDescription.contains("connection parameters"))
    }

    @Test("an invalid namespace ID points at NSIDs starting at 1")
    func nvmeInvalidNamespaceIsActionable() {
        let error = XVolumeError.nsError(from: NVMeBlockDeviceError.nvmeStatus(sct: 0, sc: 0x0B, opcode: 0x06))
        #expect(error.code == XVolumeError.Code.nvmeStatus.rawValue)
        #expect(error.localizedRecoverySuggestion?.contains("start at 1") == true)
    }

    @Test("an unclassified NVMe status still carries its bytes, and namespace not ready maps to deviceNotReady")
    func nvmeGenericStatusCarriesEvidence() {
        let error = XVolumeError.nsError(from: NVMeBlockDeviceError.nvmeStatus(sct: 2, sc: 0x81, opcode: 0x02))
        #expect(error.code == XVolumeError.Code.nvmeStatus.rawValue)
        #expect(error.localizedDescription.contains("0x02/0x81"))
        #expect(error.localizedDescription.contains("opcode 0x02"))
        #expect((error.userInfo[XVolumeError.senseKey] as? String)?.contains("opcode 0x02") == true)

        let notReady = XVolumeError.nsError(from: NVMeBlockDeviceError.nvmeStatus(sct: 0, sc: 0x82, opcode: 0x02))
        #expect(notReady.code == XVolumeError.Code.deviceNotReady.rawValue)
    }

    @Test("NVMeTCPError cases map to protocolViolation in XVolumeError.domain")
    func nvmeTCPErrors() {
        let errors: [NVMeTCPError] = [
            .headerTooShort,
            .pduTooLarge(length: 100, limit: 64),
            .headerDigestMismatch,
            .unknownType(8),
            .malformed("bad pdu"),
        ]
        for tcpErr in errors {
            let nsErr = XVolumeError.nsError(from: tcpErr)
            #expect(nsErr.domain == XVolumeError.domain)
            #expect(nsErr.code == XVolumeError.Code.protocolViolation.rawValue)
            #expect(nsErr.userInfo[XVolumeError.underlyingKey] != nil)
        }
    }
}
