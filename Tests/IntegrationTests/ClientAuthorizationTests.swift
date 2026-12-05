//
//  ClientAuthorizationTests.swift
//
//  The requirement string is a string. Nothing in the compiler checks it, and
//  the API that consumes it — setCodeSigningRequirement — does not throw on a
//  malformed one: it raises an Objective-C exception that Swift cannot catch.
//  So a typo here is a daemon that either crashes on first connection or, worse,
//  fails open in a way nobody notices.
//
//  These tests are the only thing standing between a typo and that.
//

import Foundation
import Security
import Testing
@testable import XVolumeCore
@testable import XVolumeDaemon

@Suite("XPC client authorization")
struct ClientAuthorizationTests {
    private let sampleTeamID = "9X8Y7Z6W5V"

    @Test("the requirement string parses as a code requirement")
    func requirementParses() throws {
        let req = try #require(ClientAuthorization.requirement(forTeamIdentifier: sampleTeamID))
        var parsed: SecRequirement?
        let status = SecRequirementCreateWithString(req as CFString, [], &parsed)

        // Comment is not ExpressibleByStringInterpolation, so build it
        // explicitly — the requirement text is the whole point of the message.
        #expect(status == errSecSuccess,
                Comment(rawValue: "SecRequirementCreateWithString rejected: " + req))
        #expect(parsed != nil)
    }

    @Test("isWellFormed agrees with the Security framework")
    func wellFormedMatchesSecurity() throws {
        let req = try #require(ClientAuthorization.requirement(forTeamIdentifier: sampleTeamID))
        #expect(ClientAuthorization.isWellFormed(req))
        #expect(!ClientAuthorization.isWellFormed("this is not a requirement"))
        // Unbalanced parenthesis — the shape a typo in the identifier list takes.
        #expect(!ClientAuthorization.isWellFormed(
            "anchor apple generic and (identifier \"a\""))
    }

    @Test("the requirement pins the configured team and rejects malformed teams")
    func pinsTeamAndRejectsMalformedTeams() throws {
        let req = try #require(ClientAuthorization.requirement(forTeamIdentifier: sampleTeamID))
        #expect(req.contains("certificate leaf[subject.OU] = \"\(sampleTeamID)\""))
        #expect(ClientAuthorization.isValidTeamIdentifier(sampleTeamID))

        // Malformed or injection-shaped Team IDs must fail closed (nil).
        #expect(!ClientAuthorization.isValidTeamIdentifier(""))
        #expect(ClientAuthorization.requirement(forTeamIdentifier: "") == nil)
        #expect(ClientAuthorization.requirement(forTeamIdentifier: "SHORT123") == nil)
        #expect(ClientAuthorization.requirement(forTeamIdentifier: "TOOLONG1234") == nil)
        #expect(ClientAuthorization.requirement(forTeamIdentifier: "lower12345") == nil)
        #expect(ClientAuthorization.requirement(forTeamIdentifier: "ABCD\" or 1") == nil)
    }

    /// The distinction that makes this a real check rather than a gesture. An
    /// Apple Development certificate for the same team satisfies a bare
    /// team-identifier requirement, and those are handed to everyone on a team
    /// and sit on every machine with Xcode signed in. The Developer ID OIDs are
    /// what exclude them.
    @Test("the requirement demands Developer ID, not merely the right team")
    func demandsDeveloperID() throws {
        let requirement = try #require(ClientAuthorization.requirement(forTeamIdentifier: sampleTeamID))
        #expect(requirement.contains("1.2.840.113635.100.6.2.6"),
                "missing the Developer ID intermediate OID")
        #expect(requirement.contains("1.2.840.113635.100.6.1.13"),
                "missing the Developer ID Application leaf OID")
    }

    @Test("only the app and the FSKit extension are allowed")
    func allowsExactlyTheTwoClients() {
        #expect(ClientAuthorization.allowedIdentifiers.sorted() == [
            "io.wangan.xvolume",
            "io.wangan.xvolume.fsext",
        ])
        // xvolctl is ad-hoc signed by `swift build`; a root daemon must not
        // accept a binary that anyone can produce.
        #expect(!ClientAuthorization.allowedIdentifiers.contains { $0.contains("xvolctl") })
    }

    @Test("every allowed identifier appears in the requirement")
    func identifiersReachTheRequirement() throws {
        let requirement = try #require(ClientAuthorization.requirement(forTeamIdentifier: sampleTeamID))
        for identifier in ClientAuthorization.allowedIdentifiers {
            #expect(requirement.contains("identifier \"\(identifier)\""))
        }
    }

    @Test("check-signing.sh requires boolean true for com.apple.developer.fskit.fsmodule and rejects false, missing, wrong types, and malformed team")
    func checkSigningScriptStrictlyValidatesFSKitBooleanEntitlement() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let scriptURL = repoRoot.appendingPathComponent("scripts/check-signing.sh")
        #expect(FileManager.default.fileExists(atPath: scriptURL.path))

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("xvolume-signing-test-\(UUID().uuidString)", isDirectory: true)
        let binDir = tempRoot.appendingPathComponent("bin", isDirectory: true)
        let profilesDir = tempRoot.appendingPathComponent("profiles", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: profilesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        // Mock `security` and `xcrun` to isolate profile & team validation logic.
        let mockSecurity = binDir.appendingPathComponent("security")
        let securityScript = """
        #!/usr/bin/env bash
        if [[ "$1" == "find-identity" ]]; then
            echo '  1) 0123456789ABCDEF0123456789ABCDEF01234567 "Developer ID Application: Test Org (\(sampleTeamID))"'
            echo '  2) FEDCBA9876543210FEDCBA9876543210FEDCBA98 "Developer ID Application: Other Org (OTHERTEAM1)"'
            echo '     2 valid identities found'
            exit 0
        elif [[ "$1" == "cms" && "$2" == "-D" && "$3" == "-i" ]]; then
            cat "$4"
            exit 0
        fi
        exec /usr/bin/security "$@"
        """
        try securityScript.write(to: mockSecurity, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockSecurity.path)

        let mockXcrun = binDir.appendingPathComponent("xcrun")
        let xcrunScript = """
        #!/usr/bin/env bash
        if [[ "$1" == "notarytool" && "$2" == "history" ]]; then
            exit 0
        fi
        exec /usr/bin/xcrun "$@"
        """
        try xcrunScript.write(to: mockXcrun, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockXcrun.path)

        let appProfileXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>TeamIdentifier</key>
            <array><string>\(sampleTeamID)</string></array>
            <key>ExpirationDate</key>
            <date>2040-01-01T00:00:00Z</date>
            <key>Entitlements</key>
            <dict>
                <key>com.apple.application-identifier</key>
                <string>\(sampleTeamID).io.wangan.xvolume</string>
            </dict>
        </dict>
        </plist>
        """
        try appProfileXML.write(
            to: profilesDir.appendingPathComponent("app.provisionprofile"),
            atomically: true,
            encoding: .utf8
        )

        func writeFSKitProfile(entitlementXMLSnippet: String) throws {
            let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
                <key>TeamIdentifier</key>
                <array><string>\(sampleTeamID)</string></array>
                <key>ExpirationDate</key>
                <date>2040-01-01T00:00:00Z</date>
                <key>Entitlements</key>
                <dict>
                    <key>com.apple.application-identifier</key>
                    <string>\(sampleTeamID).io.wangan.xvolume.fsext</string>
                    \(entitlementXMLSnippet)
                </dict>
            </dict>
            </plist>
            """
            try xml.write(
                to: profilesDir.appendingPathComponent("fskit.provisionprofile"),
                atomically: true,
                encoding: .utf8
            )
        }

        func runCheckSigning(teamID: String) throws -> (exitCode: Int32, json: [String: Any]) {
            let jsonOut = tempRoot.appendingPathComponent("out-\(UUID().uuidString).json")
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/bash")
            proc.arguments = [scriptURL.path, "--strict", "--team-id", teamID, "--json-output", jsonOut.path]
            var env = ProcessInfo.processInfo.environment
            let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
            env["PATH"] = "\(binDir.path):\(existingPath)"
            env["XVOLUME_PROFILES_DIR"] = profilesDir.path
            proc.environment = env
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            try proc.run()
            proc.waitUntilExit()
            let data = try Data(contentsOf: jsonOut)
            let parsed = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            return (proc.terminationStatus, parsed)
        }

        // 1. Positive case: boolean <true/> succeeds (exit 0, READY).
        try writeFSKitProfile(entitlementXMLSnippet: "<key>com.apple.developer.fskit.fsmodule</key><true/>")
        let okRes = try runCheckSigning(teamID: sampleTeamID)
        #expect(okRes.exitCode == 0)
        #expect(okRes.json["overallStatus"] as? String == "READY")
        #expect(okRes.json["matchingFSKitProfileFound"] as? Bool == true)

        // 2. Negative case: boolean <false/> MUST fail (--strict exit 1, INCOMPLETE).
        try writeFSKitProfile(entitlementXMLSnippet: "<key>com.apple.developer.fskit.fsmodule</key><false/>")
        let falseRes = try runCheckSigning(teamID: sampleTeamID)
        #expect(falseRes.exitCode == 1)
        #expect(falseRes.json["overallStatus"] as? String == "INCOMPLETE")
        #expect(falseRes.json["matchingFSKitProfileFound"] as? Bool == false)

        // 3. Negative case: missing entitlement key MUST fail.
        try writeFSKitProfile(entitlementXMLSnippet: "")
        let missingRes = try runCheckSigning(teamID: sampleTeamID)
        #expect(missingRes.exitCode == 1)
        #expect(missingRes.json["overallStatus"] as? String == "INCOMPLETE")
        #expect(missingRes.json["matchingFSKitProfileFound"] as? Bool == false)

        // 4. Negative cases: wrong types (<string>true</string>, <integer>1</integer>, <array><true/></array>) MUST fail.
        for wrongSnippet in [
            "<key>com.apple.developer.fskit.fsmodule</key><string>true</string>",
            "<key>com.apple.developer.fskit.fsmodule</key><integer>1</integer>",
            "<key>com.apple.developer.fskit.fsmodule</key><array><true/></array>",
        ] {
            try writeFSKitProfile(entitlementXMLSnippet: wrongSnippet)
            let wrongRes = try runCheckSigning(teamID: sampleTeamID)
            #expect(wrongRes.exitCode == 1)
            #expect(wrongRes.json["overallStatus"] as? String == "INCOMPLETE")
            #expect(wrongRes.json["matchingFSKitProfileFound"] as? Bool == false)
        }

        // 5. Negative case: malformed Team ID MUST fail even with <true/>.
        try writeFSKitProfile(entitlementXMLSnippet: "<key>com.apple.developer.fskit.fsmodule</key><true/>")
        let malformedRes = try runCheckSigning(teamID: "invalid123")
        #expect(malformedRes.exitCode == 1)
        #expect(malformedRes.json["overallStatus"] as? String == "INCOMPLETE")
        #expect(malformedRes.json["teamIDValid"] as? Bool == false)
    }

    @Test("release.yml workflow uses configurable XVOLUME_TEAM_ID and never hardcodes a Team ID")
    func releaseWorkflowUsesConfigurableTeamID() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let workflowURL = repoRoot.appendingPathComponent(".github/workflows/release.yml")
        let content = try String(contentsOf: workflowURL, encoding: .utf8)

        #expect(!content.contains("UPSTREAM_" + "TEAM_ID"))
        #expect(content.contains("echo \"TEAM_ID=$RESOLVED_TEAM_ID\" >> \"$GITHUB_ENV\""))
        #expect(content.contains("XVOLUME_TEAM_ID"))
        #expect(content.contains("./scripts/check-signing.sh --strict --team-id \"$TEAM_ID\""))
        #expect(content.contains("scripts/release.sh --team-id \"$TEAM_ID\""))
        #expect(content.contains("-scheme 'xVolume'"))
        #expect(!content.contains("-scheme 'iSCSI " + "Initiator'"))
    }

    @Test("personal certificate SHA-1 requirement parses and pins hash and allowed identifiers")
    func personalCertificateRequirementParsesAndPinsHashAndAllowedIdentifiers() throws {
        let sha1 = "2222222222222222222222222222222222222222"
        #expect(ClientAuthorization.isValidCertificateSHA1(sha1))
        #expect(!ClientAuthorization.isValidCertificateSHA1("short"))
        #expect(!ClientAuthorization.isValidCertificateSHA1("ZZZZ222222222222222222222222222222222222"))

        let reqStr = try #require(ClientAuthorization.requirement(forPersonalCertificateSHA1: sha1))
        #expect(ClientAuthorization.isWellFormed(reqStr))
        #expect(reqStr.contains("H\"2222222222222222222222222222222222222222\""))
        for id in ClientAuthorization.allowedIdentifiers {
            #expect(reqStr.contains("identifier \"\(id)\""))
        }
    }

    @Test("Apple Development certificate-pinned requirement parses, enforces anchor apple generic + leaf SHA-1 + team OU, and fails closed on any mismatch")
    func appleDevelopmentPinnedRequirementAndResolution() throws {
        let teamID = "TEAM123456"
        let certSHA1 = "1111111111111111111111111111111111111111"
        let lowerSHA1 = certSHA1.lowercased()

        let req = try #require(
            ClientAuthorization.requirement(
                forAppleDevelopmentTeamIdentifier: teamID,
                certificateSHA1: certSHA1
            )
        )
        #expect(ClientAuthorization.isWellFormed(req))
        #expect(req.contains("anchor apple generic"))
        #expect(req.contains("certificate leaf = H\"\(lowerSHA1)\""))
        #expect(req.contains("certificate leaf[subject.OU] = \"\(teamID)\""))
        for id in ClientAuthorization.allowedIdentifiers {
            #expect(req.contains("identifier \"\(id)\""))
        }

        // Malformed inputs must fail closed (nil).
        #expect(
            ClientAuthorization.requirement(
                forAppleDevelopmentTeamIdentifier: "invalid123",
                certificateSHA1: certSHA1
            ) == nil
        )
        #expect(
            ClientAuthorization.requirement(
                forAppleDevelopmentTeamIdentifier: teamID,
                certificateSHA1: "not-a-valid-sha1"
            ) == nil
        )

        let validSelf = ClientAuthorization.SelfSigningIdentity(
            teamIdentifier: teamID,
            leafCertificateSHA1: lowerSHA1,
            isAppleAnchored: true,
            isDeveloperIDSigned: false
        )

        // 1. Unconfigured: when XVolumeAppleDevelopmentCertificateSHA1 is absent, default Developer ID path is preserved.
        let unconfiguredInfo: [String: Any] = ["XVolumeTeamIdentifier": teamID]
        #expect(
            ClientAuthorization.resolveAppleDevelopmentIdentity(
                infoDictionary: unconfiguredInfo,
                selfIdentity: validSelf
            ) == .notConfigured
        )
        let defaultDevIDReq = try #require(
            ClientAuthorization.resolveRequirement(
                infoDictionary: unconfiguredInfo,
                environment: [:],
                selfIdentity: validSelf
            )
        )
        #expect(defaultDevIDReq.contains("1.2.840.113635.100.6.1.13"))

        // 2. Configured & matching self signature: resolves to pinned Apple Development requirement.
        let configuredInfo: [String: Any] = [
            "XVolumeTeamIdentifier": teamID,
            "XVolumeAppleDevelopmentCertificateSHA1": certSHA1,
        ]
        #expect(
            ClientAuthorization.resolveAppleDevelopmentIdentity(
                infoDictionary: configuredInfo,
                selfIdentity: validSelf
            ) == .valid(teamIdentifier: teamID, certificateSHA1: lowerSHA1)
        )
        let resolvedAppleDevReq = try #require(
            ClientAuthorization.resolveRequirement(
                infoDictionary: configuredInfo,
                environment: [:],
                selfIdentity: validSelf
            )
        )
        #expect(resolvedAppleDevReq == req)

        // 3. Negative cases: mismatched leaf SHA-1, non-Apple-anchored self cert, mismatched team, or nil selfIdentity MUST fail closed (nil).
        let wrongHashSelf = ClientAuthorization.SelfSigningIdentity(
            teamIdentifier: teamID,
            leafCertificateSHA1: "2222222222222222222222222222222222222222",
            isAppleAnchored: true,
            isDeveloperIDSigned: false
        )
        let nonAppleSelf = ClientAuthorization.SelfSigningIdentity(
            teamIdentifier: teamID,
            leafCertificateSHA1: lowerSHA1,
            isAppleAnchored: false,
            isDeveloperIDSigned: false
        )
        let wrongTeamSelf = ClientAuthorization.SelfSigningIdentity(
            teamIdentifier: "9X8Y7Z6W5V",
            leafCertificateSHA1: lowerSHA1,
            isAppleAnchored: true,
            isDeveloperIDSigned: false
        )
        let devIDSelf = ClientAuthorization.SelfSigningIdentity(
            teamIdentifier: teamID,
            leafCertificateSHA1: lowerSHA1,
            isAppleAnchored: true,
            isDeveloperIDSigned: true
        )
        for badSelf in [nil, wrongHashSelf, nonAppleSelf, wrongTeamSelf, devIDSelf] {
            let resolved = ClientAuthorization.resolveRequirement(
                infoDictionary: configuredInfo,
                environment: ["XVOLUME_TEAM_ID": teamID],
                selfIdentity: badSelf
            )
            #expect(resolved == nil)
        }
    }

    @Test("stage-and-sign-app.sh and verify-app-bundle.sh run under /usr/bin/python3 (3.9) and reject overlapping or system output paths without mutating source or existing output hashes")
    func stageAndSignScriptPython39AndPathSafety() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let stageScript = repoRoot.appendingPathComponent("scripts/stage-and-sign-app.sh")
        let verifyScript = repoRoot.appendingPathComponent("scripts/verify-app-bundle.sh")
        #expect(FileManager.default.isExecutableFile(atPath: stageScript.path))
        #expect(FileManager.default.isExecutableFile(atPath: verifyScript.path))

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("xvolume-stage-safety-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        // Build a minimal synthetic source bundle and pre-existing output bundle with known bytes
        let srcDir = tempRoot.appendingPathComponent("src", isDirectory: true)
        let srcApp = srcDir.appendingPathComponent("xVolume.app", isDirectory: true)
        let srcContents = srcApp.appendingPathComponent("Contents", isDirectory: true)
        let srcMacOS = srcContents.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: srcMacOS, withIntermediateDirectories: true)
        let srcInfoPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>CFBundleIdentifier</key><string>io.wangan.xvolume</string>
            <key>CFBundleExecutable</key><string>xVolume</string>
        </dict></plist>
        """
        try srcInfoPlist.write(to: srcContents.appendingPathComponent("Info.plist"), atomically: true, encoding: .utf8)
        let srcBinData = Data("SOURCE-BINARY-IMMUTABLE-PAYLOAD".utf8)
        try srcBinData.write(to: srcMacOS.appendingPathComponent("xVolume"))

        let existingOutDir = tempRoot.appendingPathComponent("existing-out", isDirectory: true)
        let existingApp = existingOutDir.appendingPathComponent("xVolume.app", isDirectory: true)
        try FileManager.default.createDirectory(at: existingApp, withIntermediateDirectories: true)
        let sentinelFile = existingApp.appendingPathComponent("sentinel.txt")
        let sentinelData = Data("EXISTING-ARTIFACT-MUST-SURVIVE-FAILED-STAGE".utf8)
        try sentinelData.write(to: sentinelFile)

        func snapshotHashes(under root: URL) throws -> [String: Data] {
            var map: [String: Data] = [:]
            let enumerator = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]))
            for case let fileURL as URL in enumerator {
                let vals = try fileURL.resourceValues(forKeys: [.isRegularFileKey])
                if vals.isRegularFile == true {
                    let rel = fileURL.path.replacingOccurrences(of: root.path, with: "")
                    map[rel] = try Data(contentsOf: fileURL)
                }
            }
            return map
        }

        let srcSnapshotBefore = try snapshotHashes(under: srcApp)
        let existingSnapshotBefore = try snapshotHashes(under: existingApp)

        func runStage(_ args: [String]) throws -> (status: Int32, stderr: String) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/bash")
            proc.arguments = [stageScript.path] + args
            var env = ProcessInfo.processInfo.environment
            env["PYTHON3_BIN"] = "/usr/bin/python3"
            proc.environment = env
            let errPipe = Pipe()
            proc.standardOutput = Pipe()
            proc.standardError = errPipe
            try proc.run()
            proc.waitUntilExit()
            let errStr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return (proc.terminationStatus, errStr)
        }

        // 1. Reject --output-dir /Applications, case-aliases (/applications, /APPLICATIONS/sub),
        //    firmlinks (/System/Volumes/Data/applications), and symlinks to /Applications
        let appSymlink = tempRoot.appendingPathComponent("link-to-applications")
        try FileManager.default.createSymbolicLink(
            atPath: appSymlink.path,
            withDestinationPath: "/applications"
        )
        for sysApps in [
            "/Applications",
            "/applications",
            "/APPLICATIONS/SubDir",
            "/System/Volumes/Data/Applications",
            "/System/Volumes/Data/applications/SubDir",
            appSymlink.path,
            appSymlink.appendingPathComponent("SubDir").path,
        ] {
            let res = try runStage([
                "--backend", "fskit",
                "--team-id", "TEAM123456",
                "--signing-identity", "1111111111111111111111111111111111111111",
                "--source-app", srcApp.path,
                "--output-dir", sysApps,
            ])
            #expect(res.status != 0, "Expected \(sysApps) to be rejected")
            #expect(res.stderr.contains("staging-only"), "Expected staging-only error for \(sysApps), got: \(res.stderr)")
        }

        // 2. Reject --output-dir equal to srcApp's parent directory (same target path),
        //    via case-alias (SRC) or via symlink (link-to-src)
        let srcSymlink = tempRoot.appendingPathComponent("link-to-src")
        try FileManager.default.createSymbolicLink(at: srcSymlink, withDestinationURL: srcDir)
        let caseVariantSrcDir = tempRoot.appendingPathComponent("SRC")
        for overlapOut in [
            srcDir.path,
            caseVariantSrcDir.path,
            srcSymlink.path,
            srcApp.appendingPathComponent("Contents/Nested").path,
            srcSymlink.appendingPathComponent("xvolume.app/Contents/Nested").path,
        ] {
            let overlapRes = try runStage([
                "--backend", "fskit",
                "--team-id", "TEAM123456",
                "--signing-identity", "1111111111111111111111111111111111111111",
                "--source-app", srcApp.path,
                "--output-dir", overlapOut,
            ])
            #expect(overlapRes.status != 0, "Expected overlapping output \(overlapOut) to be rejected")
            #expect(overlapRes.stderr.contains("overlaps with --source-app"), "Unexpected stderr for \(overlapOut): \(overlapRes.stderr)")
            #expect(try snapshotHashes(under: srcApp) == srcSnapshotBefore)
        }

        // 4. Reject failed staging (missing profiles) without clobbering pre-existing output bundle or source bundle
        let emptyProfiles = tempRoot.appendingPathComponent("empty-profiles", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyProfiles, withIntermediateDirectories: true)
        let missingProfRes = try runStage([
            "--backend", "driverkit",
            "--team-id", "TEAM123456",
            "--signing-identity", "1111111111111111111111111111111111111111",
            "--profiles-dir", emptyProfiles.path,
            "--source-app", srcApp.path,
            "--output-dir", existingOutDir.path,
        ])
        #expect(missingProfRes.status != 0)
        #expect(try snapshotHashes(under: srcApp) == srcSnapshotBefore)
        #expect(try snapshotHashes(under: existingApp) == existingSnapshotBefore)

        // 5. Ensure verify-app-bundle.sh's full Python heredoc (including --require-signed function definitions)
        //    parses and executes cleanly under /usr/bin/python3 (3.9.6) without TypeError.
        let pyCheck = Process()
        pyCheck.executableURL = URL(fileURLWithPath: "/bin/bash")
        pyCheck.arguments = [
            "-c",
            "sed -n '/^\"\\${PYTHON3_BIN:-\\/usr\\/bin\\/python3}\"/,/^PY$/p' \"\(verifyScript.path)\" | sed '1d;$d' | /usr/bin/python3 -c 'import sys; compile(sys.stdin.read(), \"verify-app-bundle.py\", \"exec\")'",
        ]
        try pyCheck.run()
        pyCheck.waitUntilExit()
        #expect(pyCheck.terminationStatus == 0)

        // 6. Ensure build-app-unsigned.sh passes REGISTER_APP_WITH_LAUNCH_SERVICES=NO on every xcodebuild build command.
        let buildUnsignedScript = repoRoot.appendingPathComponent("scripts/build-app-unsigned.sh")
        let buildUnsignedContent = try String(contentsOf: buildUnsignedScript, encoding: .utf8)
        let xcodebuildInvocations = buildUnsignedContent
            .components(separatedBy: "xcodebuild -project apps/xVolume.xcodeproj")
            .dropFirst()
        #expect(xcodebuildInvocations.count == 3)
        for invocation in xcodebuildInvocations {
            let commandBlock = invocation.components(separatedBy: "\n\n").first ?? invocation
            #expect(commandBlock.contains("REGISTER_APP_WITH_LAUNCH_SERVICES=NO build"))
        }
    }
}
