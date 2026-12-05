import Foundation
import SystemExtensions

// Standalone DriverKit system extension activator. It never connects to a target
// or opens a user client; storage access lives in the separately signed daemon/CLI.
let extensionID = "io.wangan.xvolume.dext"
let args = CommandLine.arguments
guard args.count == 3, ["activate", "deactivate"].contains(args[1]),
      Bundle.main.bundleIdentifier == "io.wangan.xvolume",
      Bundle.main.bundleURL.deletingLastPathComponent().path == "/Applications" else {
    fputs("Run the installed xVolume DriverKit activator with activate|deactivate and a receipt path.\n", stderr)
    exit(64)
}
let action = args[1]
let receiptURL = URL(fileURLWithPath: args[2])

final class ActivationDelegate: NSObject, OSSystemExtensionRequestDelegate {
    var events: [[String: Any]] = []
    func record(_ event: String, _ detail: [String: Any] = [:]) {
        var entry = detail
        entry["event"] = event
        entry["atUTC"] = ISO8601DateFormatter().string(from: Date())
        events.append(entry)
        let report: [String: Any] = [
            "action": action, "extensionID": extensionID,
            "activator": Bundle.main.bundlePath,
            "pid": ProcessInfo.processInfo.processIdentifier,
            "opensNAS": false, "opensUserClient": false, "events": events,
        ]
        do {
            try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                .write(to: receiptURL, options: .atomic)
        } catch {
            fputs("Cannot write activation receipt: \(error)\n", stderr)
            exit(74)
        }
        print(event)
        fflush(stdout)
    }
    func request(_ request: OSSystemExtensionRequest,
                 actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension replacement: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        // OS-managed upgrades only within our DriverKit extension identifier.
        guard existing.bundleIdentifier == extensionID, replacement.bundleIdentifier == extensionID else {
            record("replacement_refused")
            return .cancel
        }
        record("extension_replacement", ["old": existing.bundleVersion, "new": replacement.bundleVersion])
        return .replace
    }
    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) { record("needs_user_approval") }
    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        record("finished", ["completed": result == .completed, "requiresReboot": result == .willCompleteAfterReboot])
        exit(result == .completed ? 0 : 2)
    }
    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        let e = error as NSError
        record("failed", ["domain": e.domain, "code": e.code, "description": e.localizedDescription])
        exit(1)
    }
}
let delegate = ActivationDelegate()
let request = action == "activate"
    ? OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: extensionID, queue: .main)
    : OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: extensionID, queue: .main)
request.delegate = delegate
delegate.record("submitted")
OSSystemExtensionManager.shared.submitRequest(request)
DispatchQueue.main.asyncAfter(deadline: .now() + 900) {
    delegate.record("wait_expired")
    exit(3)
}
withExtendedLifetime(delegate) { RunLoop.main.run() }
