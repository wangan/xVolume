//
//  ExtensionController.swift
//  Drives DriverKit dext activation/deactivation via SystemExtensions.framework.
//  Always compiled into xVolume.app; checks at runtime whether
//  `Contents/Library/SystemExtensions/io.wangan.xvolume.dext.dext` is embedded.
//

import AppKit
import Foundation
import SystemExtensions
import os

@MainActor
final class ExtensionController: NSObject, ObservableObject {
    nonisolated static let dextBundleID = "io.wangan.xvolume.dext"
    nonisolated static let dextRelativePath = "Contents/Library/SystemExtensions/io.wangan.xvolume.dext.dext"
    private static let autoActivatedBuildKey = "XVolumeLastAutoActivatedDextBuild"

    enum ActivationState: Equatable {
        case idle
        case submitting
        case needsUserApproval
        case activated
        case deactivated
        case willCompleteAfterReboot
        case failed(String)
    }

    @Published var state: ActivationState = .idle
    @Published var dextActivated = false
    @Published var dextStatus = "Not activated"
    @Published var log = ""

    private let logger = Logger(subsystem: "io.wangan.xvolume.app", category: "sysext")
    private var pendingContinuation: CheckedContinuation<ActivationState, Never>?
    private var pendingActionIsActivation = true

    static var isDextEmbedded: Bool {
        FileManager.default.fileExists(
            atPath: Bundle.main.bundleURL.appendingPathComponent(dextRelativePath).path
        )
    }

    static var embeddedDextVersion: String? {
        let plistURL = Bundle.main.bundleURL
            .appendingPathComponent(dextRelativePath)
            .appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return nil
        }
        return plist["CFBundleVersion"] as? String
    }

    /// Submits a single automatic activation request per installed bundle build
    /// when the app is in `/Applications` and the DriverKit extension is embedded
    /// but not yet loaded in IORegistry — eliminating any CLI activation step.
    func autoActivateOnceIfEligible() {
        guard Self.isDextEmbedded else { return }
        guard Bundle.main.bundleURL.deletingLastPathComponent().path == "/Applications" else { return }
        let buildKey = [
            Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0",
            Self.embeddedDextVersion ?? "0",
        ].joined(separator: "-")
        if UserDefaults.standard.string(forKey: Self.autoActivatedBuildKey) == buildKey {
            return
        }
        UserDefaults.standard.set(buildKey, forKey: Self.autoActivatedBuildKey)
        appendLog("Auto-requesting activation of \(Self.dextBundleID) for build \(buildKey)…")
        activate()
    }

    func toggleDext() {
        dextActivated ? deactivate() : activate()
    }

    func activate() {
        guard Self.isDextEmbedded else {
            state = .failed("DriverKit extension is not embedded in this build.")
            dextStatus = "Not embedded"
            return
        }
        pendingActionIsActivation = true
        state = .submitting
        dextStatus = "Requesting activation…"
        appendLog("Requesting activation of \(Self.dextBundleID)…")
        let request = OSSystemExtensionRequest.activationRequest(
            forExtensionWithIdentifier: Self.dextBundleID,
            queue: .main
        )
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func deactivate() {
        pendingActionIsActivation = false
        state = .submitting
        dextStatus = "Requesting deactivation…"
        appendLog("Requesting deactivation of \(Self.dextBundleID)…")
        let request = OSSystemExtensionRequest.deactivationRequest(
            forExtensionWithIdentifier: Self.dextBundleID,
            queue: .main
        )
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    @discardableResult
    func activateAndWait() async -> ActivationState {
        guard Self.isDextEmbedded else {
            let result = ActivationState.failed("DriverKit extension is not embedded in this build.")
            state = result
            dextStatus = "Not embedded"
            return result
        }
        if let existing = pendingContinuation {
            pendingContinuation = nil
            existing.resume(returning: state)
        }
        return await withCheckedContinuation { continuation in
            pendingContinuation = continuation
            activate()
        }
    }

    @discardableResult
    func deactivateAndWait() async -> ActivationState {
        if let existing = pendingContinuation {
            pendingContinuation = nil
            existing.resume(returning: state)
        }
        return await withCheckedContinuation { continuation in
            pendingContinuation = continuation
            deactivate()
        }
    }

    static func openDriverExtensionsSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.ExtensionsPreferences?extensionPointIdentifier=com.apple.system_extension.driver_extension.extension-point",
            "x-apple.systempreferences:com.apple.LoginItems-Settings.extension",
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension",
        ]
        for raw in candidates {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    private func finishPending(_ result: ActivationState) {
        state = result
        if let continuation = pendingContinuation {
            pendingContinuation = nil
            continuation.resume(returning: result)
        }
    }

    private func appendLog(_ line: String) {
        logger.log("\(line, privacy: .public)")
        log += line + "\n"
    }
}

extension ExtensionController: OSSystemExtensionRequestDelegate {
    nonisolated func request(
        _ request: OSSystemExtensionRequest,
        actionForReplacingExtension existing: OSSystemExtensionProperties,
        withExtension ext: OSSystemExtensionProperties
    ) -> OSSystemExtensionRequest.ReplacementAction {
        guard existing.bundleIdentifier == Self.dextBundleID,
              ext.bundleIdentifier == Self.dextBundleID else {
            return .cancel
        }
        return .replace
    }

    nonisolated func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        Task { @MainActor in
            self.dextStatus = L10n.tr("setup.step.driverkit.awaiting_approval")
            self.appendLog("User approval required in System Settings → General → Login Items & Extensions → Driver Extensions.")
            self.finishPending(.needsUserApproval)
        }
    }

    nonisolated func request(
        _ request: OSSystemExtensionRequest,
        didFinishWithResult result: OSSystemExtensionRequest.Result
    ) {
        let willReboot = (result == .willCompleteAfterReboot)
        Task { @MainActor in
            if willReboot {
                self.dextStatus = L10n.tr("setup.step.driverkit.reboot_required")
                self.appendLog("Completed pending reboot.")
                self.finishPending(.willCompleteAfterReboot)
            } else if self.pendingActionIsActivation {
                self.dextActivated = true
                self.dextStatus = L10n.tr("setup.step.driverkit.activated")
                self.appendLog("Activation finished.")
                self.finishPending(.activated)
            } else {
                self.dextActivated = false
                self.dextStatus = L10n.tr("setup.step.driverkit.deactivated")
                self.appendLog("Deactivation finished.")
                self.finishPending(.deactivated)
            }
        }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFailWithError error: any Error) {
        let ns = error as NSError
        let detail = "domain=\(ns.domain) code=\(ns.code) desc=\(ns.localizedDescription)"
        Task { @MainActor in
            self.dextStatus = ns.localizedDescription
            self.appendLog("Request failed: \(detail)")
            self.finishPending(.failed(ns.localizedDescription))
        }
    }
}
