//
//  SetupView.swift
//  Modern card-styled Setup screen with live progress indicator and bilingual copy.
//

import SwiftUI
import XVolumeCore

struct SetupView: View {
    @ObservedObject var setup: SetupCoordinator
    @State private var consentFor: SetupCoordinator.Report?
    @AppStorage(StorageBackendPreferences.defaultsKey)
    private var preferredBackendRaw: String = StorageBackendPreference.auto.rawValue

    private var preferredBackend: Binding<StorageBackendPreference> {
        Binding(
            get: { StorageBackendPreference(rawValue: preferredBackendRaw) ?? .auto },
            set: { preferredBackendRaw = $0.rawValue }
        )
    }

    private var satisfiedCount: Int {
        setup.reports.filter(\.state.isSatisfied).count
    }

    private var totalCount: Int {
        max(setup.reports.count, 1)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            progressHeaderCard
            storageBackendCard

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(setup.reports.enumerated()), id: \.element.id) { index, report in
                    if index > 0 {
                        Divider().padding(.vertical, 10)
                    }
                    row(report)
                }
            }
            .padding(16)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
        .task { await setup.checkAll() }
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await setup.checkAll() }
        }
        .confirmationDialog(
            consentFor?.consentTitle ?? L10n.tr("common.continue"),
            isPresented: Binding(get: { consentFor != nil },
                                 set: { if !$0 { consentFor = nil } }),
            presenting: consentFor
        ) { report in
            Button(report.actionLabel ?? L10n.tr("common.continue")) {
                let id = report.id
                consentFor = nil
                Task { await setup.perform(id) }
            }
            Button(L10n.tr("common.not_now"), role: .cancel) { consentFor = nil }
        } message: { report in
            Text(report.consentPrompt ?? "")
        }
    }

    private var progressHeaderCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                if setup.isChecking {
                    ProgressView().controlSize(.regular)
                        .frame(width: 28, height: 28)
                } else {
                    Image(systemName: setup.isReady ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .font(.title2)
                        .foregroundStyle(setup.isReady ? .green : .orange)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(setup.isReady ? L10n.tr("setup.title.ready")
                                       : L10n.tr("setup.title.pending"))
                        .font(.headline)
                    if !setup.reports.isEmpty {
                        Text(L10n.fmt("setup.progress", String(satisfiedCount), String(setup.reports.count)))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                Button {
                    Task { await setup.checkAll() }
                } label: {
                    Label(L10n.tr("common.recheck"), systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .disabled(setup.isChecking)
            }

            if !setup.reports.isEmpty {
                ProgressView(value: Double(satisfiedCount), total: Double(totalCount))
                    .tint(setup.isReady ? .green : AppBrandTheme.accent)
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder((setup.isReady ? Color.green : AppBrandTheme.accent).opacity(0.22), lineWidth: 1)
        )
    }

    private var storageBackendCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "bolt.shield.fill")
                    .font(.title3)
                    .foregroundStyle(AppBrandTheme.accent)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.tr("setup.backend.title"))
                        .font(.callout.weight(.semibold))
                    Text(backendStatusSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 10)
                backendLivePill
            }

            Picker("", selection: preferredBackend) {
                Text(L10n.tr("backend.pref.auto")).tag(StorageBackendPreference.auto)
                Text(L10n.tr("backend.pref.driverkit")).tag(StorageBackendPreference.driverKitOnly)
                Text(L10n.tr("backend.pref.fskit")).tag(StorageBackendPreference.fskitOnly)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Text(backendPreferenceHint)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var backendStatusSubtitle: String {
        if let status = setup.driverKit.liveStatus, status.isReadyForAttach || status.activeAttachment != nil {
            let mode = status.softwareIOEnabled
                ? L10n.tr("setup.step.driverkit.mode_software_io")
                : L10n.tr("setup.step.driverkit.mode_27_2_bounce")
            return L10n.fmt("setup.backend.dk_active_subtitle", mode)
        }
        return L10n.tr("setup.backend.dk_fallback_subtitle")
    }

    private var backendPreferenceHint: String {
        switch preferredBackend.wrappedValue {
        case .auto:
            return L10n.tr("backend.pref.auto_hint")
        case .driverKitOnly:
            return L10n.tr("backend.pref.driverkit_hint")
        case .fskitOnly:
            return L10n.tr("backend.pref.fskit_hint")
        }
    }

    @ViewBuilder
    private var backendLivePill: some View {
        let dkReady = (setup.driverKit.liveStatus?.isReadyForAttach == true)
            || (setup.driverKit.liveStatus?.activeAttachment != nil)
        Text(dkReady ? L10n.tr("backend.badge.driverkit_ready") : L10n.tr("backend.badge.fskit_fallback"))
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                Capsule(style: .continuous)
                    .fill((dkReady ? AppBrandTheme.accent : Color.orange).opacity(0.16))
            )
            .foregroundStyle(dkReady ? AppBrandTheme.accent : Color.orange)
            .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private func row(_ report: SetupCoordinator.Report) -> some View {
        HStack(alignment: .top, spacing: 12) {
            icon(for: report.state)
                .frame(width: 18)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                Text(report.title)
                    .font(.callout.weight(report.isNext ? .semibold : .medium))
                Text(report.state.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 14)

            if setup.busyStepID == report.id {
                Button {} label: {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(setup.busyLabel ?? L10n.tr("common.working"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(AppBrandTheme.accent)
                .disabled(true)
                .fixedSize()
            } else if report.isNext, let label = report.actionLabel {
                Button(label) {
                    if report.consentPrompt != nil {
                        consentFor = report
                    } else {
                        Task { await setup.perform(report.id) }
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(AppBrandTheme.accent)
                .fixedSize()
            }
        }
    }

    @ViewBuilder
    private func icon(for state: StepState) -> some View {
        switch state {
        case .checking:
            ProgressView().controlSize(.small)
        case .satisfied:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .actionable:
            Image(systemName: "circle.dashed").foregroundStyle(.orange)
        case .blocked:
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        }
    }
}
