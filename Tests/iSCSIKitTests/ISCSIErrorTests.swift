//
//  ISCSIErrorTests.swift
//
//  iSCSIKit XVolumeErrorConvertible mappings across XPC.
//

import Foundation
import Testing
@testable import XVolumeCore
@testable import iSCSIKit

@Suite("iSCSI error mapping across XPC")
struct ISCSIErrorTests {

    @Test("a bad secret and an unreachable target are different errors")
    func authIsNotConnectivity() {
        let auth = XVolumeError.nsError(
            from: ConnectionError.loginFailed(.authenticationFailed("CHAP mismatch")))
        let offline = XVolumeError.nsError(
            from: TransportError.connectFailed("Connection refused"))

        #expect(auth.code == XVolumeError.Code.authenticationFailed.rawValue)
        #expect(offline.code == XVolumeError.Code.cannotConnect.rawValue)
        #expect(auth.code != offline.code)
        #expect(auth.localizedRecoverySuggestion?.contains("CHAP") == true)
    }

    @Test("login status 0x02/0x01 is reported as an authentication failure")
    func loginStatusAuthFailureIsNamed() {
        let error = XVolumeError.nsError(
            from: NegotiationError.loginFailed(statusClass: 0x02, statusDetail: 0x01))
        #expect(error.code == XVolumeError.Code.authenticationFailed.rawValue)
        #expect(error.localizedDescription.contains("authenticate"))
        #expect(error.localizedDescription.contains("0x02/0x01"))
        #expect(!error.localizedDescription.lowercased().contains("unauthori"))
    }

    @Test("other login refusals keep their status bytes visible")
    func otherLoginStatusKeepsBytes() {
        let error = XVolumeError.nsError(
            from: NegotiationError.loginFailed(statusClass: 0x01, statusDetail: 0x02))
        #expect(error.code == XVolumeError.Code.loginRejected.rawValue)
        #expect(error.localizedDescription.contains("0x01"))
        #expect(error.localizedDescription.contains("0x02"))
    }

    @Test("login status 0x02/0x02 points at the access list, not the target name")
    func authorizationFailurePointsAtAccessList() {
        let error = XVolumeError.nsError(
            from: NegotiationError.loginFailed(statusClass: 0x02, statusDetail: 0x02))
        #expect(error.code == XVolumeError.Code.loginRejected.rawValue)
        #expect(error.localizedDescription.contains("0x02/0x02"))
        let recovery = error.localizedRecoverySuggestion ?? ""
        #expect(!recovery.contains("target name"))
        #expect(recovery.contains("initiator name"))
        #expect(recovery.contains("address"))
        #expect(recovery.contains("CHAP"))
    }

    @Test("an authorization refusal names the IQN sent and that CHAP was not offered")
    func authorizationFailureNamesIdentityWithoutCHAP() {
        let error = XVolumeError.nsError(
            from: ConnectionError.loginFailed(.loginFailed(statusClass: 0x02, statusDetail: 0x02)),
            presentedAs: XVolumeError.LoginIdentity(initiatorName: "iqn.2026-11.io.wangan.xvolume:mac",
                                                    chapUser: nil))
        let recovery = error.localizedRecoverySuggestion ?? ""
        #expect(recovery.contains("iqn.2026-11.io.wangan.xvolume:mac"))
        #expect(recovery.contains("without CHAP"))
    }

    @Test("an authentication refusal names the CHAP user offered")
    func authenticationFailureNamesCHAPUser() {
        let error = XVolumeError.nsError(
            from: NegotiationError.loginFailed(statusClass: 0x02, statusDetail: 0x01),
            presentedAs: XVolumeError.LoginIdentity(initiatorName: "iqn.2026-11.io.wangan.xvolume:mac",
                                                    chapUser: "example-user"))
        #expect(error.code == XVolumeError.Code.authenticationFailed.rawValue)
        let recovery = error.localizedRecoverySuggestion ?? ""
        #expect(recovery.contains("iqn.2026-11.io.wangan.xvolume:mac"))
        #expect(recovery.contains("“example-user”"))
    }

    @Test("an unmapped CHAP error keeps its own recovery suggestion")
    func unmappedLocalizedErrorKeepsRecovery() {
        let source = CHAP.CredentialError.secretTooShort(label: "CHAP secret", length: 8)
        let error = XVolumeError.nsError(from: source)
        #expect(error.localizedDescription == source.errorDescription)
        #expect(error.localizedRecoverySuggestion == source.recoverySuggestion)
    }

    @Test("a task timeout is distinguishable from a lost connection")
    func timeoutIsNotDisconnection() {
        let timeout = XVolumeError.nsError(from: SessionError.taskTimedOut)
        let lost = XVolumeError.nsError(from: ConnectionError.connectionLost("EPIPE"))
        #expect(timeout.code == XVolumeError.Code.taskTimedOut.rawValue)
        #expect(lost.code == XVolumeError.Code.connectionLost.rawValue)
    }

    @Test("a check condition carries its sense data")
    func checkConditionCarriesSense() throws {
        var bytes = Data(count: 18)
        bytes[0] = 0x70; bytes[2] = 0x03; bytes[12] = 0x11; bytes[13] = 0x00
        let sense = try #require(SenseData(bytes))
        let error = XVolumeError.nsError(from: ISCSIBlockDeviceError.scsiError(status: 0x02, sense: sense))
        #expect(error.code == XVolumeError.Code.checkCondition.rawValue)
        let recorded = try #require(error.userInfo[XVolumeError.senseKey] as? String)
        #expect(recorded.contains("0x03"), "the sense key must survive the crossing")
        #expect(recorded.contains("0x11"))
        #expect(error.localizedDescription.contains("0x02"))
    }

    @Test("every mapped iSCSI error has a non-empty description and XVolumeError domain")
    func everyISCSIErrorIsPresentable() {
        let errors: [Error] = [
            ConnectionError.closed,
            ConnectionError.connectionLost("x"),
            ConnectionError.protocolError("x"),
            ConnectionError.redirected(address: "10.0.0.1", permanent: true),
            ConnectionError.taskRejected(.commandNotSupported),
            ConnectionError.targetRequestedLogout,
            NegotiationError.keyRejected("MaxRecvDataSegmentLength"),
            NegotiationError.invalidValue(key: "k", value: "v"),
            NegotiationError.invalidResult("x"),
            NegotiationError.protocolViolation("x"),
            NegotiationError.authenticationFailed("x"),
        ]
        for error in errors {
            let mapped = XVolumeError.nsError(from: error)
            #expect(mapped.domain == XVolumeError.domain)
            #expect(!mapped.localizedDescription.isEmpty)
            #expect(mapped.userInfo[XVolumeError.underlyingKey] != nil)
        }
    }
}
