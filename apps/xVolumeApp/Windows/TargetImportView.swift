//
//  TargetImportView.swift
//  Read-only import wizard for loading target configurations from a targets.json file into xVolume.
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers
import XVolumeCore

struct TargetImportView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    private static let maxImportFileBytes = 4 * 1024 * 1024

    @State private var selectedFileURL: URL?
    @State private var selectedData: Data?
    @State private var report: TargetImportReport?
    @State private var isLoading = false
    @State private var isImporting = false
    @State private var didImport = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()

            Group {
                if isLoading {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text(L10n.tr("import.loading"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 32))
                            .foregroundStyle(.orange)
                        Text(errorMessage)
                            .font(.callout)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: 440)
                        HStack(spacing: 10) {
                            Button(L10n.tr("import.action.change_file")) {
                                chooseSourceFile()
                            }
                            .buttonStyle(.bordered)
                            if selectedData != nil {
                                Button(L10n.tr("common.recheck")) {
                                    Task { await loadPreview() }
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(24)
                } else if let report {
                    reportBody(report)
                } else {
                    ContentUnavailableView {
                        Label(L10n.tr("import.choose.title"), systemImage: "doc.badge.plus")
                    } description: {
                        Text(L10n.tr("import.choose.description"))
                    } actions: {
                        Button(L10n.tr("import.action.choose_file")) {
                            chooseSourceFile()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AppBrandTheme.accent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }

            Divider()
            footer
        }
        .frame(width: 560, height: 480)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "square.and.arrow.down.on.square.fill")
                .font(.title2)
                .foregroundStyle(AppBrandTheme.accent)
                .frame(width: 40, height: 40)
                .background(AppBrandTheme.accent.opacity(0.14),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.tr("import.title"))
                    .font(.title3.weight(.semibold))
                Text(L10n.tr("import.subtitle"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(18)
    }

    @ViewBuilder
    private func reportBody(_ report: TargetImportReport) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                summaryBanner(report)

                if let filePath = selectedFileURL?.path {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.text")
                            .foregroundStyle(.secondary)
                        Text(filePath)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                        if !didImport {
                            Button(L10n.tr("import.action.change_file")) {
                                chooseSourceFile()
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                        }
                    }
                }

                if !report.targetsNeedingCredentials.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "key.fill")
                            .foregroundStyle(.orange)
                        Text(L10n.fmt("import.chap_notice", String(report.targetsNeedingCredentials.count)))
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.11),
                                in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }

                if !report.importedTargets.isEmpty {
                    sectionList(
                        title: didImport ? L10n.tr("import.section.imported")
                                         : L10n.tr("import.section.to_import"),
                        items: report.importedTargets,
                        skipped: false
                    )
                }

                if !report.skippedTargets.isEmpty {
                    sectionList(
                        title: L10n.tr("import.section.skipped"),
                        items: report.skippedTargets,
                        skipped: true
                    )
                }

                Label(L10n.tr("import.readonly_footer"), systemImage: "lock.shield")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
            }
            .padding(18)
        }
    }

    private func summaryBanner(_ report: TargetImportReport) -> some View {
        let icon: String
        let tint: Color
        let text: String
        if didImport {
            icon = "checkmark.circle.fill"
            tint = .green
            text = L10n.fmt("import.summary.done", String(report.importedCount), String(report.skippedCount))
        } else if report.importedCount == 0 {
            icon = "checkmark.circle"
            tint = .secondary
            text = L10n.fmt("import.summary.all_imported", String(report.skippedCount))
        } else {
            icon = "arrow.down.circle.fill"
            tint = AppBrandTheme.accent
            text = L10n.fmt("import.summary.ready", String(report.importedCount), String(report.skippedCount))
        }

        return HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(tint)
            Text(text)
                .font(.callout.weight(.medium))
            Spacer(minLength: 0)
        }
        .padding(11)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func sectionList(title: String, items: [TargetImportSummary], skipped: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(item.displayName)
                                .font(.callout.weight(.medium))
                                .foregroundStyle(skipped ? .secondary : .primary)
                            ProtocolBadge(kind: item.protocolKind)
                            if item.needsCredentialReentry && !skipped {
                                PolicyChip(label: L10n.tr("import.badge.needs_chap"),
                                           systemImage: "key.fill",
                                           tint: .orange)
                            }
                            if skipped {
                                PolicyChip(label: L10n.tr("import.badge.skipped"),
                                           systemImage: "minus.circle",
                                           tint: .secondary)
                            }
                        }
                        Text("\(item.host):\(item.port) · \(item.protocolKind.isNVMe ? "NSID" : "LUN") \(item.lun) · \(item.targetIQN)")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(nsColor: .controlBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
                )
            }
        }
    }

    private var footer: some View {
        HStack {
            Spacer()
            if didImport {
                Button(L10n.tr("import.action.done")) { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .tint(AppBrandTheme.accent)
                    .keyboardShortcut(.defaultAction)
            } else {
                Button(L10n.tr("common.close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)

                if let report, report.sourceExists, report.importedCount > 0 {
                    Button {
                        Task { await runImport() }
                    } label: {
                        HStack(spacing: 6) {
                            if isImporting { ProgressView().controlSize(.mini) }
                            Text(isImporting
                                 ? L10n.tr("import.action.importing")
                                 : L10n.fmt("import.action.import_now", String(report.importedCount)))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppBrandTheme.accent)
                    .disabled(isImporting)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func chooseSourceFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values.isRegularFile == false {
                selectedFileURL = url
                selectedData = nil
                report = nil
                errorMessage = POSIXError(.EINVAL).localizedDescription
                return
            }
            if let size = values.fileSize, size > Self.maxImportFileBytes {
                selectedFileURL = url
                selectedData = nil
                report = nil
                errorMessage = L10n.tr("import.error.file_too_large")
                return
            }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: Self.maxImportFileBytes + 1) ?? Data()
            guard data.count <= Self.maxImportFileBytes else {
                selectedFileURL = url
                selectedData = nil
                report = nil
                errorMessage = L10n.tr("import.error.file_too_large")
                return
            }
            selectedFileURL = url
            selectedData = data
            didImport = false
            Task { await loadPreview() }
        } catch {
            selectedFileURL = url
            selectedData = nil
            report = nil
            errorMessage = error.localizedDescription
        }
    }

    private func loadPreview() async {
        guard let data = selectedData else { return }
        isLoading = true
        errorMessage = nil
        do {
            report = try await DaemonConnection.previewTargetImport(data: data)
        } catch {
            let ns = error as NSError
            errorMessage = [ns.localizedDescription, ns.localizedRecoverySuggestion]
                .compactMap { $0 }.joined(separator: "\n\n")
        }
        isLoading = false
    }

    private func runImport() async {
        guard let data = selectedData else { return }
        isImporting = true
        errorMessage = nil
        do {
            report = try await DaemonConnection.importTargets(data: data)
            didImport = true
            await model.refresh()
        } catch {
            let ns = error as NSError
            errorMessage = [ns.localizedDescription, ns.localizedRecoverySuggestion]
                .compactMap { $0 }.joined(separator: "\n\n")
        }
        isImporting = false
    }
}
