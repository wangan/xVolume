//
//  FSKitDiagnostics.swift
//  Diagnostics panel for FSKit module registration and enablement state.
//
//  The System Settings switch under General → Login Items & Extensions → File
//  System Extensions can refuse to turn a module on under macOS 26.x
//  (docs/fskit-notes.md:179-186).
//
//  Reading enabledModules.plist by hand answers the question badly: the file is
//  in a foreign group container, it is rewritten by fskit_agent, and the app may
//  not even be allowed to read it. FSClient answers it properly and is the same
//  API the shipping setup flow uses.
//

import Foundation
import FSKit
import SwiftUI

/// What the system thinks of our filesystem module, right now.
enum ModuleState: Equatable {
    /// FSKit does not list the bundle id at all — the appex is not registered.
    case notRegistered
    /// Listed but switched off. This is the state the toggle is supposed to change.
    case registeredDisabled(url: String)
    /// Listed and enabled. `mount -F` can work.
    case enabled(url: String)
    case failed(String)

    var isEnabled: Bool { if case .enabled = self { return true }; return false }

    var summary: String {
        switch self {
        case .notRegistered:
            return "not registered — FSKit does not know this module exists"
        case .registeredDisabled:
            return "registered, DISABLED — this is the gate"
        case .enabled:
            return "registered and ENABLED"
        case .failed(let why):
            return "query failed: \(why)"
        }
    }

    var color: Color {
        switch self {
        case .enabled:            return .green
        case .registeredDisabled: return .orange
        case .notRegistered:      return .secondary
        case .failed:             return .red
        }
    }
}

@MainActor
final class FSKitDiagnostics: ObservableObject {
    static let moduleBundleID = "io.wangan.xvolume.fsext"

    @Published private(set) var state: ModuleState = .notRegistered
    @Published private(set) var allModules: [String] = []
    @Published private(set) var lastChecked: Date?
    /// Result of the fallback enablement write attempt, nil until pressed.
    @Published private(set) var writeReport: FSKitEnablement.Report?

    /// Ask FSKit directly rather than inferring from the settings plist.
    func refresh() async {
        do {
            let modules = try await FSClient.shared.installedExtensions
            allModules = modules
                .map { "\($0.isEnabled ? "on " : "off") \($0.bundleIdentifier)" }
                .sorted()

            if let mine = modules.first(where: { $0.bundleIdentifier == Self.moduleBundleID }) {
                let path = mine.url.path
                state = mine.isEnabled ? .enabled(url: path) : .registeredDisabled(url: path)
            } else {
                state = .notRegistered
            }
        } catch {
            state = .failed(error.localizedDescription)
            allModules = []
        }
        lastChecked = Date()
    }

    /// Take the user to the switch. `openFileSystemExtensionsSettings` is macOS 27
    /// and up; older systems get the URL scheme, which is undocumented and may
    /// dead-end — so fall back to System Settings' root rather than nothing.
    func openSettings() {
        // Reached by selector so this builds against the macOS 26 SDK; see
        // FSKitSettingsLink. Returns false on macOS 26, where the API does not
        // exist, and the URL fallback below runs instead.
        if FSKitSettingsLink.open() { return }
        let candidates = [
            "x-apple.systempreferences:com.apple.LoginItems-Settings.extension",
            "x-apple.systempreferences:com.apple.ExtensionsPreferences",
            "x-apple.systempreferences:",
        ]
        for raw in candidates {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) { return }
        }
    }

    /// Perform the macOS 26.x enablement write from the app's own TCC context.
    ///
    /// The write has only ever been proven from an ssh shell, which inherits the
    /// terminal's grants; a freshly installed app is a different principal
    /// against a foreign group container. Runs off the main actor because a TCC
    /// denial can block on a consent prompt.
    func attemptEnablementWrite() async {
        let report = await Task.detached { FSKitEnablement.enableModule() }.value
        writeReport = report
        // The entry only becomes live once fskitd re-reads it, which needs root,
        // so state will still read "disabled" here. Refresh anyway: if it does
        // flip, that is worth knowing.
        await refresh()
    }
}

/// Diagnostics panel: module state, every installed module for context,
/// and a direct link to System Settings.
struct FSKitDiagnosticsView: View {
    @StateObject private var diagnostics = FSKitDiagnostics()

    var body: some View {
        GroupBox(L10n.tr("setup.diag.fskit_box")) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Circle().fill(diagnostics.state.color).frame(width: 10, height: 10)
                    Text(diagnostics.state.summary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button(L10n.tr("common.recheck")) { Task { await diagnostics.refresh() } }
                        .fixedSize()
                    Button(L10n.tr("setup.diag.open_settings")) { diagnostics.openSettings() }
                        .fixedSize()
                }

                if case .registeredDisabled(let url) = diagnostics.state {
                    Text(url).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                } else if case .enabled(let url) = diagnostics.state {
                    Text(url).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                }

                if !diagnostics.allModules.isEmpty {
                    Divider()
                    Text(L10n.tr("setup.diag.all_modules"))
                        .font(.caption).foregroundStyle(.secondary)
                    Text(diagnostics.allModules.joined(separator: "\n"))
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }

                Divider()

                // Separated from the state display above because it is
                // the only control here that changes anything.
                HStack(spacing: 8) {
                    Text(L10n.tr("setup.diag.fallback_label"))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button(L10n.tr("setup.diag.attempt_write")) {
                        Task { await diagnostics.attemptEnablementWrite() }
                    }
                    .fixedSize()
                }

                if let report = diagnostics.writeReport {
                    Text(report.transcript)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(report.succeeded ? Color.green.opacity(0.12)
                                                     : Color.red.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
            }
            .padding(6)
        }
        .task { await diagnostics.refresh() }
        // Returning from System Settings is the moment the answer changes, so
        // re-check then instead of polling on a timer.
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await diagnostics.refresh() }
        }
    }
}
