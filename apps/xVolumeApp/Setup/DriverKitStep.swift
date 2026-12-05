//
//  DriverKitStep.swift
//  Setup step + global storage backend preference + Diagnostics panel for
//  xVolume's DriverKit virtual SCSI HBA (`io.wangan.xvolume.dext`).
//

import AppKit
import Foundation
import SwiftUI
import XVolumeCore

/// Persists the app's default storage backend preference (`.auto` = DriverKit
/// first with automatic FSKit fallback).
enum StorageBackendPreferences {
    static let defaultsKey = "XVolumePreferredStorageBackend"

    static var globalDefault: StorageBackendPreference {
        get {
            guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
                  let parsed = StorageBackendPreference(rawValue: raw) else {
                return .auto
            }
            return parsed
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
        }
    }

    static func effectivePreference(for target: TargetRecordView) -> StorageBackendPreference {
        target.preferredBackend ?? globalDefault
    }
}

/// Non-blocking Setup step for DriverKit virtual SCSI HBA.
///
/// When `io.wangan.xvolume.dext.dext` is embedded, this step probes live status
/// through `xvold` (`driverKitStatus`) and automatically submits one activation
/// request per build from `/Applications` so the user never needs the CLI.
@MainActor
final class DriverKitStep: SetupStep, ObservableObject {
    let id = "driverkit"
    var title: String { L10n.tr("setup.step.driverkit.title") }
    var isOptionalAcceleration: Bool { true }

    @Published private(set) var state: StepState = .checking
    @Published private(set) var liveStatus: DriverKitStatus?

    let extensionController: ExtensionController
    private let daemon: DaemonController

    init(daemon: DaemonController, extensionController: ExtensionController = ExtensionController()) {
        self.daemon = daemon
        self.extensionController = extensionController
    }

    var actionLabel: String? {
        guard ExtensionController.isDextEmbedded else { return nil }
        if extensionController.state == .needsUserApproval {
            return L10n.tr("setup.step.driverkit.open_settings")
        }
        if case .actionable = state {
            if let reason = liveStatus?.unavailableReason, reason == .entitlementDenied {
                return L10n.tr("setup.step.driverkit.recheck_or_activate")
            }
            return L10n.tr("setup.step.driverkit.activate")
        }
        return nil
    }

    func check() async {
        guard ExtensionController.isDextEmbedded else {
            liveStatus = nil
            state = .blocked(L10n.tr("setup.step.driverkit.not_embedded"))
            return
        }
        guard daemon.state.isReady else {
            liveStatus = nil
            state = .actionable(L10n.tr("setup.step.driverkit.waiting_daemon"))
            return
        }

        do {
            let status = try await DaemonConnection.driverKitStatus()
            liveStatus = status

            if status.isReadyForAttach || status.activeAttachment != nil {
                extensionController.dextActivated = true
                let modeLabel = status.softwareIOEnabled
                    ? L10n.tr("setup.step.driverkit.mode_software_io")
                    : L10n.tr("setup.step.driverkit.mode_27_2_bounce")
                let authLabel = Self.localizedAuthMode(status.authMode)
                if let active = status.activeAttachment {
                    let disk = active.wholeDiskBSDName ?? "Target 0"
                    state = .satisfied(L10n.fmt("setup.step.driverkit.ready_active", modeLabel, authLabel, disk))
                } else {
                    state = .satisfied(L10n.fmt("setup.step.driverkit.ready", modeLabel, authLabel))
                }
                return
            }

            switch status.unavailableReason {
            case .dextNotLoaded:
                // Auto-submit once per build from /Applications so users never
                // have to run a CLI command to trigger the macOS approval prompt.
                extensionController.autoActivateOnceIfEligible()
                if extensionController.state == .needsUserApproval {
                    state = .actionable(L10n.tr("setup.step.driverkit.awaiting_approval"))
                } else if extensionController.state == .willCompleteAfterReboot {
                    state = .blocked(L10n.tr("setup.step.driverkit.reboot_required"))
                } else if case .failed(let why) = extensionController.state {
                    state = .actionable(L10n.fmt("setup.step.driverkit.activation_failed", why))
                } else {
                    state = .actionable(L10n.tr("setup.step.driverkit.not_loaded"))
                }

            case .entitlementDenied:
                state = .actionable(L10n.fmt("setup.step.driverkit.entitlement_denied", status.authMode))

            case .unsafeControllerConstraints:
                state = .actionable(L10n.tr("setup.step.driverkit.unsafe_constraints"))

            case .unsupportedHostOS:
                state = .blocked(L10n.tr("setup.step.driverkit.unsupported_os"))

            case .dextNotEmbedded:
                state = .blocked(L10n.tr("setup.step.driverkit.not_embedded"))

            case .slotOccupied:
                state = .satisfied(status.diagnosticSummary)

            case .bridgeError, .none:
                state = .actionable(status.diagnosticSummary)
            }
        } catch {
            liveStatus = nil
            state = .actionable(L10n.fmt("setup.step.driverkit.probe_failed", error.localizedDescription))
        }
    }

    func perform() async {
        guard ExtensionController.isDextEmbedded else { return }
        if extensionController.state == .needsUserApproval {
            ExtensionController.openDriverExtensionsSettings()
            return
        }
        let result = await extensionController.activateAndWait()
        if result == .needsUserApproval {
            ExtensionController.openDriverExtensionsSettings()
        }
    }

    static func localizedAuthMode(_ mode: String) -> String {
        switch mode {
        case "team-pinned":
            return L10n.tr("driverkit.auth.team_pinned")
        case "userclient-access":
            return L10n.tr("driverkit.auth.production")
        default:
            return L10n.tr("driverkit.auth.none")
        }
    }
}

/// Live diagnostics box rendered inside Setup → Diagnostics.
struct DriverKitDiagnosticsView: View {
    @ObservedObject var step: DriverKitStep
    @State private var isBusy = false

    var body: some View {
        GroupBox(L10n.tr("setup.diag.driverkit_box")) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    Circle()
                        .fill(indicatorColor)
                        .frame(width: 8, height: 8)
                        .padding(.top, 5)
                    Text(statusHeadline)
                        .font(.callout.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let ver = ExtensionController.embeddedDextVersion {
                        Text("dext v\(ver)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                            .fixedSize()
                    }
                }

                if let s = step.liveStatus {
                    Grid(alignment: .topLeading, horizontalSpacing: 14, verticalSpacing: 5) {
                        GridRow {
                            Text(L10n.tr("setup.diag.dk_auth_mode"))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: true, vertical: false)
                            Text("\(DriverKitStep.localizedAuthMode(s.authMode)) (\(s.authMode))")
                                .font(.caption.monospaced())
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        GridRow {
                            Text(L10n.tr("setup.diag.dk_transfer_mode"))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: true, vertical: false)
                            Text(s.softwareIOEnabled ? "Software I/O (64 KiB, 16 segs)" : "macOS 27.2 Bounce-Safe (4 KiB, 2 segs)")
                                .font(.caption.monospaced())
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        GridRow {
                            Text(L10n.tr("setup.diag.dk_userclient"))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: true, vertical: false)
                            Text(s.userClientOpenable ? "OK (IOServiceOpen)" : (s.unavailableReason?.rawValue ?? "Unavailable"))
                                .font(.caption.monospaced())
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if let stats = s.stats {
                            GridRow {
                                Text(L10n.tr("setup.diag.dk_counters"))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: true, vertical: false)
                                Text("parked=\(stats.parked) fetched=\(stats.fetched) completed=\(stats.completed) inflight=\(stats.inflight) wdFail=\(stats.watchdogFail) trunc=\(stats.truncated) tick=\(stats.watchdogTick)")
                                    .font(.caption2.monospaced())
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .font(.caption)

                    if !s.softwareIOEnabled && s.isReadyForAttach {
                        Text(L10n.tr("setup.diag.dk_27_2_note"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if !step.extensionController.log.isEmpty {
                    Text(step.extensionController.log.trimmingCharacters(in: .whitespacesAndNewlines))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(5)
                        .fixedSize(horizontal: false, vertical: true)
                }

                FlowLayout(spacing: 8, lineSpacing: 8) {
                    Button(L10n.tr("setup.diag.dk_activate")) {
                        isBusy = true
                        Task {
                            _ = await step.extensionController.activateAndWait()
                            await step.check()
                            isBusy = false
                        }
                    }
                    .disabled(isBusy || !ExtensionController.isDextEmbedded)
                    .fixedSize()

                    Button(L10n.tr("setup.diag.dk_deactivate")) {
                        isBusy = true
                        Task {
                            _ = await step.extensionController.deactivateAndWait()
                            await step.check()
                            isBusy = false
                        }
                    }
                    .disabled(isBusy || !ExtensionController.isDextEmbedded)
                    .fixedSize()

                    Button(L10n.tr("setup.step.driverkit.open_settings")) {
                        ExtensionController.openDriverExtensionsSettings()
                    }
                    .fixedSize()
                }
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }

    private var indicatorColor: Color {
        if let s = step.liveStatus, s.isReadyForAttach || s.activeAttachment != nil {
            return .green
        }
        if ExtensionController.isDextEmbedded { return .orange }
        return .secondary
    }

    private var statusHeadline: String {
        if let s = step.liveStatus {
            return s.diagnosticSummary
        }
        return step.state.detail
    }
}
