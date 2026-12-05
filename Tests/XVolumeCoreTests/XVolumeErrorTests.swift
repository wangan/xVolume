import Foundation
import Testing
@testable import XVolumeCore

@Suite("XVolumeError core classification")
struct XVolumeErrorTests {

    @Test("domain, userInfo keys, and Code raw values remain pinned")
    func constantsAndPinnedCodes() {
        #expect(XVolumeError.domain == "io.wangan.xvolume.ErrorDomain")
        #expect(XVolumeError.senseKey == "io.wangan.xvolume.SenseData")
        #expect(XVolumeError.underlyingKey == "io.wangan.xvolume.Underlying")

        let rawValues = XVolumeError.Code.allCases.map(\.rawValue)
        #expect(Set(rawValues).count == rawValues.count)

        #expect(XVolumeError.Code.unknown.rawValue == 0)
        #expect(XVolumeError.Code.cannotConnect.rawValue == 10)
        #expect(XVolumeError.Code.connectionLost.rawValue == 11)
        #expect(XVolumeError.Code.targetRequestedLogout.rawValue == 12)
        #expect(XVolumeError.Code.redirected.rawValue == 13)
        #expect(XVolumeError.Code.authenticationFailed.rawValue == 20)
        #expect(XVolumeError.Code.loginRejected.rawValue == 21)
        #expect(XVolumeError.Code.negotiationFailed.rawValue == 22)
        #expect(XVolumeError.Code.sessionNotActive.rawValue == 30)
        #expect(XVolumeError.Code.sessionLoggedOut.rawValue == 31)
        #expect(XVolumeError.Code.recoveryExhausted.rawValue == 32)
        #expect(XVolumeError.Code.taskTimedOut.rawValue == 33)
        #expect(XVolumeError.Code.taskRejected.rawValue == 34)
        #expect(XVolumeError.Code.uncertainWriteOutcome.rawValue == 35)
        #expect(XVolumeError.Code.deviceNotReady.rawValue == 40)
        #expect(XVolumeError.Code.misalignedIO.rawValue == 41)
        #expect(XVolumeError.Code.outOfRange.rawValue == 42)
        #expect(XVolumeError.Code.checkCondition.rawValue == 43)
        #expect(XVolumeError.Code.nvmeStatus.rawValue == 44)
        #expect(XVolumeError.Code.protocolViolation.rawValue == 50)
        #expect(XVolumeError.Code.daemonInternal.rawValue == 60)
    }

    @Test("XVolumeErrorConvertible plugins control domain classification, sense, and recovery")
    func convertibleProtocolDispatch() {
        struct PluginError: XVolumeErrorConvertible {
            let tag: String
            func classifyForXVolume(identity: XVolumeError.LoginIdentity?) -> XVolumeError.Classification {
                XVolumeError.Classification(
                    code: .nvmeStatus,
                    description: "Plugin failure (\(tag)).",
                    recovery: XVolumeError.presentedDescription(identity) + "Check target ACL.",
                    sense: "sct 0x01 sc 0x84"
                )
            }
        }

        let identity = XVolumeError.LoginIdentity(
            initiatorName: "nqn.2014-08.org.nvmexpress:uuid:1234",
            chapUser: "bob"
        )
        let err = XVolumeError.nsError(
            from: PluginError(tag: "mock"),
            context: "Connecting",
            presentedAs: identity
        )
        #expect(err.domain == XVolumeError.domain)
        #expect(err.code == XVolumeError.Code.nvmeStatus.rawValue)
        #expect(err.localizedDescription == "Connecting: Plugin failure (mock).")
        #expect(err.localizedRecoverySuggestion?.contains("nqn.2014-08.org.nvmexpress:uuid:1234") == true)
        #expect(err.localizedRecoverySuggestion?.contains("“bob”") == true)
        #expect((err.userInfo[XVolumeError.senseKey] as? String) == "sct 0x01 sc 0x84")
        #expect((err.userInfo[XVolumeError.underlyingKey] as? String)?.contains("PluginError") == true)
    }

    @Test("every SessionError case maps to its expected XVolumeError code and evidence")
    func sessionErrors() {
        let notActive = XVolumeError.nsError(from: SessionError.notActive)
        #expect(notActive.code == XVolumeError.Code.sessionNotActive.rawValue)

        let loggedOut = XVolumeError.nsError(from: SessionError.loggedOut)
        #expect(loggedOut.code == XVolumeError.Code.sessionLoggedOut.rawValue)

        let recovery = XVolumeError.nsError(from: SessionError.recoveryExhausted(lastError: "ECONNRESET"))
        #expect(recovery.code == XVolumeError.Code.recoveryExhausted.rawValue)
        #expect(recovery.localizedDescription.contains("ECONNRESET"))

        let timeout = XVolumeError.nsError(from: SessionError.taskTimedOut)
        #expect(timeout.code == XVolumeError.Code.taskTimedOut.rawValue)

        let cmd = XVolumeError.nsError(from: SessionError.commandFailed(summary: "check", detail: "key=0x05"))
        #expect(cmd.code == XVolumeError.Code.checkCondition.rawValue)
        #expect(cmd.localizedDescription.contains("check"))
        #expect((cmd.userInfo[XVolumeError.senseKey] as? String) == "key=0x05")

        let uncertainKnown = XVolumeError.nsError(from: SessionError.uncertainWriteOutcome(opcode: 0x2A, reason: "eof"))
        #expect(uncertainKnown.code == XVolumeError.Code.uncertainWriteOutcome.rawValue)
        #expect(uncertainKnown.localizedDescription.contains("0x2A"))
        #expect(uncertainKnown.localizedDescription.contains("eof"))

        let uncertainUnknown = XVolumeError.nsError(from: SessionError.uncertainWriteOutcome(opcode: nil, reason: "timeout"))
        #expect(uncertainUnknown.code == XVolumeError.Code.uncertainWriteOutcome.rawValue)
        #expect(uncertainUnknown.localizedDescription.contains("unknown"))
    }

    @Test("every BlockDeviceError case maps to its expected XVolumeError code")
    func blockDeviceErrors() {
        #expect(XVolumeError.nsError(from: BlockDeviceError.notReady).code == XVolumeError.Code.deviceNotReady.rawValue)
        #expect(XVolumeError.nsError(from: BlockDeviceError.misaligned(offset: 1, length: 2, blockSize: 512)).code == XVolumeError.Code.misalignedIO.rawValue)
        #expect(XVolumeError.nsError(from: BlockDeviceError.outOfRange(lba: 1, blocks: 2, capacity: 3)).code == XVolumeError.Code.outOfRange.rawValue)
        #expect(XVolumeError.nsError(from: BlockDeviceError.invalidGeometry(blockSize: 0, blockCount: 0, reason: "zero")).code == XVolumeError.Code.deviceNotReady.rawValue)
        #expect(XVolumeError.nsError(from: BlockDeviceError.unmapNotSupported).code == XVolumeError.Code.checkCondition.rawValue)
        #expect(XVolumeError.nsError(from: BlockDeviceError.operationTimedOut("write")).code == XVolumeError.Code.taskTimedOut.rawValue)
        #expect(XVolumeError.nsError(from: BlockDeviceError.shortTransfer(expected: 512, actual: 128)).code == XVolumeError.Code.protocolViolation.rawValue)
    }

    @Test("TransportError, DeadlineError, LocalizedError, and unknown errors map properly")
    func transportDeadlineAndFallbacks() {
        let closed = XVolumeError.nsError(from: TransportError.closed)
        #expect(closed.code == XVolumeError.Code.connectionLost.rawValue)

        let connectFailed = XVolumeError.nsError(
            from: TransportError.connectFailed("refused"),
            presentedAs: XVolumeError.LoginIdentity(initiatorName: "iqn.2026-11.io.wangan.xvolume:mac", chapUser: nil)
        )
        #expect(connectFailed.code == XVolumeError.Code.cannotConnect.rawValue)
        #expect(!(connectFailed.localizedRecoverySuggestion ?? "").contains("iqn."))
        #expect(!connectFailed.localizedDescription.contains("iqn."))

        let iface = XVolumeError.nsError(
            from: TransportError.interfaceUnavailable(name: "en18", reason: "it is not present")
        )
        #expect(iface.code == XVolumeError.Code.cannotConnect.rawValue)
        #expect(iface.localizedDescription.contains("en18"))
        #expect(iface.localizedDescription.contains("it is not present"))
        #expect(iface.localizedRecoverySuggestion?.contains("Automatic") == true)

        let deadline = XVolumeError.nsError(
            from: DeadlineError.timedOut,
            context: "Connecting to iqn.2026-11.io.wangan.xvolume:disk0"
        )
        #expect(deadline.code == XVolumeError.Code.cannotConnect.rawValue)
        #expect(deadline.localizedDescription
                == "Connecting to iqn.2026-11.io.wangan.xvolume:disk0: The target did not answer in time.")
        #expect(deadline.localizedRecoverySuggestion
                == "Check that the storage device is powered on and that this Mac can reach it.")

        struct CustomLocalized: LocalizedError {
            var errorDescription: String? { "Custom localized failure" }
            var recoverySuggestion: String? { "Try restarting the target." }
        }
        let localized = XVolumeError.nsError(from: CustomLocalized())
        #expect(localized.code == XVolumeError.Code.daemonInternal.rawValue)
        #expect(localized.localizedDescription == "Custom localized failure")
        #expect(localized.localizedRecoverySuggestion == "Try restarting the target.")

        struct Odd: Error { let detail = "something new" }
        let odd = XVolumeError.nsError(from: Odd())
        #expect(odd.domain == XVolumeError.domain)
        #expect(odd.code == XVolumeError.Code.daemonInternal.rawValue)
        #expect((odd.userInfo[XVolumeError.underlyingKey] as? String)?.contains("Odd") == true)
    }

    @Test("presentedDescription formats identity with and without CHAP")
    func presentedDescriptionFormatting() {
        #expect(XVolumeError.presentedDescription(nil) == "")
        let withoutCHAP = XVolumeError.presentedDescription(
            XVolumeError.LoginIdentity(initiatorName: "iqn.2026-11.io.wangan.xvolume:mac", chapUser: nil)
        )
        #expect(withoutCHAP.contains("iqn.2026-11.io.wangan.xvolume:mac"))
        #expect(withoutCHAP.contains("without CHAP"))

        let withCHAP = XVolumeError.presentedDescription(
            XVolumeError.LoginIdentity(initiatorName: "iqn.2026-11.io.wangan.xvolume:mac", chapUser: "alice")
        )
        #expect(withCHAP.contains("iqn.2026-11.io.wangan.xvolume:mac"))
        #expect(withCHAP.contains("with CHAP user “alice”"))
    }
}
