//
//  AppModel.swift
//  The state the whole app renders, and the only place that mutates it.
//
//  Nothing here polls. Every refresh is triggered by something that actually
//  happened — a user action, returning to the foreground, or an operation
//  completing.
//

import Combine
import Foundation
import ServiceManagement
import SwiftUI
import XVolumeCore

@MainActor
final class AppModel: ObservableObject {
    let setup = SetupCoordinator()
    let attachments = AttachmentManager()
    let updates = UpdateController()

    private var cancellables: Set<AnyCancellable> = []

    init() {
        updates.isAnythingAttached = { [weak self] in
            guard let self else { return false }
            return !attachments.attachments.isEmpty || !busy.isEmpty
        }
        updates.attachedVolumeNames = { [weak self] in
            guard let self else { return [] }
            return rows.filter { $0.attachment != nil }.map { row in
                row.volumePath.map { URL(fileURLWithPath: $0).lastPathComponent }
                    ?? row.target.displayName
            } + orphans.map(Self.orphanTitle)
        }
        updates.detachEverything = { [weak self] in
            await self?.detachAll()
        }

        attachments.$attachments.map { _ in () }
            .merge(with: $busy.map { _ in () })
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.updates.installPendingUpdateIfReady() }
            }
            .store(in: &cancellables)

        setup.$reports
            .map(SetupCoordinator.isReady)
            .removeDuplicates()
            .filter { $0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    Task { await self.readTargets(reportingErrors: false) }
                }
            }
            .store(in: &cancellables)

        setup.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    @Published private(set) var targets: [TargetRecord] = []
    @Published private var targetReadsInFlight = 0
    var isLoadingTargets: Bool { targetReadsInFlight > 0 }
    @Published private(set) var hasReadTargets = false

    var isAwaitingFirstRead: Bool {
        !hasReadTargets && (isLoadingTargets || setup.isWorking || setup.reports.isEmpty)
    }

    @Published private(set) var sessions: [SessionInfo] = []
    @Published private(set) var daemonInfo: DaemonInfo?
    @Published private(set) var busy: Set<String> = []
    @Published var lastError: PresentableError?
    @Published var pendingDetach: TargetRecord?
    @Published var wantsMainWindow = false
    @Published private(set) var autoAttachFailures: [String: PresentableError] = [:]
    @Published private(set) var loginItemStatus: SMAppService.Status = .notRegistered

    lazy var autoAttacher = AutoAttacher(model: self)

    var isReady: Bool { setup.isReady }
    var mountedCount: Int { rows.filter(\.isAttached).count }
    var isDriverKitReady: Bool {
        guard let status = setup.driverKit.liveStatus else { return false }
        return status.isReadyForAttach || status.activeAttachment != nil
    }

    func beginLoginLaunch() {
        autoAttacher.start { [weak self] in self?.updates.start() }
    }

    func recordAutoAttachFailures(_ failures: [String: PresentableError]) {
        autoAttachFailures.merge(failures) { _, new in new }
    }

    func clearAutoAttachFailure(for id: String) {
        autoAttachFailures[id] = nil
    }

    func withBusy<T>(_ id: String, _ work: () async throws -> T) async rethrows -> T {
        busy.insert(id)
        defer { busy.remove(id) }
        return try await work()
    }

    struct Row: Identifiable {
        let target: TargetRecord
        let attachment: Attachment?
        let session: SessionInfo?
        let isBusy: Bool
        let autoAttachFailure: PresentableError?
        var id: String { target.id }

        var isAttached: Bool { attachment?.isFullyAttached ?? false }
        var volumePath: String? { attachment?.volumePaths.first }
    }

    var rows: [Row] {
        targets.map { target in
            Row(target: target,
                attachment: attachments.attachments.first { $0.targetID == target.id },
                session: sessions.first { $0.targetIQN == target.targetIQN
                                          && $0.lun == target.lun },
                isBusy: busy.contains(target.id),
                autoAttachFailure: autoAttachFailures[target.id])
        }
    }

    @discardableResult
    func refresh(reportingErrors: Bool = true) async -> Bool {
        targetReadsInFlight += 1
        defer { targetReadsInFlight -= 1 }
        loginItemStatus = LoginItem.status
        await setup.checkAll()
        if case .running(let info) = setup.daemon.state {
            daemonInfo = info
        }
        guard setup.isReady else {
            sessions = []
            return false
        }
        return await readTargets(reportingErrors: reportingErrors)
    }

    @discardableResult
    private func readTargets(reportingErrors: Bool) async -> Bool {
        targetReadsInFlight += 1
        defer { targetReadsInFlight -= 1 }
        do {
            targets = try await DaemonConnection.listTargets()
            hasReadTargets = true
            sessions = try await DaemonConnection.sessions()
            if let info = try? await DaemonConnection.info() {
                daemonInfo = info
            }
            await attachments.reconcile(targets: targets)
            for attachment in attachments.attachments where attachment.device != nil {
                autoAttachFailures[attachment.targetID] = nil
            }
            return true
        } catch {
            if reportingErrors { present(error, doing: L10n.tr("error.reading_targets")) }
            return false
        }
    }

    @discardableResult
    func save(_ target: TargetRecord, secret: String?, mutualSecret: String? = nil) async -> Bool {
        await saveReturningStored(target, secret: secret, mutualSecret: mutualSecret) != nil
    }

    @discardableResult
    func saveReturningStored(_ target: TargetRecord, secret: String?, mutualSecret: String? = nil) async -> TargetRecord? {
        if let old = targets.first(where: { $0.id == target.id }),
           !old.sameUnitAndPortal(as: target) {
            await refreshSessions()
        }
        if let old = targets.first(where: { $0.id == target.id }),
           !old.sameUnitAndPortal(as: target),
           let row = rows.first(where: { $0.id == target.id }),
           row.attachment != nil || row.session != nil {
            lastError = PresentableError(
                title: L10n.fmt("error.in_use.title", old.displayName),
                message: L10n.tr("error.in_use.message"),
                suggestion: L10n.tr("error.in_use.suggestion"))
            return nil
        }
        do {
            let stored = try await DaemonConnection.saveTarget(target)
            if !stored.autoAttach {
                autoAttacher.cancel(targetID: stored.id)
                clearAutoAttachFailure(for: stored.id)
            }
            if let secret, !secret.isEmpty {
                try await DaemonConnection.setCHAPSecret(targetID: stored.id, secret: secret)
            } else if target.chapUser == nil {
                try? await DaemonConnection.deleteCHAPSecret(targetID: stored.id)
            }
            if let mutualSecret, !mutualSecret.isEmpty {
                try await DaemonConnection.setMutualCHAPSecret(targetID: stored.id,
                                                               secret: mutualSecret)
            } else if target.mutualChapUser == nil {
                try? await DaemonConnection.deleteMutualCHAPSecret(targetID: stored.id)
            }
            targets = try await DaemonConnection.listTargets()
            await syncLoginItem(savedIsMarked: stored.autoAttach)
            return stored
        } catch {
            present(error, doing: L10n.fmt("error.saving_target", target.displayName))
            return nil
        }
    }

    private func syncLoginItem(savedIsMarked: Bool?) async {
        let status = LoginItem.status
        let action = LoginItemPolicy.action(
            savedIsMarked: savedIsMarked,
            anyMarked: targets.contains(where: \.autoAttach),
            isRegistered: status == .enabled || status == .requiresApproval,
            isEnabled: status == .enabled,
            canRegisterFromHere: LoginItem.canRegisterFromHere)
        do {
            switch action {
            case .register: try LoginItem.register()
            case .unregister: try await LoginItem.unregister()
            case .blockedByLocation, .none: break
            }
        } catch {
            if !(action == .register && status == .requiresApproval) {
                present(error, doing: L10n.tr("error.login_item.change"))
            }
        }
        loginItemStatus = LoginItem.status
    }

    func turnOnLoginItem() {
        do {
            try LoginItem.register()
        } catch {
            present(error, doing: L10n.tr("error.login_item.enable"))
        }
        loginItemStatus = LoginItem.status
    }

    func delete(_ target: TargetRecord) async {
        guard !busy.contains(target.id) else { return }
        autoAttacher.cancel(targetID: target.id)
        clearAutoAttachFailure(for: target.id)
        if let attachment = attachments.attachments.first(where: { $0.targetID == target.id }) {
            do {
                try await attachments.detach(tag: attachment.tag)
            } catch {
                present(error, doing: L10n.fmt("error.removing_target", target.displayName))
                return
            }
        }
        do {
            try await DaemonConnection.deleteTarget(id: target.id)
            targets = try await DaemonConnection.listTargets()
            await syncLoginItem(savedIsMarked: nil)
        } catch {
            present(error, doing: L10n.fmt("error.removing_target", target.displayName))
        }
    }

    func testSavedTarget(_ target: TargetRecord) async {
        do {
            let info = try await withBusy(target.id) {
                try await DaemonConnection.testConnection(
                    host: target.host, port: target.port,
                    targetIQN: target.targetIQN, lun: target.lun)
            }
            if let bytes = info.byteCount {
                lastError = PresentableError(
                    title: L10n.tr("targets.test.success_title"),
                    message: L10n.fmt("targets.test.success_size", target.displayName, TelemetryFormat.bytes(bytes)),
                    suggestion: nil)
            } else {
                lastError = PresentableError(
                    title: L10n.tr("targets.test.success_title"),
                    message: L10n.fmt("targets.test.success_basic", target.displayName),
                    suggestion: nil)
            }
        } catch {
            present(error, doing: L10n.tr("targets.test.failed_title"))
        }
    }

    func performAttach(_ target: TargetRecord) async throws -> Attachment {
        let attachment = try await attachments.attach(target)
        sessions = try await DaemonConnection.sessions()
        await setup.driverKit.check()
        return attachment
    }

    func attach(_ target: TargetRecord) async {
        autoAttacher.cancel(targetID: target.id)
        do {
            let attachment = try await withBusy(target.id) { try await performAttach(target) }
            clearAutoAttachFailure(for: target.id)

            if !attachment.isFullyAttached, let device = attachment.device {
                lastError = PresentableError(
                    title: L10n.fmt("error.unformatted.title", target.displayName),
                    message: L10n.fmt("error.unformatted.message", device),
                    suggestion: L10n.tr("error.unformatted.suggestion"))
            }
        } catch {
            present(error, doing: L10n.fmt("error.attaching_target", target.displayName))
        }
    }

    func detach(_ target: TargetRecord, ejectingMounted: Bool = false) async {
        autoAttacher.cancel(targetID: target.id)
        clearAutoAttachFailure(for: target.id)
        busy.insert(target.id)
        defer { busy.remove(target.id) }
        guard let attachment = attachments.attachments.first(where: { $0.targetID == target.id })
        else { return }
        if !ejectingMounted, !attachment.volumePaths.isEmpty {
            pendingDetach = target
            return
        }
        await detach(attachment, named: target.displayName)
    }

    func refreshSessions() async {
        if let current = try? await DaemonConnection.sessions() { sessions = current }
    }

    func detachOrphan(_ orphan: Attachment) async {
        busy.insert(orphan.tag)
        defer { busy.remove(orphan.tag) }
        await detach(orphan, named: Self.orphanTitle(orphan))
    }

    func detachAll() async {
        for row in rows where row.attachment != nil {
            await detach(row.target, ejectingMounted: true)
        }
        for orphan in orphans {
            await detachOrphan(orphan)
        }
    }

    var orphans: [Attachment] { attachments.attachments.filter(\.isOrphan) }

    static func orphanTitle(_ orphan: Attachment) -> String {
        if let volume = orphan.volumePaths.first { return URL(fileURLWithPath: volume).lastPathComponent }
        guard let unit = orphan.mountSource.flatMap(AutoAttachRun.mountedUnit) else { return orphan.tag }
        return "\(unit.name) \(unit.isNVMe ? "NSID" : "LUN") \(unit.unit)"
    }

    private func detach(_ attachment: Attachment, named name: String) async {
        do {
            do {
                try await attachments.detach(tag: attachment.tag)
            } catch DetachError.inUse(let detail) {
                let volume = attachment.volumePaths.first
                    .map { URL(fileURLWithPath: $0).lastPathComponent } ?? name
                guard ForceEjectPrompt.confirm(volume: volume, detail: detail) else { return }
                try await attachments.detach(tag: attachment.tag, force: true)
            }
            sessions = try await DaemonConnection.sessions()
            await setup.driverKit.check()
        } catch {
            present(error, doing: L10n.fmt("error.detaching_target", name))
        }
    }

    func reveal(_ row: Row) {
        guard let path = row.volumePath else { return }
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
    }

    private func present(_ error: Error, doing what: String) {
        lastError = Self.presentable(error, title: what)
    }

    static func presentable(_ error: Error, title: String) -> PresentableError {
        let ns = error as NSError
        return PresentableError(
            title: title,
            message: ns.localizedDescription,
            suggestion: ns.localizedRecoverySuggestion
                ?? (error as? LocalizedError)?.recoverySuggestion)
    }
}

struct PresentableError: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let suggestion: String?
}

extension TargetRecord {
    func sameUnitAndPortal(as other: TargetRecord) -> Bool {
        host == other.host && port == other.port
            && targetIQN == other.targetIQN && lun == other.lun
    }
}

@MainActor
enum ForceEjectPrompt {
    static func confirm(volume: String, detail: String) -> Bool {
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.fmt("force_eject.title", volume)
        alert.informativeText = L10n.fmt("force_eject.body", detail)
        alert.addButton(withTitle: L10n.tr("common.cancel"))
        let force = alert.addButton(withTitle: L10n.tr("force_eject.confirm"))
        force.hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }
}
