import Foundation
import XVolumeCore

/// iSCSI node-name helpers (RFC 3721 / RFC 7143 §4.2.7). An iqn-format name is
/// `iqn.yyyy-mm.reverse.domain:identifier`, lowercase, using only ASCII
/// letters, digits, and `-` `.` `:`. Anything else must be stripped.
public enum IQN {
    /// True if `name` is a syntactically valid iqn/eui node name.
    public static func isValid(_ name: String) -> Bool {
        guard name.count <= 223, !name.isEmpty else { return false }
        if name.hasPrefix("iqn.") {
            let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-.:")
            return name.allSatisfy { allowed.contains($0) }
        }
        if name.hasPrefix("eui.") {
            let hex = name.dropFirst(4)
            return hex.count == 16 && hex.allSatisfy { $0.isHexDigit }
        }
        return false
    }

    /// Sanitize an arbitrary identifier into the `:identifier` tail of an IQN:
    /// lowercase ASCII `[a-z0-9-.]`, spaces/underscores → `-`, non-ASCII
    /// characters (e.g. CJK hostnames) and punctuation dropped.
    public static func sanitizeIdentifier(_ raw: String) -> String {
        var out = ""
        for scalar in raw.lowercased().unicodeScalars {
            let v = scalar.value
            if (v >= 0x61 && v <= 0x7A) || (v >= 0x30 && v <= 0x39) || v == 0x2D || v == 0x2E {
                out.unicodeScalars.append(scalar)
            } else if v == 0x20 || v == 0x5F {
                out.append("-")
            }
            // else: drop non-ASCII characters, parentheses, punctuation, etc.
        }
        // Collapse repeats and trim separators.
        while out.contains("--") { out = out.replacingOccurrences(of: "--", with: "-") }
        let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        return trimmed.isEmpty ? "host" : trimmed
    }

    /// True for an NVMe Qualified Name. iSCSI names begin `iqn.`, `eui.` or
    /// `naa.` and NQNs begin `nqn.`, so a target's name alone says which
    /// protocol it speaks — the one discriminator the daemon, the app and
    /// the extension all use, and nothing is stored to say it twice.
    public static func isNQN(_ name: String) -> Bool {
        VolumeProtocolKind.infer(targetName: name).isNVMe
    }

    /// A default initiator name for this host, guaranteed valid.
    ///
    /// The naming authority must be a domain the author owns on the given
    /// date (RFC 3721 §1.1); com.example is reserved for documentation and
    /// must never appear on the wire.
    public static func defaultInitiatorName(
        naming reverseDomain: String = "io.wangan.xvolume",
        date: String = "2026-11",
        hostIdentifier: String
    ) -> String {
        let prefix = "iqn.\(date).\(reverseDomain):"
        let maxTail = max(1, 223 - prefix.count)
        let rawTail = sanitizeIdentifier(hostIdentifier)
        let capped = String(rawTail.prefix(maxTail)).trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        let tail = capped.isEmpty ? "host" : capped
        return prefix + tail
    }
}
