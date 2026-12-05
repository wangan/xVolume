//
//  MenuBarContent.swift
//  Fast-path popover menu for xVolume.
//

import AppKit
import SwiftUI

struct MenuBarContent: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @State private var copiedIQN = false

    private var statusText: String {
        if !model.isReady {
            return L10n.tr("menubar.status.setup")
        }
        let mounted = model.mountedCount
        if mounted > 0 {
            return L10n.fmt("menubar.status.mounted", String(mounted))
        }
        return L10n.tr("menubar.status.idle")
    }

    private var statusColor: Color {
        if !model.isReady { return .orange }
        return model.mountedCount > 0 ? .green : .secondary
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            brandHeader
            Divider()

            if !model.isReady {
                setupBanner
                Divider()
            }

            if model.rows.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: AppBrandTheme.menuBarIdleSymbol)
                        .font(.title3)
                        .foregroundStyle(.tertiary)
                    Text(model.isReady ? L10n.tr("menubar.empty.ready")
                                       : L10n.tr("menubar.empty.not_ready"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
                .padding(.horizontal, 14)
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(model.rows) { row in
                            MenuRow(row: row, model: model)
                        }
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 6)
                }
                .frame(maxHeight: 280)
            }

            Divider()

            VStack(spacing: 1) {
                if !model.attachments.attachments.isEmpty {
                    MenuActionRow(title: L10n.tr("menubar.action.detach_all"), systemImage: "eject") {
                        Task { await model.detachAll() }
                    }
                }
                if let iqn = model.daemonInfo?.initiatorName, !iqn.isEmpty {
                    MenuActionRow(
                        title: copiedIQN ? L10n.tr("common.copied") : L10n.tr("menubar.action.copy_iqn"),
                        systemImage: copiedIQN ? "checkmark" : "doc.on.doc",
                        tint: copiedIQN ? .green : .primary
                    ) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(iqn, forType: .string)
                        copiedIQN = true
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(1400))
                            copiedIQN = false
                        }
                    }
                }
                MenuActionRow(title: L10n.tr("menubar.action.open_window"), systemImage: "macwindow") {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
                if model.updates.canCheckForUpdates || model.updates.pendingUpdateVersion != nil {
                    CheckForUpdatesButton(updates: model.updates)
                }
                Divider().padding(.vertical, 3)
                MenuActionRow(title: L10n.tr("menubar.action.quit"), systemImage: "power") {
                    NSApp.terminate(nil)
                }
            }
            .padding(6)
        }
        .frame(width: 360)
        .task { await model.refresh() }
    }

    private var brandHeader: some View {
        HStack(spacing: 10) {
            Image(nsImage: AppBrandTheme.appIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 26, height: 26)

            VStack(alignment: .leading, spacing: 1) {
                Text(L10n.tr("app.name"))
                    .font(.system(.callout, weight: .semibold))
                HStack(spacing: 5) {
                    Circle().fill(statusColor).frame(width: 6, height: 6)
                    Text(statusText)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button {
                Task { await model.refresh() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.caption.weight(.medium))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.borderless)
            .help(L10n.tr("common.refresh"))
            .disabled(model.isLoadingTargets)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var setupBanner: some View {
        Button {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.body)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.tr("menubar.setup.title"))
                        .font(.callout.weight(.medium))
                    Text(L10n.tr("menubar.setup.subtitle"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(10)
            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(8)
        }
        .buttonStyle(.plain)
    }
}

private struct MenuActionRow: View {
    let title: String
    let systemImage: String
    var tint: Color = .primary
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .frame(width: 16)
                    .foregroundStyle(tint == .primary ? .secondary : tint)
                Text(title)
                    .foregroundStyle(tint)
                Spacer()
            }
            .font(.callout)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(hovered ? Color.primary.opacity(0.08) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

private struct MenuRow: View {
    let row: AppModel.Row
    @ObservedObject var model: AppModel
    @State private var hovered = false

    private var dotColor: Color {
        if row.isAttached { return .green }
        if row.autoAttachFailure != nil { return .red }
        if row.attachment != nil || row.session != nil { return .yellow }
        return .secondary.opacity(0.45)
    }

    private var subtitle: String {
        var parts: [String] = []
        if let attachment = row.attachment {
            parts.append(attachment.backend == .driverKit ? "DriverKit" : "FSKit")
        }
        if let vol = row.volumePath {
            parts.append(URL(fileURLWithPath: vol).lastPathComponent)
        }
        if let bytes = row.session?.byteCount {
            parts.append(TelemetryFormat.bytes(bytes))
        }
        if !parts.isEmpty {
            return parts.joined(separator: " · ")
        }
        return "\(row.target.host):\(row.target.port) · \(row.target.isNVMe ? "NSID" : "LUN") \(row.target.lun)"
    }

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(dotColor)
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(row.target.displayName)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .layoutPriority(1)
                    ProtocolBadge(kind: row.target.effectiveProtocolKind)
                }
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 6)

            Group {
                if row.isBusy {
                    ProgressView().controlSize(.small)
                } else if row.attachment != nil {
                    HStack(spacing: 5) {
                        if row.isAttached {
                            Button {
                                model.reveal(row)
                            } label: {
                                Image(systemName: "folder")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .help(L10n.tr("targets.action.reveal"))
                        }

                        Button(L10n.tr("menubar.action.eject")) {
                            Task { await model.detach(row.target, ejectingMounted: true) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                } else {
                    Button(L10n.tr("menubar.action.attach")) {
                        Task { await model.attach(row.target) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppBrandTheme.accent)
                    .controlSize(.mini)
                    .disabled(!model.isReady)
                }
            }
            .fixedSize()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(hovered ? Color.primary.opacity(0.06) : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .onTapGesture {
            if row.isAttached {
                model.reveal(row)
            }
        }
    }
}
