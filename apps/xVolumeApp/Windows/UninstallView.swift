//
//  UninstallView.swift
//  Safe step-by-step uninstaller sheet with bilingual localization.
//

import SwiftUI

struct UninstallView: View {
    @ObservedObject var model: AppModel
    let movedToTrash: () -> Void
    @StateObject private var uninstaller: Uninstaller
    @State private var confirming = false
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, movedToTrash: @escaping () -> Void) {
        self.model = model
        self.movedToTrash = movedToTrash
        _uninstaller = StateObject(wrappedValue: Uninstaller(model: model))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(nsImage: AppBrandTheme.appIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 34, height: 34)
                Text(L10n.tr("uninstall.title"))
                    .font(.title2.weight(.semibold))
            }

            if uninstaller.steps.isEmpty {
                explanation
            } else {
                stepList
                if let failure = uninstaller.trashFailure {
                    Text(L10n.fmt("uninstall.trash_failed", failure))
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 0)
            Divider()
            controls
        }
        .padding(20)
        .frame(width: 540, height: 430)
        .confirmationDialog(L10n.tr("uninstall.confirm.title"),
                            isPresented: $confirming, titleVisibility: .visible) {
            Button(L10n.tr("uninstall.confirm.button"), role: .destructive) {
                Task { await uninstaller.run() }
            }
            Button(L10n.tr("common.cancel"), role: .cancel) { }
        } message: {
            Text(L10n.tr("uninstall.confirm.message"))
        }
    }

    private var explanation: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(L10n.tr("uninstall.item.unmount"), systemImage: "eject")
            Label(L10n.tr("uninstall.item.secrets"), systemImage: "key")
            Label(L10n.tr("uninstall.item.services"), systemImage: "gearshape")
            Label(L10n.tr("uninstall.item.safe_data"), systemImage: "externaldrive.badge.checkmark")
                .foregroundStyle(.primary)
                .fontWeight(.medium)
            Text(L10n.tr("uninstall.item.trash_note"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 4)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var stepList: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(uninstaller.steps) { step in
                HStack(alignment: .top, spacing: 10) {
                    icon(for: step.outcome).frame(width: 16)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(step.label)
                            .font(.callout.weight(.medium))
                        if let detail = detail(for: step.outcome) {
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(isFailure(step.outcome) ? .orange : .secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer()
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var controls: some View {
        HStack {
            if uninstaller.finished {
                Text(uninstaller.steps.contains(where: { isFailure($0.outcome) })
                     ? L10n.tr("uninstall.status.partial")
                     : L10n.tr("uninstall.status.complete"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if uninstaller.stoppedForVolumes {
                Text(L10n.tr("uninstall.status.stopped"))
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            Spacer()
            Button(L10n.tr("common.close")) { dismiss() }
            if uninstaller.finished {
                Button(L10n.tr("uninstall.action.move_trash")) {
                    Task {
                        guard await uninstaller.moveAppToTrash() else { return }
                        movedToTrash()
                        dismiss()
                    }
                }
                .disabled(uninstaller.trashing)
                .buttonStyle(.borderedProminent)
            } else {
                Button(L10n.tr("uninstall.action.remove_all")) { confirming = true }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(uninstaller.isRunning)
            }
        }
    }

    @ViewBuilder
    private func icon(for outcome: Uninstaller.Outcome) -> some View {
        switch outcome {
        case .pending: Image(systemName: "circle").foregroundStyle(.tertiary)
        case .running: ProgressView().controlSize(.small)
        case .done:    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed:  Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .skipped: Image(systemName: "minus.circle").foregroundStyle(.tertiary)
        }
    }

    private func detail(for outcome: Uninstaller.Outcome) -> String? {
        switch outcome {
        case .pending, .running: return nil
        case .done(let what):    return what
        case .failed(let why):   return why
        case .skipped:           return L10n.tr("uninstall.step.skipped")
        }
    }

    private func isFailure(_ outcome: Uninstaller.Outcome) -> Bool {
        if case .failed = outcome { return true }
        return false
    }
}
