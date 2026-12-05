//
//  ClientAuthorization.swift
//  Who is allowed to talk to xvold. A root daemon vending block read/write
//  must refuse everyone else, and `NSXPCConnection.setCodeSigningRequirement`
//  is the mechanism: kernel-checked against the peer's actual signature, not
//  spoofable like an audited pid or a client-supplied bundle id.
//

import CryptoKit
import Foundation
import Security

public enum ClientAuthorization {
    /// Info.plist key carrying the build's Apple Developer Team ID (`$(DEVELOPMENT_TEAM)`).
    public static let teamIdentifierInfoPlistKey = "XVolumeTeamIdentifier"

    /// Info.plist key carrying a 40-hex-character SHA-1 fingerprint of a local
    /// personal self-signed code-signing certificate when built via
    /// `scripts/build-app-personal-signed.sh`.
    public static let personalCertSHA1InfoPlistKey = "XVolumePersonalCertificateSHA1"

    /// Info.plist key carrying a 40-hex-character SHA-1 fingerprint of a specific
    /// Apple Development leaf certificate when explicitly opted in by the local
    /// Apple Development certificate-pinned signing workflow (`scripts/stage-and-sign-app.sh`).
    /// Sealed inside `Contents/Info.plist` under `_CodeSignature/CodeResources`.
    /// Absent in shipping Developer ID builds and default unsigned/personal builds.
    public static let appleDevelopmentCertSHA1InfoPlistKey = "XVolumeAppleDevelopmentCertificateSHA1"

    /// Verified code-signing identity attributes of the running `xvold` binary.
    public struct SelfSigningIdentity: Sendable, Equatable {
        public let teamIdentifier: String?
        public let leafCertificateSHA1: String?
        public let isAppleAnchored: Bool
        public let isDeveloperIDSigned: Bool

        public init(
            teamIdentifier: String?,
            leafCertificateSHA1: String?,
            isAppleAnchored: Bool,
            isDeveloperIDSigned: Bool
        ) {
            self.teamIdentifier = teamIdentifier
            self.leafCertificateSHA1 = leafCertificateSHA1
            self.isAppleAnchored = isAppleAnchored
            self.isDeveloperIDSigned = isDeveloperIDSigned
        }
    }

    /// Outcome of validating an explicit Apple Development certificate pin
    /// (`XVolumeAppleDevelopmentCertificateSHA1`) against the running daemon's
    /// own verified code signature.
    public enum AppleDevelopmentValidationResult: Sendable, Equatable {
        /// `XVolumeAppleDevelopmentCertificateSHA1` is not present in `Info.plist`.
        /// Caller should proceed with default Developer ID / personal resolution.
        case notConfigured
        /// Opt-in pin is present and matches the daemon's own valid Apple-anchored
        /// signature, leaf certificate SHA-1, and Team ID.
        case valid(teamIdentifier: String, certificateSHA1: String)
        /// Opt-in pin is present in `Info.plist`, but validation failed against the
        /// daemon's own signature or team metadata. Caller MUST fail closed (`nil`).
        case invalid(reason: String)
    }

    public static let appBundleIdentifier = "io.wangan.xvolume"
    public static let fskitBundleIdentifier = "io.wangan.xvolume.fsext"

    /// Privilege role assigned to an accepted XPC peer based on its verified
    /// code-signing identifier.
    public enum XPCClientRole: Sendable, Equatable {
        /// Container app (`io.wangan.xvolume`): full management + I/O surface.
        case managementApp
        /// Sandboxed FSKit extension (`io.wangan.xvolume.fsext`):
        /// strictly limited to `XVolumeBackendIOProtocol` (block I/O on configured LUNs).
        case fskitExtension
    }

    /// The only two legitimate clients: the container app and the FSKit
    /// extension. `xvolctl` is deliberately absent — ad-hoc signed dev
    /// tooling; it works in debug builds only (see `authorize`).
    public static let allowedIdentifiers = [
        appBundleIdentifier,
        fskitBundleIdentifier,
    ]

    public static func clientRole(forSigningIdentifier identifier: String?) -> XPCClientRole? {
        switch identifier {
        case appBundleIdentifier: return .managementApp
        case fskitBundleIdentifier: return .fskitExtension
        default: return nil
        }
    }

    /// Returns true if `uid` is root (`0`) or a member of the local macOS
    /// `admin` group (GID 80). Uses reentrant POSIX `getpwuid_r`/`getgrnam_r`
    /// so concurrent XPC listener callbacks never race on static libc buffers.
    public static func isAdminUser(uid: uid_t) -> Bool {
        if uid == 0 { return true }
        var pw = passwd()
        var pwResult: UnsafeMutablePointer<passwd>?
        var pwBuf = [CChar](repeating: 0, count: 4096)
        guard getpwuid_r(uid, &pw, &pwBuf, pwBuf.count, &pwResult) == 0,
              let resolvedPW = pwResult,
              let pwName = resolvedPW.pointee.pw_name else {
            return false
        }

        var adminGID: gid_t = 80
        var gr = group()
        var grResult: UnsafeMutablePointer<group>?
        var grBuf = [CChar](repeating: 0, count: 4096)
        if getgrnam_r("admin", &gr, &grBuf, grBuf.count, &grResult) == 0,
           let resolvedGR = grResult {
            adminGID = resolvedGR.pointee.gr_gid
        }

        if resolvedPW.pointee.pw_gid == adminGID { return true }
        var ngroups: Int32 = 64
        var groups = [Int32](repeating: 0, count: Int(ngroups))
        if getgrouplist(pwName, Int32(resolvedPW.pointee.pw_gid), &groups, &ngroups) == -1, ngroups > 0 {
            groups = [Int32](repeating: 0, count: Int(ngroups))
            _ = getgrouplist(pwName, Int32(resolvedPW.pointee.pw_gid), &groups, &ngroups)
        }
        let count = max(0, min(Int(ngroups), groups.count))
        return groups.prefix(count).contains(Int32(adminGID))
    }

    /// Extracts the kernel-verified code-signing identifier (`kSecCodeInfoIdentifier`)
    /// of an XPC peer strictly from its `auditToken` (no PID-reuse fallback) after
    /// verifying dynamic code validity (`SecCodeCheckValidity`).
    public static func peerSigningIdentifier(for connection: NSXPCConnection) -> String? {
        var guestCode: SecCode?
        let auditSel = NSSelectorFromString("auditToken")
        guard connection.responds(to: auditSel),
              let tokenValue = connection.value(forKey: "auditToken") as? NSValue else {
            return nil
        }
        var tokenSize = 0
        NSGetSizeAndAlignment(tokenValue.objCType, &tokenSize, nil)
        guard tokenSize == MemoryLayout<audit_token_t>.size else {
            return nil
        }
        var token = audit_token_t()
        tokenValue.getValue(&token, size: MemoryLayout<audit_token_t>.size)
        let tokenData = Data(bytes: &token, count: MemoryLayout<audit_token_t>.size)
        let attrs: [String: Any] = [kSecGuestAttributeAudit as String: tokenData]
        guard SecCodeCopyGuestWithAttributes(nil, attrs as CFDictionary, [], &guestCode) == errSecSuccess,
              let code = guestCode else {
            return nil
        }
        #if !DEBUG
        guard SecCodeCheckValidity(code, [], nil) == errSecSuccess else {
            return nil
        }
        #endif
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
              let staticCode else {
            return nil
        }
        var infoCF: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, flags, &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any],
              let identifier = info[kSecCodeInfoIdentifier as String] as? String,
              !identifier.isEmpty else {
            return nil
        }
        return identifier
    }

    /// Refines a verified base requirement to pin the exact bundle signing
    /// identifier for `role`, so the kernel enforces BOTH the signing identity
    /// and the assigned least-privilege XPC role via audit token on every call.
    public static func rolePinnedRequirement(
        baseRequirement: String,
        role: XPCClientRole
    ) -> String? {
        let id: String
        switch role {
        case .managementApp: id = appBundleIdentifier
        case .fskitExtension: id = fskitBundleIdentifier
        }
        let pinned = "(\(baseRequirement)) and identifier \"\(id)\""
        return isWellFormed(pinned) ? pinned : nil
    }

    /// Validates that `teamID` is a canonical 10-character ASCII uppercase
    /// alphanumeric Apple Developer Team Identifier (`[A-Z0-9]{10}`).
    public static func isValidTeamIdentifier(_ teamID: String) -> Bool {
        let trimmed = teamID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 10 else { return false }
        return trimmed.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39) || // 0-9
            (scalar.value >= 0x41 && scalar.value <= 0x5A)    // A-Z
        }
    }

    /// Validates that `sha1Hex` is a canonical 40-character hexadecimal SHA-1
    /// certificate digest (`[0-9a-fA-F]{40}`).
    public static func isValidCertificateSHA1(_ sha1Hex: String) -> Bool {
        let trimmed = sha1Hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 40 else { return false }
        return trimmed.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39) || // 0-9
            (scalar.value >= 0x41 && scalar.value <= 0x46) || // A-F
            (scalar.value >= 0x61 && scalar.value <= 0x66)    // a-f
        }
    }

    /// Inspects the running `xvold` binary's own code signature (`SecCodeCopySelf`)
    /// and returns its verified team identifier, leaf certificate SHA-1 digest,
    /// whether the signature chains to Apple Root CA (`anchor apple generic`),
    /// and whether it carries the Developer ID Application certificate OIDs.
    public static func selfSignedIdentity() -> SelfSigningIdentity? {
        var selfCode: SecCode?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess,
              let selfCode,
              SecCodeCheckValidity(selfCode, [], nil) == errSecSuccess else {
            return nil
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, [], &staticCode) == errSecSuccess,
              let staticCode else {
            return nil
        }
        return selfSignedIdentity(for: staticCode)
    }

    /// Inspects a binary or bundle on disk (`SecStaticCodeCreateWithPath`) and
    /// returns its verified `SelfSigningIdentity` if its static signature is valid.
    public static func selfSignedIdentity(forCodeAt url: URL) -> SelfSigningIdentity? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode,
              SecStaticCodeCheckValidity(staticCode, [], nil) == errSecSuccess else {
            return nil
        }
        return selfSignedIdentity(for: staticCode)
    }

    /// Extracts verified `SelfSigningIdentity` attributes from a validated `SecStaticCode`.
    public static func selfSignedIdentity(for staticCode: SecStaticCode) -> SelfSigningIdentity? {
        var signingInfoCF: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, flags, &signingInfoCF) == errSecSuccess,
              let info = signingInfoCF as? [String: Any] else {
            return nil
        }

        let rawTeamID = (info[kSecCodeInfoTeamIdentifier as String] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let teamID = (rawTeamID?.isEmpty == false) ? rawTeamID : nil

        var leafSHA1: String?
        if let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate],
           let leafCert = certs.first {
            let derData = SecCertificateCopyData(leafCert) as Data
            let digest = Insecure.SHA1.hash(data: derData)
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            if isValidCertificateSHA1(hex) {
                leafSHA1 = hex
            }
        }

        var appleReq: SecRequirement?
        let isAppleAnchored =
            SecRequirementCreateWithString("anchor apple generic" as CFString, [], &appleReq) == errSecSuccess
            && appleReq != nil
            && SecStaticCodeCheckValidity(staticCode, [], appleReq) == errSecSuccess

        let devIDReqString = """
            anchor apple generic \
            and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ \
            and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */
            """
        var devIDReq: SecRequirement?
        let isDeveloperIDSigned =
            SecRequirementCreateWithString(devIDReqString as CFString, [], &devIDReq) == errSecSuccess
            && devIDReq != nil
            && SecStaticCodeCheckValidity(staticCode, [], devIDReq) == errSecSuccess

        return SelfSigningIdentity(
            teamIdentifier: teamID,
            leafCertificateSHA1: leafSHA1,
            isAppleAnchored: isAppleAnchored,
            isDeveloperIDSigned: isDeveloperIDSigned
        )
    }

    /// Reads the Team Identifier embedded in the running `xvold` binary's own
    /// code signature (`kSecCodeInfoTeamIdentifier`). When `xVolume.app`
    /// and its embedded `xvold` are signed by the developer's Developer ID
    /// certificate, this automatically yields the exact Team ID without any
    /// hardcoded constant in source code.
    public static func selfSignedTeamIdentifier() -> String? {
        guard let identity = selfSignedIdentity(),
              let teamID = identity.teamIdentifier,
              isValidTeamIdentifier(teamID) else {
            return nil
        }
        return teamID
    }

    /// Reads the SHA-1 fingerprint of the leaf signing certificate embedded in
    /// the running `xvold` binary's own code signature when signed with a
    /// local personal certificate (no Apple Team ID). Rejects ad-hoc signatures
    /// (which have no certificate chain).
    public static func selfSignedPersonalCertificateSHA1() -> String? {
        guard let identity = selfSignedIdentity() else {
            return nil
        }
        if let teamID = identity.teamIdentifier, !teamID.isEmpty {
            return nil
        }
        guard let sha1Hex = identity.leafCertificateSHA1,
              isValidCertificateSHA1(sha1Hex) else {
            return nil
        }
        return sha1Hex
    }

    /// Validates an explicit Apple Development certificate pin (`XVolumeAppleDevelopmentCertificateSHA1`
    /// in the signed bundle's `Info.plist`) against the running daemon's own verified Apple code signature.
    ///
    /// Rules enforced:
    /// 1. If `XVolumeAppleDevelopmentCertificateSHA1` is absent in `Info.plist`, returns `.notConfigured`
    ///    so shipping Developer ID and local personal-signed builds behave identically to default.
    /// 2. If `XVolumeAppleDevelopmentCertificateSHA1` is present, it MUST be a valid 40-hex SHA-1 digest.
    /// 3. The daemon's own running binary (`selfIdentity`) MUST be validly signed and chained to
    ///    Apple Root CA (`isAppleAnchored == true`), rejecting ad-hoc or self-signed personal certs.
    /// 4. The daemon's own signature MUST carry a valid 10-character `teamIdentifier`,
    ///    and if `XVolumeTeamIdentifier` is also present in `Info.plist`, both must match.
    /// 5. The daemon's own leaf certificate SHA-1 (`selfIdentity.leafCertificateSHA1`) MUST equal
    ///    the pinned `XVolumeAppleDevelopmentCertificateSHA1` digest.
    public static func resolveAppleDevelopmentIdentity(
        bundle: Bundle = .main,
        infoDictionary: [String: Any]? = nil,
        selfIdentity: SelfSigningIdentity? = selfSignedIdentity()
    ) -> AppleDevelopmentValidationResult {
        let dict = infoDictionary ?? bundle.infoDictionary
        guard let rawPinValue = dict?[appleDevelopmentCertSHA1InfoPlistKey] else {
            return .notConfigured
        }
        guard let rawPin = rawPinValue as? String else {
            return .invalid(reason: "\(appleDevelopmentCertSHA1InfoPlistKey) is not a String")
        }
        let pinnedSHA1 = rawPin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard isValidCertificateSHA1(pinnedSHA1) else {
            return .invalid(reason: "\(appleDevelopmentCertSHA1InfoPlistKey) is not a valid 40-hex SHA-1 digest")
        }
        guard let selfIdentity else {
            return .invalid(reason: "running daemon binary has no valid code signature")
        }
        guard selfIdentity.isAppleAnchored else {
            return .invalid(reason: "running daemon binary signature is not anchored to Apple Root CA")
        }
        guard !selfIdentity.isDeveloperIDSigned else {
            return .invalid(reason: "running daemon binary is Developer ID signed and must not use Apple Development pin")
        }
        guard let rawSelfTeam = selfIdentity.teamIdentifier else {
            return .invalid(reason: "running daemon binary signature has no Team Identifier")
        }
        let selfTeam = rawSelfTeam.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidTeamIdentifier(selfTeam) else {
            return .invalid(reason: "running daemon binary Team Identifier '\(selfTeam)' is invalid")
        }
        if let rawPlistTeam = dict?[teamIdentifierInfoPlistKey] {
            guard let plistTeamStr = rawPlistTeam as? String else {
                return .invalid(reason: "\(teamIdentifierInfoPlistKey) is not a String")
            }
            let plistTeam = plistTeamStr.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidTeamIdentifier(plistTeam), plistTeam == selfTeam else {
                return .invalid(reason: "\(teamIdentifierInfoPlistKey) ('\(plistTeam)') does not match daemon signature Team Identifier ('\(selfTeam)')")
            }
        }
        guard let rawSelfLeaf = selfIdentity.leafCertificateSHA1 else {
            return .invalid(reason: "running daemon binary signature has no leaf certificate")
        }
        let selfLeaf = rawSelfLeaf.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard isValidCertificateSHA1(selfLeaf), selfLeaf == pinnedSHA1 else {
            return .invalid(reason: "pinned \(appleDevelopmentCertSHA1InfoPlistKey) ('\(pinnedSHA1)') does not match daemon leaf certificate ('\(selfLeaf)')")
        }
        return .valid(teamIdentifier: selfTeam, certificateSHA1: pinnedSHA1)
    }

    /// Resolves the active Apple Developer Team ID strictly from:
    /// 1. The running binary's own verified Apple-anchored code signature (`selfIdentity`), or
    /// 2. In `#if DEBUG` builds only, the `XVOLUME_TEAM_ID` environment variable.
    ///
    /// Never falls back to unsealed `Info.plist` when `selfIdentity` is nil or
    /// non-Apple-anchored (fail closed).
    public static func resolveTeamIdentifier(
        bundle: Bundle = .main,
        infoDictionary: [String: Any]? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        selfIdentity: SelfSigningIdentity? = selfSignedIdentity()
    ) -> String? {
        if let selfIdentity,
           selfIdentity.isAppleAnchored,
           let signedTeam = selfIdentity.teamIdentifier,
           isValidTeamIdentifier(signedTeam) {
            return signedTeam.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        #if DEBUG
        if selfIdentity == nil,
           let envTeam = environment["XVOLUME_TEAM_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           isValidTeamIdentifier(envTeam) {
            return envTeam
        }
        #endif
        return nil
    }

    /// Resolves a local personal signing certificate SHA-1 fingerprint strictly
    /// from the running binary's own verified non-Apple certificate signature.
    /// Never falls back to unsealed `Info.plist` when `selfIdentity == nil`.
    public static func resolvePersonalCertificateSHA1(
        bundle: Bundle = .main,
        infoDictionary: [String: Any]? = nil,
        selfIdentity: SelfSigningIdentity? = selfSignedIdentity()
    ) -> String? {
        if let selfIdentity,
           !selfIdentity.isAppleAnchored,
           (selfIdentity.teamIdentifier == nil || selfIdentity.teamIdentifier?.isEmpty == true),
           let signedSHA1 = selfIdentity.leafCertificateSHA1,
           isValidCertificateSHA1(signedSHA1) {
            return signedSHA1.lowercased()
        }
        return nil
    }

    /// Builds a Developer ID requirement in canonical `codesign -dr -` form for
    /// a validated 10-character Apple Developer `teamIdentifier`.
    /// The two certificate OIDs are load-bearing: without them an *Apple
    /// Development* certificate for the same team — issued freely — would
    /// satisfy a bare team-identifier check.
    public static func requirement(forTeamIdentifier teamIdentifier: String) -> String? {
        let trimmed = teamIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidTeamIdentifier(trimmed) else { return nil }
        let identifiers = allowedIdentifiers
            .map { "identifier \"\($0)\"" }
            .joined(separator: " or ")
        return """
            anchor apple generic \
            and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ \
            and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ \
            and certificate leaf[subject.OU] = "\(trimmed)" \
            and (\(identifiers))
            """
    }

    /// Builds an explicit, certificate-pinned Apple Development test requirement
    /// in canonical `codesign -dr -` form for a validated 10-character Apple
    /// Developer `teamIdentifier` and a specific 40-hex-character Apple Development
    /// leaf certificate SHA-1 digest (`certificateSHA1`).
    ///
    /// Requires:
    /// 1. `anchor apple generic` (Apple Root CA chain)
    /// 2. `certificate leaf = H"<sha1>"` (exact pinned leaf certificate digest)
    /// 3. `certificate leaf[subject.OU] = "<teamIdentifier>"` (exact team ID)
    /// 4. `identifier "io.wangan.xvolume" or identifier "io.wangan.xvolume.fsext"`
    public static func requirement(
        forAppleDevelopmentTeamIdentifier teamIdentifier: String,
        certificateSHA1: String
    ) -> String? {
        let trimmedTeam = teamIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSHA1 = certificateSHA1.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard isValidTeamIdentifier(trimmedTeam),
              isValidCertificateSHA1(trimmedSHA1) else {
            return nil
        }
        let identifiers = allowedIdentifiers
            .map { "identifier \"\($0)\"" }
            .joined(separator: " or ")
        return """
            anchor apple generic \
            and certificate leaf = H"\(trimmedSHA1)" \
            and certificate leaf[subject.OU] = "\(trimmedTeam)" \
            and (\(identifiers))
            """
    }

    /// Builds a code-signing requirement pinned to a specific local personal
    /// certificate's 40-hex-character SHA-1 digest (`H"<sha1>"`) and the
    /// allowed xVolume bundle identifiers.
    public static func requirement(forPersonalCertificateSHA1 sha1Hex: String) -> String? {
        let trimmed = sha1Hex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard isValidCertificateSHA1(trimmed) else { return nil }
        let identifiers = allowedIdentifiers
            .map { "identifier \"\($0)\"" }
            .joined(separator: " or ")
        return """
            certificate root = H"\(trimmed)" \
            and certificate leaf = H"\(trimmed)" \
            and (\(identifiers))
            """
    }

    /// Resolves the active code-signing requirement for the daemon process.
    /// - If `XVolumeAppleDevelopmentCertificateSHA1` is present in `Info.plist`,
    ///   it MUST validate against the daemon's own Apple-anchored leaf certificate
    ///   and valid Team ID; any mismatch fails closed (`nil`) without
    ///   falling back to Developer ID or personal certificate rules.
    /// - When `selfIdentity == nil`, ALWAYS fails closed (`nil`) without falling
    ///   back to unsealed `Info.plist` keys.
    /// - For a verified personal-signed binary (`!isAppleAnchored`, no Team ID),
    ///   binds directly to its own leaf SHA-1 without consulting `XVolumeTeamIdentifier`.
    public static func resolveRequirement(
        bundle: Bundle = .main,
        infoDictionary: [String: Any]? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        selfIdentity: SelfSigningIdentity? = selfSignedIdentity()
    ) -> String? {
        switch resolveAppleDevelopmentIdentity(
            bundle: bundle,
            infoDictionary: infoDictionary,
            selfIdentity: selfIdentity
        ) {
        case .valid(let teamID, let certSHA1):
            return requirement(forAppleDevelopmentTeamIdentifier: teamID, certificateSHA1: certSHA1)
        case .invalid(let reason):
            DaemonLog.error("refusing every connection: invalid Apple Development pin: \(reason)")
            return nil
        case .notConfigured:
            break
        }
        // Fail closed when the daemon binary itself has no verified signature.
        guard let selfIdentity else {
            return nil
        }
        if selfIdentity.isAppleAnchored {
            if let teamID = selfIdentity.teamIdentifier, isValidTeamIdentifier(teamID) {
                return requirement(forTeamIdentifier: teamID)
            }
            return nil
        }
        if let personalSHA1 = resolvePersonalCertificateSHA1(
            bundle: bundle,
            infoDictionary: infoDictionary,
            selfIdentity: selfIdentity
        ) {
            return requirement(forPersonalCertificateSHA1: personalSHA1)
        }
        return nil
    }

    /// Startup-cached code-signing identity and XPC requirement so runtime
    /// bundle moves or tampering with unsealed `Info.plist` files cannot alter
    /// or break authorization mid-process.
    private static let cachedStartupRequirement: String? = resolveRequirement(
        selfIdentity: selfSignedIdentity()
    )

    /// Requirement resolved once at daemon startup, or `nil` when the binary
    /// has no valid verified code signature.
    public static var requirement: String? {
        cachedStartupRequirement
    }

    /// `setCodeSigningRequirement` raises an uncatchable ObjC exception on a
    /// malformed string; validate first so a bad requirement fails *closed*
    /// (every connection refused) rather than fatally.
    public static func isWellFormed(_ requirement: String) -> Bool {
        var parsed: SecRequirement?
        return SecRequirementCreateWithString(requirement as CFString, [], &parsed) == errSecSuccess
            && parsed != nil
    }

    /// Apply the requirement and determine the peer's least-privilege role and
    /// admin status; `nil` means refuse the connection. Debug builds skip the
    /// code-signing requirement (dev VMs cannot satisfy Developer ID) — gated
    /// at compile time and announced in the log.
    public static func authorizeWithRole(_ connection: NSXPCConnection) -> (role: XPCClientRole, isAdminPeer: Bool)? {
        #if DEBUG
        DaemonLog.error("DEBUG BUILD: accepting an XPC connection WITHOUT a "
                        + "code-signing check. Never ship this binary.")
        let peerID = peerSigningIdentifier(for: connection)
        let role: XPCClientRole = (peerID == fskitBundleIdentifier) ? .fskitExtension : .managementApp
        return (role: role, isAdminPeer: true)
        #else
        guard let requirement = Self.requirement, isWellFormed(requirement) else {
            DaemonLog.error("refusing every connection: no valid verified signing "
                            + "identity or malformed requirement.")
            return nil
        }
        guard let peerID = peerSigningIdentifier(for: connection),
              let role = clientRole(forSigningIdentifier: peerID) else {
            DaemonLog.error("refusing XPC connection: unrecognized peer signing identifier.")
            return nil
        }
        guard let pinnedRequirement = rolePinnedRequirement(baseRequirement: requirement, role: role) else {
            DaemonLog.error("refusing XPC connection: failed to construct role-pinned requirement.")
            return nil
        }
        connection.setCodeSigningRequirement(pinnedRequirement)
        let admin = isAdminUser(uid: connection.effectiveUserIdentifier)
        return (role: role, isAdminPeer: admin)
        #endif
    }

    /// Apply the requirement; false means refuse the connection.
    public static func authorize(_ connection: NSXPCConnection) -> Bool {
        authorizeWithRole(connection) != nil
    }
}
