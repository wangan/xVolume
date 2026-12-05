//
//  xVolumeApp.swift
//  Scene graph for xVolume.
//
//  MenuBarExtra plus a real window, and deliberately **no LSUIElement**. A
//  storage manager needs a Dock icon: when a volume vanishes, "where did my disk
//  go" has to be answerable by looking for the app that mounted it, and an app
//  that lives only in the menu bar cannot be found by someone who does not
//  already know it is there.
//
//  The window does not open by itself at launch: a login launch attaches
//  marked targets with nothing on screen. `AppDelegate` decides, and
//  `MenuBarLabel` opens it.
//

import AppKit
import XVolumeCore
import os
import SwiftUI

@main
enum XVolumeAppEntryPoint {
    static func main() {
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--cli") {
            let subArgs = Array(args[(idx + 1)...])
            Task { @MainActor in
                await XVolumeAppCLI.run(arguments: subArgs)
            }
            dispatchMain()
        }
        XVolumeApp.main()
    }
}

enum XVolumeAppCLI {
    @MainActor
    static func run(arguments: [String]) async {
        let cmd = arguments.first ?? "daemon-info"
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        func argValue(_ flag: String) -> String? {
            guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
            let val = arguments[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
            return val.isEmpty ? nil : val
        }

        let cliTimeoutSec = max(1.0, Double(argValue("--timeout") ?? "20") ?? 20.0)
        DispatchQueue.global().asyncAfter(deadline: .now() + cliTimeoutSec) {
            FileHandle.standardError.write(
                Data("CLI error (\(cmd)): timed out after \(cliTimeoutSec)s\n".utf8)
            )
            exit(1)
        }

        do {
            switch cmd {
            case "daemon-info":
                let info = try await DaemonConnection.info()
                let data = try encoder.encode(info)
                print(String(decoding: data, as: UTF8.self))
                fflush(stdout)
                exit(info.pid > 0 ? 0 : 1)

            case "reregister-daemon":
                let controller = DaemonController()
                await controller.reregister()
                guard case .running(let info) = controller.state, info.pid > 0 else {
                    let failurePayload: [String: String] = [
                        "stateSummary": controller.state.summary,
                        "detail": controller.detail,
                    ]
                    if let data = try? encoder.encode(failurePayload) {
                        FileHandle.standardError.write(data)
                        FileHandle.standardError.write(Data("\n".utf8))
                    }
                    exit(1)
                }
                let payload: [String: Any] = [
                    "stateSummary": controller.state.summary,
                    "detail": controller.detail,
                    "pid": info.pid,
                    "version": info.version,
                    "build": info.build,
                    "bundlePath": (info.bundlePath ?? "") as Any,
                    "initiatorName": info.initiatorName as Any,
                ]
                let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
                print(String(decoding: data, as: UTF8.self))
                fflush(stdout)
                exit(0)

            case "list-targets":
                let targets = try await DaemonConnection.listTargets()
                let data = try encoder.encode(targets)
                print(String(decoding: data, as: UTF8.self))
                fflush(stdout)
                exit(0)

            case "ensure-target":
                guard let host = argValue("--host"),
                      let iqn = argValue("--iqn"),
                      let lunRaw = argValue("--lun"),
                      let lun = UInt64(lunRaw) else {
                    FileHandle.standardError.write(
                        Data("Usage: --cli ensure-target --host <host> --iqn <iqn> --lun <lun> [--port <port>] [--name <displayName>]\n".utf8)
                    )
                    exit(2)
                }
                let port: UInt16
                if let portRaw = argValue("--port") {
                    guard let parsed = UInt16(portRaw), parsed > 0 else {
                        FileHandle.standardError.write(Data("Invalid --port value: \(portRaw)\n".utf8))
                        exit(2)
                    }
                    port = parsed
                } else {
                    port = 3260
                }
                let existingTargets = try await DaemonConnection.listTargets()
                if let matched = existingTargets.first(where: {
                    $0.host.caseInsensitiveCompare(host) == .orderedSame &&
                    $0.port == port &&
                    $0.targetIQN.caseInsensitiveCompare(iqn) == .orderedSame &&
                    $0.lun == lun
                }) {
                    let data = try encoder.encode(matched)
                    print(String(decoding: data, as: UTF8.self))
                    fflush(stdout)
                    exit(0)
                }
                let name = argValue("--name") ?? iqn
                let record = TargetRecord(
                    id: UUID().uuidString,
                    displayName: name,
                    host: host,
                    port: port,
                    targetIQN: iqn,
                    lun: lun,
                    autoAttach: false
                )
                let saved = try await DaemonConnection.saveTarget(record)
                let data = try encoder.encode(saved)
                print(String(decoding: data, as: UTF8.self))
                fflush(stdout)
                exit(0)

            case "set-target-write-optimization":
                guard let id = argValue("--id"),
                      let enabled = argValue("--enabled"), ["true", "false"].contains(enabled) else {
                    FileHandle.standardError.write(Data("Usage: --cli set-target-write-optimization --id <uuid> --enabled <true|false>\n".utf8))
                    exit(2)
                }
                let targets = try await DaemonConnection.listTargets()
                guard var record = targets.first(where: { $0.id == id }) else {
                    throw NSError(domain: "xVolume", code: 2,
                                  userInfo: [NSLocalizedDescriptionKey: "Configured target not found"])
                }
                if enabled == "true" {
                    guard !record.isNVMe, record.flushIntervalSeconds == nil,
                          ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 else {
                        throw NSError(domain: "xVolume", code: 2,
                                      userInfo: [NSLocalizedDescriptionKey: "Sequential optimization requires macOS 27, iSCSI and FUA on every write"])
                    }
                }
                record.optimizeSequentialWrites = enabled == "true" ? true : nil
                let saved = try await DaemonConnection.saveTarget(record)
                guard saved.optimizeSequentialWrites == record.optimizeSequentialWrites else {
                    throw NSError(domain: "xVolume", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "Daemon did not preserve the requested profile; update the daemon first"])
                }
                print(String(decoding: try encoder.encode(saved), as: UTF8.self))
                fflush(stdout)
                exit(0)

            case "driverkit-status":
                let status = try await DaemonConnection.driverKitStatus()
                let data = try encoder.encode(status)
                print(String(decoding: data, as: UTF8.self))
                fflush(stdout)
                exit(0)

            case "activate-dext":
                let controller = ExtensionController()
                let result = await controller.activateAndWait()
                let payload: [String: String] = [
                    "state": String(describing: result),
                    "dextStatus": controller.dextStatus,
                    "embeddedDextVersion": ExtensionController.embeddedDextVersion ?? "",
                    "log": controller.log,
                ]
                let data = try encoder.encode(payload)
                print(String(decoding: data, as: UTF8.self))
                fflush(stdout)
                switch result {
                case .activated, .willCompleteAfterReboot:
                    exit(0)
                default:
                    exit(1)
                }

            case "attach-target", "detach-target":
                guard let id = argValue("--id") else {
                    FileHandle.standardError.write(Data("Usage: --cli \(cmd) --id <uuid> [--backend auto|driverkit|fskit] [--force]\n".utf8))
                    exit(2)
                }
                let targets = try await DaemonConnection.listTargets()
                guard let record = targets.first(where: { $0.id == id }) else {
                    throw NSError(domain: "xVolume", code: 2,
                                  userInfo: [NSLocalizedDescriptionKey: "Configured target not found"])
                }
                let manager = AttachmentManager()
                if cmd == "attach-target" {
                    let backendOverride = argValue("--backend").flatMap(StorageBackendPreference.init(rawValue:))
                    let attached = try await manager.attach(record, backendOverride: backendOverride)
                    let payload: [String: Any] = [
                        "targetID": id,
                        "tag": attached.tag,
                        "backend": attached.backend.rawValue,
                        "device": attached.device ?? "",
                        "volumePaths": attached.volumePaths,
                    ]
                    let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
                    print(String(decoding: data, as: UTF8.self))
                } else {
                    await manager.reconcile(targets: targets)
                    let portal = MountpointTag.portal(host: record.host, port: record.port)
                    let tag = MountpointTag.derive(portal: portal, targetIQN: record.targetIQN, lun: record.lun)
                    let force = arguments.contains("--force")
                    try await manager.detach(tag: tag, force: force)
                    print("{\"detached\":true}")
                }
                fflush(stdout)
                exit(0)

            case "delete-target":
                guard let id = argValue("--id"), UUID(uuidString: id) != nil else {
                    FileHandle.standardError.write(
                        Data("Usage: --cli delete-target --id <uuid>\n".utf8)
                    )
                    exit(2)
                }
                let existing = try await DaemonConnection.listTargets()
                guard let matched = existing.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) else {
                    let notFound: [String: String] = ["status": "not-found", "id": id]
                    let data = try encoder.encode(notFound)
                    print(String(decoding: data, as: UTF8.self))
                    fflush(stdout)
                    exit(0)
                }
                if matched.host != "127.0.0.1" && !arguments.contains("--allow-non-loopback") {
                    FileHandle.standardError.write(
                        Data("Refusing to delete non-loopback target \(matched.id) (\(matched.host):\(matched.port)) without --allow-non-loopback\n".utf8)
                    )
                    exit(2)
                }
                if !arguments.contains("--force") {
                    let manager = AttachmentManager()
                    await manager.reconcile(targets: existing)
                    let portal = MountpointTag.portal(host: matched.host, port: matched.port)
                    let tag = MountpointTag.derive(portal: portal, targetIQN: matched.targetIQN, lun: matched.lun)
                    if manager.attachments.contains(where: { $0.tag == tag }) {
                        FileHandle.standardError.write(
                            Data("Refusing to delete target \(matched.id) while its volume is still attached; detach it first or pass --force\n".utf8)
                        )
                        exit(2)
                    }
                }
                try await DaemonConnection.deleteTarget(id: matched.id)
                let deleted: [String: String] = [
                    "status": "deleted",
                    "id": matched.id,
                    "host": matched.host,
                    "port": String(matched.port),
                    "targetIQN": matched.targetIQN,
                    "lun": String(matched.lun),
                ]
                let data = try encoder.encode(deleted)
                print(String(decoding: data, as: UTF8.self))
                fflush(stdout)
                exit(0)

            case "list-sessions":
                let sessions = try await DaemonConnection.sessions()
                let data = try encoder.encode(sessions)
                print(String(decoding: data, as: UTF8.self))
                fflush(stdout)
                exit(0)

            case "session-live-metrics":
                if let countRaw = argValue("--benchmark"), let count = Int(countRaw), count > 0 {
                    let channel = DaemonLiveMonitorChannel()
                    defer { channel.close() }
                    // Warm up the single authenticated XPC connection.
                    _ = try await channel.fetchLiveMetrics()
                    let start = ContinuousClock.now
                    var lastSnap: SessionMonitorSnapshot?
                    for _ in 0..<count {
                        lastSnap = try await channel.fetchLiveMetrics()
                    }
                    let elapsed = start.duration(to: .now)
                    let totalMs = Double(elapsed.components.seconds) * 1000.0
                        + Double(elapsed.components.attoseconds) / 1e15
                    let summary: [String: Any] = [
                        "calls": count,
                        "totalMs": (totalMs * 100).rounded() / 100,
                        "avgMs": ((totalMs / Double(count)) * 1000).rounded() / 1000,
                        "sessionCount": lastSnap?.sessions.count ?? 0,
                    ]
                    let data = try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
                    print(String(decoding: data, as: UTF8.self))
                    fflush(stdout)
                    exit(0)
                }
                let snapshot = try await DaemonConnection.sessionLiveMetrics()
                let data = try encoder.encode(snapshot)
                print(String(decoding: data, as: UTF8.self))
                fflush(stdout)
                exit(0)

            case "test-connection":
                guard let host = argValue("--host"),
                      let iqn = argValue("--iqn"),
                      let lunRaw = argValue("--lun"),
                      let lun = UInt64(lunRaw) else {
                    FileHandle.standardError.write(
                        Data("Usage: --cli test-connection --host <host> --iqn <iqn> --lun <lun> [--port <port>]\n".utf8)
                    )
                    exit(2)
                }
                let port: UInt16
                if let portRaw = argValue("--port") {
                    guard let parsed = UInt16(portRaw), parsed > 0 else {
                        FileHandle.standardError.write(Data("Invalid --port value: \(portRaw)\n".utf8))
                        exit(2)
                    }
                    port = parsed
                } else {
                    port = 3260
                }
                let lunInfo = try await DaemonConnection.testConnection(
                    host: host,
                    port: port,
                    targetIQN: iqn,
                    lun: lun
                )
                let data = try encoder.encode(lunInfo)
                print(String(decoding: data, as: UTF8.self))
                fflush(stdout)
                exit(0)

            default:
                FileHandle.standardError.write(Data("Unknown --cli command: \(cmd)\n".utf8))
                exit(2)
            }
        } catch {
            FileHandle.standardError.write(Data("CLI error (\(cmd)): \(error)\n".utf8))
            exit(1)
        }
    }
}

struct XVolumeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private var model: AppModel { appDelegate.model }

    init() {
        // The dock tile plug-in only covers the tile while the app is NOT
        // running; install the same un-squircled icon for the running case.
        // Deferred so NSApp exists.
        DispatchQueue.main.async { Self.installDockIcon() }
    }

    /// Draws icon.png straight into the Dock tile, escaping macOS 26's
    /// forced squircle backdrop. The image lives in the dock tile plug-in
    /// bundle so it ships only once.
    @MainActor
    private static func installDockIcon() {
        guard let url = Bundle.main.builtInPlugInsURL?.appendingPathComponent(
            "xVolume Dock.docktileplugin/Contents/Resources/DockIcon.png"),
            let image = NSImage(contentsOf: url)
        else { return }
        let tile = NSApplication.shared.dockTile
        let view = NSImageView(frame: NSRect(origin: .zero, size: tile.size))
        view.imageScaling = .scaleProportionallyUpOrDown
        view.autoresizingMask = [.width, .height]
        view.image = image
        tile.contentView = view
        tile.display()
    }

    var body: some Scene {
        Window(L10n.tr("app.name"), id: "main") {
            MainWindow(model: model)
                .frame(minWidth: 940, minHeight: 600)
        }
        .defaultSize(width: 1080, height: 700)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .handlesExternalEvents(matching: [MainWindowLink.host])
        .commands {
            CommandGroup(after: .toolbar) {
                Button(L10n.tr("common.refresh")) { Task { await model.refresh() } }
                    .keyboardShortcut("r")
            }

            CommandGroup(after: .appInfo) {
                AppMenuUpdatesItem(updates: model.updates)
            }
        }

        MenuBarExtra {
            MenuBarContent(model: model)
        } label: {
            MenuBarLabel(model: model)
        }
        .menuBarExtraStyle(.window)
    }
}

struct MainWindow: View {
    @ObservedObject var model: AppModel
    @State private var section: Section? = .targets
    @State private var selectedSessionID: SessionInfo.ID?
    @State private var addingTargetNVMe: Bool? = nil
    @State private var isImportingTargets = false
    @State private var showingIdentity = false
    @State private var isUninstalling = false
    @State private var movedToTrash = false
    @State private var hasChosenLanding = false

    enum Section: String, CaseIterable, Identifiable {
        case targets, discover, sessions, setup
        var id: String { rawValue }

        var title: String {
            switch self {
            case .targets:  return L10n.tr("nav.targets")
            case .discover: return L10n.tr("nav.discover")
            case .sessions: return L10n.tr("nav.sessions")
            case .setup:    return L10n.tr("nav.setup")
            }
        }

        var symbol: String {
            switch self {
            case .targets:  return "square.stack.3d.up"
            case .discover: return "magnifyingglass"
            case .sessions: return "waveform.path.ecg"
            case .setup:    return "checklist"
            }
        }
    }

    private func chooseLandingSection() {
        guard !hasChosenLanding else { return }
        hasChosenLanding = true
        if !model.isReady { section = .setup }
    }

    private func isWorking(_ item: Section) -> Bool {
        switch item {
        case .targets:             return model.isLoadingTargets
        case .setup:               return model.setup.isWorking
        case .discover, .sessions: return false
        }
    }

    private func badgeText(for item: Section) -> String? {
        switch item {
        case .targets:
            guard !model.targets.isEmpty else { return nil }
            return L10n.fmt("sidebar.mounted_ratio", String(model.mountedCount), String(model.targets.count))
        case .sessions:
            guard !model.sessions.isEmpty else { return nil }
            return String(model.sessions.count)
        case .discover, .setup:
            return nil
        }
    }

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                sidebarHeader
                Divider().padding(.horizontal, 12)

                List(Section.allCases, selection: $section) { item in
                    NavigationLink(value: item) {
                        SidebarRow(
                            title: item.title,
                            symbol: item.symbol,
                            isWorking: isWorking(item),
                            needsAttention: item == .setup && model.setup.needsAttention,
                            badgeText: badgeText(for: item)
                        )
                    }
                }
                .listStyle(.sidebar)

                Divider()
                sidebarFooter
            }
            .navigationSplitViewColumnWidth(min: 204, ideal: 224, max: 260)
        } detail: {
            switch section {
            case .targets:
                TargetsView(
                    model: model,
                    onOpenDiscover: { section = .discover },
                    onOpenSetup: { section = .setup },
                    onInspectSession: { sid in
                        selectedSessionID = sid
                        section = .sessions
                    },
                    onOpenTargetImport: { isImportingTargets = true }
                )
            case .discover:
                DiscoveryView(model: model, onAddedAndAttached: { section = .targets })
            case .sessions:
                SessionsView(model: model, selected: $selectedSessionID)
            case .setup, .none:
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        SetupView(setup: model.setup)

                        HStack {
                            Spacer()
                            Button(role: .destructive) {
                                isUninstalling = true
                            } label: {
                                Label(L10n.tr("setup.remove_app"), systemImage: "trash")
                            }
                        }

                        DisclosureGroup(L10n.tr("setup.diagnostics")) {
                            VStack(alignment: .leading, spacing: 12) {
                                DriverKitDiagnosticsView(step: model.setup.driverKit)
                                FSKitDiagnosticsView()
                                DaemonPanelView()
                            }
                            .padding(.top, 8)
                        }
                    }
                    .padding(20)
                }
                .navigationTitle(L10n.tr("nav.setup"))
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Menu {
                    Button {
                        addingTargetNVMe = false
                    } label: {
                        Label(L10n.tr("toolbar.add_iscsi"), systemImage: "square.stack.3d.up")
                    }
                    .disabled(!model.isReady)

                    Button {
                        addingTargetNVMe = true
                    } label: {
                        Label(L10n.tr("toolbar.add_nvme"), systemImage: "bolt.horizontal.fill")
                    }
                    .disabled(!model.isReady)

                    Divider()

                    Button {
                        section = .discover
                    } label: {
                        Label(L10n.tr("toolbar.discover"), systemImage: "magnifyingglass")
                    }

                    Button {
                        isImportingTargets = true
                    } label: {
                        Label(L10n.tr("toolbar.import_targets"), systemImage: "square.and.arrow.down")
                    }
                    .disabled(!model.isReady)
                } label: {
                    Label(L10n.tr("toolbar.add_target"), systemImage: "plus")
                } primaryAction: {
                    if model.isReady {
                        addingTargetNVMe = false
                    }
                }
                .help(L10n.tr("toolbar.add_target"))

                Button {
                    showingIdentity.toggle()
                } label: {
                    Label(L10n.tr("toolbar.host_identity"), systemImage: "person.text.rectangle")
                }
                .help(L10n.tr("identity.title"))
                .popover(isPresented: $showingIdentity, arrowEdge: .bottom) {
                    HostIdentityPopover(daemonInfo: model.daemonInfo)
                }

                if !model.attachments.attachments.isEmpty {
                    Button {
                        Task { await model.detachAll() }
                    } label: {
                        Label(L10n.tr("toolbar.detach_all"), systemImage: "eject")
                    }
                    .help(L10n.tr("toolbar.detach_all"))
                }

                Button {
                    Task { await model.refresh() }
                } label: {
                    Label(L10n.tr("toolbar.refresh"), systemImage: "arrow.clockwise")
                }
                .disabled(model.isLoadingTargets)
                .help(L10n.tr("toolbar.refresh"))
            }
        }
        .onOpenURL { _ in
            Logger(subsystem: "io.wangan.xvolume.app", category: "autoattach")
                .notice("main window shown by URL")
        }
        .task {
            FSKitSettingsLinkCheck.verify()
            await model.refresh()
            chooseLandingSection()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refresh() }
        }
        .sheet(isPresented: Binding(
            get: { addingTargetNVMe != nil },
            set: { if !$0 { addingTargetNVMe = nil } }
        )) {
            TargetEditor(model: model, target: nil, nvme: addingTargetNVMe == true)
        }
        .sheet(isPresented: $isImportingTargets) {
            TargetImportView(model: model)
        }
        .sheet(isPresented: $isUninstalling, onDismiss: {
            if movedToTrash { NSApp.terminate(nil) }
        }) {
            UninstallView(model: model) { movedToTrash = true }
        }
        .alert(item: $model.lastError) { error in
            Alert(title: Text(error.title),
                  message: Text([error.message, error.suggestion]
                    .compactMap { $0 }.joined(separator: "\n\n")),
                  dismissButton: .default(Text(L10n.tr("common.ok"))))
        }
    }

    private var sidebarHeader: some View {
        HStack(spacing: 10) {
            Image(nsImage: AppBrandTheme.appIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(L10n.tr("app.name"))
                    .font(.system(.callout, weight: .semibold))
                    .lineLimit(1)
                Text(AppBrandTheme.appVersionString)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var sidebarFooter: some View {
        Button {
            section = .setup
        } label: {
            HStack(spacing: 8) {
                if model.setup.isWorking {
                    ProgressView().controlSize(.mini)
                } else {
                    Circle()
                        .fill(model.isReady ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                }
                Text(model.setup.isWorking
                     ? L10n.tr("sidebar.status.checking")
                     : (model.isReady ? L10n.tr("sidebar.status.ready")
                                      : L10n.tr("sidebar.status.attention")))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(model.isReady ? .secondary : .primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if !model.isReady && !model.setup.isWorking {
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
