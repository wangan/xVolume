//
//  DaemonLog.swift
//  xvold's diagnostics: os.Logger, interleaved with fskitd/launchd/
//  DiskArbitration and retrievable via
//  `log show --predicate 'subsystem == "io.wangan.xvolume"'`.
//  stderr is echoed in parallel — free under launchd, and it is the
//  `swift run xvold` dev loop.
//

import Foundation
import os

public enum DaemonLog {
    public static let subsystem = "io.wangan.xvolume"

    private static let sessionLog = Logger(subsystem: subsystem, category: "session")
    private static let dextLog = Logger(subsystem: subsystem, category: "dext")
    private static let lifecycleLog = Logger(subsystem: subsystem, category: "lifecycle")
    /// Login negotiation, CHAP, and its keychain; its own category so
    /// `--predicate 'category == "auth"'` answers the failing-dialog questions.
    private static let authLog = Logger(subsystem: subsystem, category: "auth")

    /// Everything here is `.public` (os.Logger redacts interpolation by
    /// default, and a log of `<private>` diagnoses nothing). IQNs, hostnames,
    /// and LUN numbers are fine; **CHAP secrets and key material must never
    /// reach these** — there is no redaction to fall back on.
    public static func lifecycle(_ message: String) {
        lifecycleLog.notice("\(message, privacy: .public)")
        echo(message)
    }

    public static func session(_ message: String) {
        sessionLog.notice("\(message, privacy: .public)")
        echo(message)
    }

    public static func dextMessage(_ message: String) {
        dextLog.notice("\(message, privacy: .public)")
        echo("xvold[dext]: \(message)")
    }

    /// High-frequency DriverKit debug telemetry: logged only at `.debug` level
    /// without persisting to disk or echoing to stderr on the hot I/O path.
    public static func dextDebug(_ message: String) {
        dextLog.debug("\(message, privacy: .public)")
    }

    /// Authentication diagnostics: **no secret, no CHAP_R, no challenge
    /// bytes** — names and byte counts only (`LoginConfig.trace` has the
    /// contract).
    public static func auth(_ message: String) {
        authLog.notice("\(message, privacy: .public)")
        echo("xvold: \(message)")
    }

    public static func error(_ message: String) {
        lifecycleLog.error("\(message, privacy: .public)")
        echo(message)
    }

    private static func echo(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}
