//
//  TargetsView.swift
//  Modern card-based volumes dashboard and 3-tab volume editor for xVolume.
//

import AppKit
import ServiceManagement
import SwiftUI
import XVolumeCore

private enum TargetKind: String, CaseIterable, Identifiable {
    case iSCSI, nvme
    var id: String { rawValue }
    var isNVMe: Bool { self == .nvme }
    var title: String { isNVMe ? "NVMe/TCP" : "iSCSI" }
}

private enum ProtocolFilter: String, CaseIterable, Identifiable {
    case all, iscsi, nvme
    var id: String { rawValue }

    var label: String {
        switch self {
        case .all:   return L10n.tr("targets.filter.all")
        case .iscsi: return L10n.tr("targets.filter.iscsi")
        case .nvme:  return L10n.tr("targets.filter.nvme")
        }
    }
}

struct TargetsView: View {
    @ObservedObject var model: AppModel
    var onOpenDiscover: () -> Void = {}
    var onOpenSetup: () -> Void = {}
    var onInspectSession: (SessionInfo.ID) -> Void = { _ in }
    var onOpenTargetImport: () -> Void = {}

    @State private var editing: TargetRecord?
    @State private var adding: TargetKind?
    @State private var removing: TargetRecord?
    @State private var searchText = ""
    @State private var protocolFilter: ProtocolFilter = .all

    private var filteredRows: [AppModel.Row] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return model.rows.filter { row in
            switch protocolFilter {
            case .all:   break
            case .iscsi: if row.target.isNVMe { return false }
            case .nvme:  if !row.target.isNVMe { return false }
            }
            guard !query.isEmpty else { return true }
            return row.target.displayName.lowercased().contains(query)
                || row.target.host.lowercased().contains(query)
                || row.target.targetIQN.lowercased().contains(query)
                || (row.volumePath?.lowercased().contains(query) ?? false)
        }
    }

    var body: some View {
        let rows = model.rows
        Group {
            if rows.isEmpty && model.isAwaitingFirstRead {
                ProgressView(L10n.tr("targets.loading"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if rows.isEmpty && !model.isReady {
                notReadyView
            } else if rows.isEmpty && model.orphans.isEmpty {
                emptyOnboardingView
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        overviewAndFilterBar

                        let visible = filteredRows
                        if visible.isEmpty && !rows.isEmpty {
                            noFilterMatchView
                        } else {
                            LazyVStack(spacing: 10) {
                                ForEach(visible) { row in
                                    TargetCardRow(
                                        row: row,
                                        model: model,
                                        edit: { editing = row.target },
                                        remove: { removing = row.target },
                                        inspectSession: {
                                            if let sid = row.session?.id {
                                                onInspectSession(sid)
                                            }
                                        }
                                    )
                                }
                            }
                        }

                        if !model.orphans.isEmpty {
                            orphanSection(model.orphans)
                        }
                    }
                    .padding(20)
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if model.targets.contains(where: \.autoAttach) && model.loginItemStatus != .enabled {
                LoginItemBanner(model: model)
            }
        }
        .navigationTitle(L10n.tr("nav.targets"))
        .sheet(item: $adding) { kind in
            TargetEditor(model: model, target: nil, nvme: kind.isNVMe)
        }
        .sheet(item: $editing) { target in
            TargetEditor(model: model, target: target)
        }
        .alert(
            removing.map { L10n.fmt("targets.remove.title", $0.displayName) } ?? "",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing
        ) { target in
            Button(L10n.tr("common.remove"), role: .destructive) {
                Task { await model.delete(target) }
            }
            Button(L10n.tr("common.cancel"), role: .cancel) {}
        } message: { target in
            Text(removalMessage(for: target))
        }
        .alert(item: $model.pendingDetach) { target in
            Alert(
                title: Text(L10n.fmt("targets.eject.title", target.displayName)),
                message: Text(L10n.tr("targets.eject.message")),
                primaryButton: .default(Text(L10n.tr("targets.eject.confirm"))) {
                    Task { await model.detach(target, ejectingMounted: true) }
                },
                secondaryButton: .cancel(Text(L10n.tr("common.cancel")))
            )
        }
    }

    // MARK: - Overview Strip & Filter Bar

    private let kpiWideColumns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    private let kpiCompactColumns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    @ViewBuilder
    private var kpiCapsules: some View {
        CompactKPICapsule(
            title: L10n.tr("targets.kpi.mounted"),
            value: String(model.mountedCount),
            systemImage: "square.stack.3d.up.fill",
            tint: .green
        )
        CompactKPICapsule(
            title: L10n.tr("targets.kpi.configured"),
            value: String(model.targets.count),
            systemImage: "square.stack.3d.up",
            tint: AppBrandTheme.accent
        )
        CompactKPICapsule(
            title: L10n.tr("targets.kpi.sessions"),
            value: String(model.sessions.count),
            systemImage: "waveform.path.ecg",
            tint: AppBrandTheme.aurora
        )
        Button(action: onOpenSetup) {
            CompactKPICapsule(
                title: L10n.tr("targets.kpi.backend"),
                value: model.isDriverKitReady ? "DriverKit" : "FSKit",
                systemImage: model.isDriverKitReady ? "bolt.shield.fill" : "externaldrive.connected.to.line.below",
                tint: model.isDriverKitReady ? AppBrandTheme.accent : .orange
            )
        }
        .buttonStyle(.plain)
    }

    private var overviewAndFilterBar: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                LazyVGrid(columns: kpiWideColumns, spacing: 10) {
                    kpiCapsules
                }
                .frame(minWidth: 580)

                LazyVGrid(columns: kpiCompactColumns, spacing: 10) {
                    kpiCapsules
                }
            }

            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                    TextField(L10n.tr("targets.search.placeholder"), text: $searchText)
                        .textFieldStyle(.plain)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                )

                Picker("", selection: $protocolFilter) {
                    ForEach(ProtocolFilter.allCases) { f in
                        Text(f.label).tag(f)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(minWidth: 220, idealWidth: 245)
                .fixedSize()
            }
        }
    }

    // MARK: - Empty / Not Ready / No Match States

    private var notReadyView: some View {
        VStack(spacing: 16) {
            Image(systemName: "wrench.and.screwdriver")
                .font(.system(size: 40))
                .foregroundStyle(.orange)
            VStack(spacing: 6) {
                Text(L10n.tr("targets.not_ready.title"))
                    .font(.title3.weight(.semibold))
                Text(L10n.tr("targets.not_ready.description"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
            Button(L10n.tr("targets.not_ready.action"), action: onOpenSetup)
                .buttonStyle(.borderedProminent)
                .tint(AppBrandTheme.accent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }

    private var emptyOnboardingView: some View {
        VStack(spacing: 20) {
            Spacer()

            VStack(spacing: 16) {
                Image(nsImage: AppBrandTheme.appIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 64, height: 64)

                VStack(spacing: 6) {
                    Text(L10n.tr("targets.empty.title"))
                        .font(.title2.weight(.semibold))
                    Text(L10n.tr("targets.empty.description"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 460)
                }

                FlowLayout(spacing: 10, lineSpacing: 10) {
                    Button {
                        onOpenDiscover()
                    } label: {
                        Label(L10n.tr("targets.empty.discover"), systemImage: "magnifyingglass")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppBrandTheme.accent)
                    .controlSize(.large)
                    .fixedSize()

                    Button {
                        adding = .iSCSI
                    } label: {
                        Label(L10n.tr("targets.empty.add_manual"), systemImage: "plus")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .fixedSize()

                    Button {
                        onOpenTargetImport()
                    } label: {
                        Label(L10n.tr("targets.empty.import_targets"), systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .fixedSize()
                }

                HostIdentityInlineBar(
                    label: L10n.tr("identity.iqn.label"),
                    value: model.daemonInfo?.initiatorName
                )
                .frame(maxWidth: 520)
                .padding(.top, 4)
            }
            .padding(28)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private var noFilterMatchView: some View {
        VStack(spacing: 10) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text(L10n.fmt("targets.no_matches", searchText.isEmpty ? protocolFilter.label : searchText))
                .font(.callout)
                .foregroundStyle(.secondary)
            Button(L10n.tr("targets.clear_filters")) {
                searchText = ""
                protocolFilter = .all
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
    }

    // MARK: - Orphan Attached Disks

    private func orphanSection(_ orphans: [Attachment]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.tr("targets.orphans.header"))
                .font(.headline)
                .padding(.top, 6)
            ForEach(orphans) { orphan in
                HStack(spacing: 12) {
                    Image(systemName: "externaldrive.badge.questionmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(Color.orange.gradient,
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(AppModel.orphanTitle(orphan))
                            .font(.callout.weight(.semibold))
                        Text(orphanSubtitle(orphan))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    if model.busy.contains(orphan.tag) {
                        ProgressView().controlSize(.small)
                    } else {
                        Button(L10n.tr("targets.action.eject")) {
                            Task { await model.detachOrphan(orphan) }
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Color(nsColor: .controlBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.28), lineWidth: 1)
                )
            }
            Text(L10n.tr("targets.orphans.footer"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func orphanSubtitle(_ orphan: Attachment) -> String {
        guard let unit = orphan.mountSource.flatMap(AutoAttachRun.mountedUnit) else {
            return orphan.hiddenPath
        }
        let what = orphan.volumePaths.isEmpty
            ? "\(unit.name) \(unit.isNVMe ? "NSID" : "LUN") \(unit.unit)"
            : orphan.volumePaths.joined(separator: ", ")
        return "\(what) — \(unit.portal)"
    }

    private func removalMessage(for target: TargetRecord) -> String {
        let mounted = model.rows.first { $0.id == target.id }?.attachment != nil
        if mounted {
            return L10n.tr("targets.remove.mounted_msg")
        }
        return target.chapUser == nil
            ? L10n.tr("targets.remove.plain_msg")
            : L10n.tr("targets.remove.chap_msg")
    }
}

// MARK: - Login Item Banner

private struct LoginItemBanner: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
            Text(text).font(.callout)
            Spacer()
            Button(buttonTitle, action: act)
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var text: String {
        if !LoginItem.canRegisterFromHere {
            return L10n.tr("login_banner.need_applications")
        }
        if model.loginItemStatus == .requiresApproval {
            return L10n.tr("login_banner.disabled_settings")
        }
        return L10n.tr("login_banner.not_enabled")
    }

    private var buttonTitle: String {
        if !LoginItem.canRegisterFromHere { return L10n.tr("login_banner.show_finder") }
        if model.loginItemStatus == .requiresApproval { return L10n.tr("login_banner.open_login_items") }
        return L10n.tr("login_banner.turn_on")
    }

    private func act() {
        if !LoginItem.canRegisterFromHere {
            Task { await InstallLocation().perform() }
        } else if model.loginItemStatus == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        } else {
            model.turnOnLoginItem()
        }
    }
}

// MARK: - Cardized Volume Row

private struct TargetCardRow: View {
    let row: AppModel.Row
    @ObservedObject var model: AppModel
    let edit: () -> Void
    let remove: () -> Void
    let inspectSession: () -> Void

    @State private var isHovered = false

    private var failure: PresentableError? {
        row.isAttached ? nil : row.autoAttachFailure
    }

    private var statusColor: Color {
        if row.isAttached { return .green }
        if failure != nil { return .red }
        if row.attachment != nil || row.session != nil { return .yellow }
        return .gray
    }

    private var subtitle: String {
        if let path = row.volumePath {
            if let bytes = row.session?.byteCount {
                return "\(path) · \(TelemetryFormat.bytes(bytes))"
            }
            return path
        }
        if let failure {
            return L10n.fmt("targets.status.auto_attach_failed", failure.message)
        }
        if let device = row.attachment?.device {
            return L10n.fmt("targets.status.unformatted", device)
        }
        if let bytes = row.session?.byteCount {
            return "\(row.target.host) · \(TelemetryFormat.bytes(bytes))"
        }
        return "\(row.target.host):\(row.target.port) · \(row.target.isNVMe ? "NSID" : "LUN") \(row.target.lun)"
    }

    private var hasTagChips: Bool {
        row.attachment != nil
            || row.target.autoAttach
            || (!row.target.isNVMe && !(row.target.chapUser ?? "").isEmpty)
            || ((row.target.localCacheGB ?? 0) > 0 && row.target.localCacheBytes > 0)
            || row.target.usesSequentialWriteOptimization
            || row.target.flushIntervalSeconds != nil
    }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: row.isAttached ? "square.stack.3d.up.fill" : "square.stack.3d.up")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(
                        row.isAttached ? AnyShapeStyle(AppBrandTheme.heroGradient)
                                       : AnyShapeStyle(Color.secondary.opacity(0.45)),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                Circle()
                    .fill(statusColor)
                    .frame(width: 10, height: 10)
                    .overlay(Circle().stroke(Color(nsColor: .controlBackgroundColor), lineWidth: 1.5))
                    .offset(x: 2, y: 2)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(row.target.displayName)
                        .font(.system(.body, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    ProtocolBadge(kind: row.target.effectiveProtocolKind)
                }

                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(failure != nil ? Color.red : Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if hasTagChips {
                    FlowLayout(spacing: 6, lineSpacing: 5) {
                        if let attachment = row.attachment {
                            if attachment.backend == .driverKit {
                                PolicyChip(
                                    label: L10n.tr("targets.chip.driverkit"),
                                    systemImage: "bolt.shield.fill",
                                    tint: AppBrandTheme.accent
                                )
                                if attachment.ownersIgnored == true {
                                    PolicyChip(
                                        label: L10n.tr("sessions.dk.chip_noowners"),
                                        systemImage: "person.crop.circle.badge.checkmark",
                                        tint: .teal
                                    )
                                }
                            } else {
                                PolicyChip(
                                    label: attachment.fallbackReason != nil
                                        ? L10n.tr("targets.chip.fskit_fallback")
                                        : L10n.tr("targets.chip.fskit"),
                                    systemImage: "externaldrive.connected.to.line.below",
                                    tint: attachment.fallbackReason != nil ? .orange : .teal
                                )
                                .help(attachment.fallbackReason ?? "FSKit")
                            }
                        }
                        if row.target.autoAttach {
                            PolicyChip(label: L10n.tr("targets.chip.auto_attach"),
                                       systemImage: "arrow.triangle.2.circlepath",
                                       tint: AppBrandTheme.accent)
                        }
                        if !row.target.isNVMe, let user = row.target.chapUser, !user.isEmpty {
                            PolicyChip(label: L10n.tr("targets.chip.chap"),
                                       systemImage: "key.fill",
                                       tint: .secondary)
                        }
                        if let gb = row.target.localCacheGB, row.target.localCacheBytes > 0 {
                            PolicyChip(label: L10n.fmt("targets.chip.cache_gb", String(gb)),
                                       systemImage: "memorychip",
                                       tint: .teal)
                        }
                        if row.target.usesSequentialWriteOptimization {
                            PolicyChip(label: L10n.tr("targets.chip.seq_write"),
                                       systemImage: "bolt.fill",
                                       tint: AppBrandTheme.accent)
                        }
                        if row.target.flushIntervalSeconds != nil {
                            PolicyChip(label: L10n.tr("targets.chip.non_fua"),
                                       systemImage: "exclamationmark.triangle.fill",
                                       tint: .orange)
                        }
                    }
                }
            }
            .help(failure.map { [$0.message, $0.suggestion].compactMap { $0 }
                .joined(separator: "\n\n") } ?? row.target.targetIQN)

            Spacer(minLength: 10)

            HStack(spacing: 8) {
                if row.isBusy {
                    ProgressView().controlSize(.small)
                } else if row.attachment != nil {
                    if row.isAttached {
                        Button {
                            model.reveal(row)
                        } label: {
                            Image(systemName: "folder")
                        }
                        .buttonStyle(.bordered)
                        .help(L10n.tr("targets.action.reveal"))
                    }
                    Button(L10n.tr("targets.action.detach")) {
                        Task { await model.detach(row.target) }
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button(L10n.tr("targets.action.attach")) {
                        Task { await model.attach(row.target) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppBrandTheme.accent)
                    .disabled(!model.isReady)
                }

                Button(action: edit) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.callout)
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.borderless)
                .help(L10n.tr("common.edit"))
            }
            .fixedSize()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(
                    row.isAttached
                        ? AppBrandTheme.accent.opacity(isHovered ? 0.45 : 0.25)
                        : Color.primary.opacity(isHovered ? 0.18 : 0.08),
                    lineWidth: 1
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .onHover { isHovered = $0 }
        .onTapGesture(count: 2) {
            if row.isAttached {
                model.reveal(row)
            } else {
                edit()
            }
        }
        .contextMenu {
            if row.isAttached {
                Button(L10n.tr("targets.action.reveal")) { model.reveal(row) }
                if let path = row.volumePath {
                    Button(L10n.tr("targets.action.copy_path")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(path, forType: .string)
                    }
                }
            }
            if row.session != nil {
                Button(L10n.tr("targets.action.view_session"), action: inspectSession)
            }
            if model.isReady && !row.isBusy {
                Button(L10n.tr("targets.action.test")) {
                    Task { await model.testSavedTarget(row.target) }
                }
            }
            Button(L10n.tr("targets.action.copy_iqn")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(row.target.targetIQN, forType: .string)
            }
            Divider()
            Button(L10n.tr("common.edit"), action: edit)
            Button(L10n.tr("common.remove_ellipsis"), role: .destructive, action: remove)
                .disabled(row.isBusy)
        }
    }
}

// MARK: - 3-Tab Volume Editor

struct TargetEditor: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    private enum Tab: String, CaseIterable, Identifiable {
        case connection, access, performance
        var id: String { rawValue }
        var title: String {
            switch self {
            case .connection:  return L10n.tr("editor.tab.connection")
            case .access:      return L10n.tr("editor.tab.access")
            case .performance: return L10n.tr("editor.tab.performance")
            }
        }
    }

    private static let mutualCHAPIsOffered = false
    private let existing: TargetRecord?

    @State private var selectedTab: Tab = .connection
    @State private var displayName: String
    @State private var host: String
    @State private var port: String
    @State private var targetIQN: String
    @State private var lun: String
    @State private var chapUser: String
    @State private var chapSecret: String
    @State private var mutualChapUser: String
    @State private var mutualChapSecret: String
    @State private var hasStoredSecret = false
    @State private var hasStoredMutualSecret = false
    @State private var hostNQN: String?
    @State private var initiatorName: String?

    @State private var flushInterval: Int?
    @State private var pendingFlushInterval: Int?
    @State private var showingFlushDisclaimer = false
    @State private var suppressFlushPrompt = false
    @State private var networkInterface: String?
    @State private var interfaceFallback: Bool
    @State private var localCacheGB: Int?
    @State private var optimizeSequentialWrites: Bool
    @State private var preferredBackend: StorageBackendPreference?
    @State private var autoAttach: Bool

    @State private var foundUnits: [LUNInfo]?
    @State private var findingUnits = false
    @State private var findNote: String?
    @State private var findFailed = false

    @State private var isTesting = false
    @State private var testStatusMessage: String?
    @State private var testSucceeded = false

    init(model: AppModel, target: TargetRecord?, nvme: Bool = false) {
        self.model = model
        self.existing = target
        _displayName = State(initialValue: target?.displayName ?? "")
        _host = State(initialValue: target?.host ?? LastPortal.suggestedHost(nvme: nvme))
        _port = State(initialValue: String(target?.port ?? LastPortal.port(nvme: nvme)))
        _targetIQN = State(initialValue: target?.targetIQN ?? (nvme ? "nqn." : ""))
        _lun = State(initialValue: String(target?.lun ?? (nvme ? 1 : 0)))
        _chapUser = State(initialValue: target?.chapUser ?? "")
        _mutualChapUser = State(initialValue: target?.mutualChapUser ?? "")
        _chapSecret = State(initialValue: "")
        _mutualChapSecret = State(initialValue: "")
        _flushInterval = State(initialValue: target?.flushIntervalSeconds)
        _networkInterface = State(initialValue: target?.interfaceBinding?.name)
        _interfaceFallback = State(initialValue: target?.interfaceFallback ?? false)
        _localCacheGB = State(initialValue: (target?.localCacheBytes ?? 0) > 0 ? target?.localCacheGB : nil)
        _optimizeSequentialWrites = State(initialValue: target?.optimizeSequentialWrites == true)
        _preferredBackend = State(initialValue: target?.preferredBackend)
        _autoAttach = State(initialValue: target?.autoAttach ?? false)
    }

    private var isNVMe: Bool {
        existing?.isNVMe ?? VolumeProtocolKind.infer(targetName: targetIQN).isNVMe
    }

    private var identityLocked: Bool {
        guard let existing, let row = model.rows.first(where: { $0.id == existing.id }) else {
            return false
        }
        return row.attachment != nil || row.session != nil
    }

    private var identityLockNote: String? {
        guard identityLocked, let existing,
              let row = model.rows.first(where: { $0.id == existing.id }) else { return nil }
        return row.attachment != nil
            ? L10n.tr("editor.lock.attached")
            : L10n.tr("editor.lock.session")
    }

    private var hostIdentity: String? {
        isNVMe ? (hostNQN ?? model.daemonInfo?.hostNQN)
               : (initiatorName ?? model.daemonInfo?.initiatorName)
    }

    private var protocolPicker: Binding<Bool> {
        Binding(get: { isNVMe }, set: { nvme in
            guard nvme != isNVMe else { return }
            let trimmed = targetIQN.trimmingCharacters(in: .whitespaces)
            LastPortal.switchProtocol(host: &host, port: &port, from: !nvme, to: nvme)
            if nvme {
                targetIQN = trimmed.hasPrefix("iqn.") || trimmed.isEmpty ? "nqn." : trimmed
                if lun == "0" { lun = "1" }
            } else {
                targetIQN = trimmed == "nqn." ? "" : trimmed
                if lun == "1" { lun = "0" }
            }
        })
    }

    private var connectionHasIssue: Bool {
        protocolChanged || nvmeIncomplete
    }

    private var accessHasIssue: Bool {
        secretTooShort || credentialIncomplete || mutualHalfConfigured
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            editorHeader
            Divider()

            Form {
                switch selectedTab {
                case .connection:  connectionTab
                case .access:      accessTab
                case .performance: performanceTab
                }
            }
            .formStyle(.grouped)
            .onChange(of: flushInterval) { old, new in
                if suppressFlushPrompt { suppressFlushPrompt = false; return }
                guard new != nil else { return }
                pendingFlushInterval = new
                suppressFlushPrompt = true
                flushInterval = old
                showingFlushDisclaimer = true
            }
            .alert(L10n.tr("editor.disclaimer.title"), isPresented: $showingFlushDisclaimer) {
                Button(L10n.tr("common.cancel"), role: .cancel) { pendingFlushInterval = nil }
                Button(L10n.tr("editor.disclaimer.accept"), role: .destructive) {
                    suppressFlushPrompt = true
                    flushInterval = pendingFlushInterval
                    pendingFlushInterval = nil
                }
            } message: {
                Text(flushDisclaimer)
            }

            if let testStatusMessage {
                HStack(spacing: 8) {
                    Image(systemName: testSucceeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(testSucceeded ? .green : .red)
                    Text(testStatusMessage)
                        .font(.caption)
                        .foregroundStyle(testSucceeded ? Color.primary : Color.red)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background((testSucceeded ? Color.green : Color.red).opacity(0.09))
            }

            Divider()
            editorFooter
        }
        .frame(width: 580, height: 560)
        .task {
            if existing != nil { await model.refreshSessions() }
            if let id = existing?.id {
                hasStoredSecret = (try? await DaemonConnection.hasCHAPSecret(targetID: id)) ?? false
                hasStoredMutualSecret =
                    (try? await DaemonConnection.hasMutualCHAPSecret(targetID: id)) ?? false
            }
            if let info = try? await DaemonConnection.info() {
                hostNQN = info.hostNQN
                initiatorName = info.initiatorName
            }
        }
    }

    private var editorHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text(existing == nil ? L10n.tr("editor.title.new") : L10n.tr("editor.title.edit"))
                    .font(.title3.weight(.semibold))
                ProtocolBadge(isNVMe: isNVMe)
                Spacer()
            }

            HStack(spacing: 6) {
                ForEach(Tab.allCases) { tab in
                    let hasDot = (tab == .connection && connectionHasIssue) || (tab == .access && accessHasIssue)
                    Button {
                        selectedTab = tab
                    } label: {
                        HStack(spacing: 5) {
                            Text(tab.title)
                                .font(.callout.weight(selectedTab == tab ? .semibold : .regular))
                                .lineLimit(1)
                            if hasDot {
                                Circle().fill(Color.red).frame(width: 6, height: 6)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(selectedTab == tab ? AppBrandTheme.accent.opacity(0.15) : Color.clear)
                        )
                        .foregroundStyle(selectedTab == tab ? AppBrandTheme.accent : .secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    @ViewBuilder
    private var connectionTab: some View {
        Section {
            if existing == nil {
                Picker(L10n.tr("editor.field.protocol"), selection: protocolPicker) {
                    Text("iSCSI").tag(false)
                    Text("NVMe/TCP").tag(true)
                }
                .pickerStyle(.segmented)
            } else {
                LabeledContent(L10n.tr("editor.field.protocol")) {
                    ProtocolBadge(isNVMe: isNVMe)
                }
            }

            TextField(L10n.tr("editor.field.name"), text: $displayName,
                      prompt: Text(L10n.tr("editor.field.name_prompt")))

            Group {
                TextField(L10n.tr("editor.field.address"), text: $host,
                          prompt: Text(L10n.tr("editor.field.address_prompt")))
                TextField(L10n.tr("editor.field.port"), text: $port)
                TextField(isNVMe ? L10n.tr("editor.field.subsystem_nqn") : L10n.tr("editor.field.target_iqn"),
                          text: $targetIQN,
                          prompt: Text(isNVMe ? "nqn.2026-01.com.example:uuid:…:disk0"
                                              : "iqn.2026-08.com.example:disk0"))
            }
            .disabled(identityLocked)

            if protocolChanged {
                Text(isNVMe ? L10n.tr("editor.protocol_changed.nvme")
                            : L10n.tr("editor.protocol_changed.iscsi"))
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if let lockNote = identityLockNote {
                Label(lockNote, systemImage: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            LabeledContent(isNVMe ? L10n.tr("editor.field.nsid") : L10n.tr("editor.field.lun")) {
                HStack(spacing: 8) {
                    TextField("", text: $lun)
                        .labelsHidden()
                        .disabled(identityLocked)
                    if let foundUnits, !foundUnits.isEmpty {
                        Menu(L10n.tr("editor.action.choose_unit")) {
                            ForEach(foundUnits, id: \.lun) { unit in
                                Button(unitTitle(unit)) { lun = String(unit.lun) }
                            }
                        }
                        .fixedSize()
                        .disabled(identityLocked)
                    }
                    Button(L10n.tr("editor.action.find_units")) { findUnits() }
                        .fixedSize()
                        .disabled(findingUnits || !canFindUnits || identityLocked)
                        .help(credentialIncomplete ? L10n.tr("editor.find.help_chap")
                                                   : L10n.tr("editor.find.help"))
                }
            }

            if findingUnits {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(L10n.tr("editor.finding_units"))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else if let findNote {
                Text(findNote)
                    .font(.caption)
                    .foregroundStyle(findFailed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            }
        }

        Section {
            Toggle(L10n.tr("editor.field.auto_attach"), isOn: $autoAttach)
        } footer: {
            Text(L10n.tr("editor.field.auto_attach_help"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var accessTab: some View {
        Section(L10n.tr("editor.access.section_identity")) {
            HStack(spacing: 8) {
                Text(isNVMe ? L10n.tr("identity.nqn.label") : L10n.tr("identity.iqn.label"))
                    .font(.callout)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                Text(hostIdentity ?? L10n.tr("common.none"))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let hostIdentity {
                    CopyFeedbackButton(textToCopy: hostIdentity, compact: true)
                        .fixedSize()
                }
            }
            Text(isNVMe ? L10n.tr("identity.nqn.note") : L10n.tr("identity.iqn.note"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        if !isNVMe {
            Section(L10n.tr("editor.access.section_chap")) {
                TextField(L10n.tr("editor.access.chap_user"), text: $chapUser)
                HStack {
                    SecureField(
                        hasStoredSecret ? L10n.tr("editor.access.chap_saved_prompt")
                                        : L10n.tr("editor.access.chap_secret"),
                        text: $chapSecret
                    )
                    if hasStoredSecret && chapSecret.isEmpty {
                        PolicyChip(label: L10n.tr("editor.access.chap_saved_badge"),
                                   systemImage: "checkmark.shield.fill",
                                   tint: .green)
                    }
                }
                Text(credentialIncomplete
                     ? L10n.tr("editor.access.chap_incomplete")
                     : L10n.tr("editor.access.chap_length_hint"))
                    .font(.caption)
                    .foregroundStyle((secretTooShort || credentialIncomplete)
                                     ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            }
        } else {
            Section(L10n.tr("editor.access.section_chap")) {
                Label(L10n.tr("editor.access.nvme_auth_note"), systemImage: "checkmark.shield")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        Section {
            InterfacePicker(name: $networkInterface, fallback: $interfaceFallback)
        } header: {
            Text(L10n.tr("editor.access.section_network"))
        } footer: {
            Text(L10n.tr("editor.access.network_footer"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var performanceTab: some View {
        Section(L10n.tr("editor.perf.section_durability")) {
            Picker(L10n.tr("editor.perf.commit_writes"), selection: $flushInterval) {
                Text(L10n.tr("editor.perf.fua")).tag(Int?.none)
                ForEach([1, 5, 10, 30, 60], id: \.self) { seconds in
                    Text(seconds == 1
                         ? L10n.tr("editor.perf.interval_one")
                         : L10n.fmt("editor.perf.interval_many", String(seconds)))
                        .tag(Int?.some(seconds))
                }
                Text(L10n.tr("editor.perf.never")).tag(Int?.some(0))
            }
            Text(flushInterval == nil
                 ? L10n.tr("editor.perf.fua_help")
                 : L10n.tr("editor.perf.non_fua_warning"))
                .font(.caption)
                .foregroundStyle(flushInterval == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
        }

        if !isNVMe {
            Section(L10n.tr("editor.perf.section_seq")) {
                Toggle(L10n.tr("editor.perf.seq_toggle"), isOn: $optimizeSequentialWrites)
                    .disabled(ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 27
                              || flushInterval != nil)
                Text(L10n.tr("editor.perf.seq_help"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        Section {
            Picker(L10n.tr("editor.perf.backend_picker"), selection: $preferredBackend) {
                Text(L10n.tr("editor.perf.backend_default")).tag(StorageBackendPreference?.none)
                Text(L10n.tr("backend.pref.auto")).tag(StorageBackendPreference?.some(.auto))
                Text(L10n.tr("backend.pref.driverkit")).tag(StorageBackendPreference?.some(.driverKitOnly))
                Text(L10n.tr("backend.pref.fskit")).tag(StorageBackendPreference?.some(.fskitOnly))
            }
        } header: {
            Text(L10n.tr("editor.perf.section_backend"))
        } footer: {
            Text(L10n.tr("editor.perf.backend_help"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Section {
            Picker(L10n.tr("editor.perf.cache_size"), selection: $localCacheGB) {
                Text(L10n.tr("common.off")).tag(Int?.none)
                ForEach(1 ... 16, id: \.self) { gb in
                    Text(L10n.fmt("editor.perf.cache_gb", String(gb))).tag(Int?.some(gb))
                }
            }
        } header: {
            Text(L10n.tr("editor.perf.section_cache"))
        } footer: {
            Text(L10n.tr("editor.perf.cache_help"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var editorFooter: some View {
        HStack(spacing: 10) {
            Button {
                runConnectionTest()
            } label: {
                HStack(spacing: 6) {
                    if isTesting {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "network")
                    }
                    Text(isTesting ? L10n.tr("editor.action.testing") : L10n.tr("editor.action.test_connection"))
                }
            }
            .disabled(isTesting || !canFindUnits || !model.isReady)

            Spacer()

            Button(L10n.tr("common.cancel")) { dismiss() }
                .keyboardShortcut(.cancelAction)

            Button(L10n.tr("common.save")) { save() }
                .buttonStyle(.borderedProminent)
                .tint(AppBrandTheme.accent)
                .keyboardShortcut(.defaultAction)
                .disabled(!isValid)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: - Validation & Actions

    private var flushDisclaimer: String {
        let cadence: String
        switch pendingFlushInterval {
        case .some(0):
            cadence = L10n.tr("editor.disclaimer.cadence_never")
        case .some(1):
            cadence = L10n.tr("editor.disclaimer.cadence_one")
        case .some(let seconds):
            cadence = L10n.fmt("editor.disclaimer.cadence_many", String(seconds))
        default:
            cadence = ""
        }
        return L10n.fmt("editor.disclaimer.body", cadence)
    }

    private var secretTooShort: Bool {
        (!chapSecret.isEmpty && chapSecret.utf8.count < 12)
            || (!mutualChapSecret.isEmpty && mutualChapSecret.utf8.count < 12)
    }

    private var credentialIncomplete: Bool {
        !chapUser.trimmingCharacters(in: .whitespaces).isEmpty
            && chapSecret.isEmpty && !hasStoredSecret
    }

    private var mutualHalfConfigured: Bool {
        guard Self.mutualCHAPIsOffered else { return false }
        return !mutualChapUser.trimmingCharacters(in: .whitespaces).isEmpty
            && mutualChapSecret.isEmpty && !hasStoredMutualSecret
    }

    private var nvmeIncomplete: Bool {
        guard isNVMe else { return false }
        return targetIQN.trimmingCharacters(in: .whitespaces) == "nqn." || UInt64(lun) == 0
    }

    private var protocolChanged: Bool {
        guard let existing else { return false }
        return VolumeProtocolKind.infer(targetName: targetIQN.trimmingCharacters(in: .whitespaces)).isNVMe != existing.isNVMe
    }

    private var isValid: Bool {
        !displayName.trimmingCharacters(in: .whitespaces).isEmpty
            && !TargetPortal.host(typed: host).isEmpty
            && !targetIQN.trimmingCharacters(in: .whitespaces).isEmpty
            && UInt16(port) != nil && UInt64(lun) != nil
            && !nvmeIncomplete && !protocolChanged
            && !secretTooShort && !credentialIncomplete && !mutualHalfConfigured
    }

    private var canFindUnits: Bool {
        !TargetPortal.host(typed: host).isEmpty
            && UInt16(port) != nil
            && !targetIQN.trimmingCharacters(in: .whitespaces).isEmpty
            && targetIQN.trimmingCharacters(in: .whitespaces) != "nqn."
            && !protocolChanged
            && !credentialIncomplete && !secretTooShort
    }

    private func unitTitle(_ unit: LUNInfo) -> String {
        let number = "\(isNVMe ? "NSID" : "LUN") \(unit.lun)"
        guard let bytes = unit.byteCount else { return number }
        return "\(number) — \(TelemetryFormat.bytes(bytes))"
    }

    private func runConnectionTest() {
        isTesting = true
        testStatusMessage = nil
        let askedHost = TargetPortal.host(typed: host)
        let askedPort = UInt16(port) ?? LastPortal.defaultPort(nvme: isNVMe)
        let askedIQN = targetIQN.trimmingCharacters(in: .whitespaces)
        let askedLUN = UInt64(lun) ?? (isNVMe ? 1 : 0)
        let typedUser = chapUser.trimmingCharacters(in: .whitespaces)
        let interface = InterfaceBinding.named(networkInterface, fallback: interfaceFallback)
        let canUseSavedProbe: Bool = {
            guard let existing else { return false }
            return existing.host == askedHost
                && existing.port == askedPort
                && existing.targetIQN == askedIQN
                && existing.lun == askedLUN
                && chapSecret.isEmpty
                && (existing.chapUser ?? "") == typedUser
                && existing.networkInterface == networkInterface
                && (existing.interfaceFallback ?? false) == interfaceFallback
        }()

        Task {
            defer { isTesting = false }
            do {
                if canUseSavedProbe {
                    let info = try await DaemonConnection.testConnection(
                        host: askedHost, port: askedPort,
                        targetIQN: askedIQN, lun: askedLUN)
                    testSucceeded = true
                    if let bytes = info.byteCount {
                        testStatusMessage = L10n.fmt(
                            "editor.test.ok_unit",
                            "\(isNVMe ? "NSID" : "LUN") \(info.lun)",
                            TelemetryFormat.bytes(bytes)
                        )
                    } else {
                        testStatusMessage = L10n.fmt("editor.test.ok_units_count", "1")
                    }
                } else {
                    let units = try await DaemonConnection.listUnits(
                        host: askedHost, port: askedPort, targetIQN: askedIQN,
                        chapUser: (isNVMe || typedUser.isEmpty) ? nil : typedUser,
                        chapSecret: (isNVMe || chapSecret.isEmpty) ? nil : chapSecret,
                        interface: interface)
                    foundUnits = units
                    testSucceeded = true
                    if let matched = units.first(where: { $0.lun == askedLUN }), let bytes = matched.byteCount {
                        testStatusMessage = L10n.fmt(
                            "editor.test.ok_unit",
                            "\(isNVMe ? "NSID" : "LUN") \(matched.lun)",
                            TelemetryFormat.bytes(bytes)
                        )
                    } else if units.isEmpty {
                        testStatusMessage = L10n.tr("editor.test.ok_no_units")
                    } else {
                        testStatusMessage = L10n.fmt("editor.test.ok_units_count", String(units.count))
                    }
                }
            } catch {
                testSucceeded = false
                let ns = error as NSError
                testStatusMessage = [ns.localizedDescription, ns.localizedRecoverySuggestion]
                    .compactMap { $0 }.joined(separator: " ")
            }
        }
    }

    private func findUnits() {
        findingUnits = true
        findNote = nil
        findFailed = false
        let asked = (host: TargetPortal.host(typed: host),
                     port: UInt16(port) ?? LastPortal.defaultPort(nvme: isNVMe),
                     name: targetIQN.trimmingCharacters(in: .whitespaces),
                     isNVMe: isNVMe)
        let typedUser = chapUser.trimmingCharacters(in: .whitespaces)
        let interface = InterfaceBinding.named(networkInterface, fallback: interfaceFallback)
        Task {
            defer { findingUnits = false }
            do {
                let units = try await DaemonConnection.listUnits(
                    host: asked.host, port: asked.port, targetIQN: asked.name,
                    chapUser: (asked.isNVMe || typedUser.isEmpty) ? nil : typedUser,
                    chapSecret: (asked.isNVMe || chapSecret.isEmpty) ? nil : chapSecret,
                    interface: interface)
                foundUnits = units
                let word = asked.isNVMe ? "Namespace" : "LUN"
                let numbers = units.map { String($0.lun) }.joined(separator: ", ")
                if units.isEmpty {
                    findFailed = true
                    findNote = L10n.fmt("editor.find.none", word)
                } else if units.count == 1, let only = units.first {
                    lun = String(only.lun)
                    findNote = L10n.fmt("editor.find.one", word, unitTitle(only))
                } else if units.contains(where: { String($0.lun) == lun }) {
                    findNote = L10n.fmt("editor.find.many", word, numbers)
                } else {
                    findFailed = true
                    findNote = L10n.fmt("editor.find.mismatch", word, numbers, lun)
                }
            } catch {
                foundUnits = nil
                findFailed = true
                let ns = error as NSError
                findNote = [ns.localizedDescription, ns.localizedRecoverySuggestion]
                    .compactMap { $0 }.joined(separator: " ")
            }
        }
    }

    private func save() {
        let record = TargetRecord(
            id: existing?.id ?? UUID().uuidString,
            displayName: displayName.trimmingCharacters(in: .whitespaces),
            host: TargetPortal.host(typed: host),
            port: UInt16(port) ?? LastPortal.defaultPort(nvme: isNVMe),
            targetIQN: targetIQN.trimmingCharacters(in: .whitespaces),
            lun: UInt64(lun) ?? (isNVMe ? 1 : 0),
            chapUser: (isNVMe || chapUser.isEmpty) ? nil : chapUser,
            mutualChapUser: (isNVMe || mutualChapUser.isEmpty) ? nil : mutualChapUser,
            autoAttach: autoAttach,
            flushIntervalSeconds: flushInterval,
            workloadProfile: existing?.workloadProfile,
            networkInterface: networkInterface,
            interfaceFallback: networkInterface == nil ? nil : interfaceFallback,
            localCacheGB: localCacheGB,
            optimizeSequentialWrites: optimizeSequentialWrites ? true : nil,
            protocolKind: existing?.protocolKind ?? (isNVMe ? .nvmeTCP : .iscsi),
            endpointURI: existing?.endpointURI,
            role: existing?.role,
            additionalPortals: existing?.additionalPortals,
            preferredBackend: preferredBackend)

        LastPortal.remember(host: record.host, port: record.port, nvme: isNVMe)
        Task {
            let saved = await model.save(
                record,
                secret: (isNVMe || chapSecret.isEmpty) ? nil : chapSecret,
                mutualSecret: (isNVMe || mutualChapSecret.isEmpty) ? nil : mutualChapSecret
            )
            if saved {
                dismiss()
            }
        }
    }
}
