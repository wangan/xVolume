//
//  SessionsView.swift
//  Low-overhead live telemetry monitor and protocol diagnostics for active xVolume sessions.
//
//  Performance guarantees:
//  - Live sampling lives in a view-scoped `SessionMonitorController` so switching
//    away from Sessions or sending the app to the background cancels polling
//    immediately (0 XPC calls, 0 CPU, 0 redraws of other tabs).
//  - Uses `listSessionLiveMetrics` which reads only primitive scalar counters in
//    `xvold` (zero array copies / zero CoW on the I/O hot path, zero actor hops
//    onto busy protocol sessions, and zero IORegistry walks).
//  - Rolling sparklines use a bounded 45-sample pure-Path renderer.
//

import AppKit
import SwiftUI
import XVolumeCore

private enum MonitorCadence: String, CaseIterable, Identifiable {
    case oneSecond = "1s"
    case twoSeconds = "2s"
    case fiveSeconds = "5s"
    case paused = "paused"

    var id: String { rawValue }

    var duration: Duration? {
        switch self {
        case .oneSecond:  return .seconds(1)
        case .twoSeconds: return .seconds(2)
        case .fiveSeconds: return .seconds(5)
        case .paused:     return nil
        }
    }

    var intervalSeconds: Double {
        switch self {
        case .oneSecond:  return 1.0
        case .twoSeconds: return 2.0
        case .fiveSeconds: return 5.0
        case .paused:     return 0.0
        }
    }

    var shortLabel: String {
        switch self {
        case .oneSecond:  return "1s"
        case .twoSeconds: return "2s"
        case .fiveSeconds: return "5s"
        case .paused:     return L10n.tr("sessions.live.paused")
        }
    }

    var menuTitle: String {
        switch self {
        case .oneSecond:  return L10n.tr("sessions.live.cadence_1s")
        case .twoSeconds: return L10n.tr("sessions.live.cadence_2s")
        case .fiveSeconds: return L10n.tr("sessions.live.cadence_5s")
        case .paused:     return L10n.tr("sessions.live.pause")
        }
    }
}

private struct SessionMetricHistory {
    static let maxSamples = 45
    var readBps: [Double] = []
    var writeBps: [Double] = []
    var totalIOPS: [Double] = []
    var latencyMs: [Double] = []

    mutating func append(_ delta: SessionRateDelta) {
        Self.push(delta.readBytesPerSecond, into: &readBps)
        Self.push(delta.writeBytesPerSecond, into: &writeBps)
        Self.push(delta.readIOPS + delta.writeIOPS, into: &totalIOPS)
        let combinedLat: Double = {
            switch (delta.intervalReadLatencyMs, delta.intervalWriteLatencyMs) {
            case let (r?, w?): return max(r, w)
            case let (r?, nil): return r
            case let (nil, w?): return w
            case (nil, nil): return 0
            }
        }()
        Self.push(combinedLat, into: &latencyMs)
    }

    private static func push(_ value: Double, into series: inout [Double]) {
        series.append(value.isFinite ? max(0, value) : 0)
        if series.count > maxSamples {
            series.removeFirst(series.count - maxSamples)
        }
    }
}

@MainActor
private final class SessionMonitorController: ObservableObject {
    @Published var cadence: MonitorCadence = .twoSeconds {
        didSet {
            if cadence == .paused {
                needsFreshBaseline = true
                deltaByHandle.removeAll()
            }
            restartLoop()
        }
    }
    @Published private(set) var isAppActive: Bool = NSApp.isActive
    @Published private(set) var latestByHandle: [String: SessionLiveMetrics] = [:]
    @Published private(set) var deltaByHandle: [String: SessionRateDelta] = [:]
    @Published private(set) var historyByHandle: [String: SessionMetricHistory] = [:]
    @Published private(set) var driverKitAttachment: DriverKitAttachmentInfo?
    @Published private(set) var driverKitStats: DriverKitStatsSnapshot?
    @Published private(set) var driverKitSoftwareIOEnabled: Bool?
    @Published private(set) var sampleDate: Date = Date()
    @Published private(set) var isRefreshingPercentiles = false
    @Published private(set) var liveMetricsSupported = true

    private let channel = DaemonLiveMonitorChannel()
    private var isVisible = false
    private var hasSessions = false
    private var needsFreshBaseline = true
    private var pollTask: Task<Void, Never>?
    private var inFlight = false
    private var onSessionSetChanged: (() -> Void)?

    deinit {
        channel.close()
    }

    func configure(hasSessions: Bool, onSessionSetChanged: @escaping () -> Void) {
        self.onSessionSetChanged = onSessionSetChanged
        let changed = self.hasSessions != hasSessions
        self.hasSessions = hasSessions
        if changed {
            if !hasSessions {
                latestByHandle.removeAll()
                deltaByHandle.removeAll()
                historyByHandle.removeAll()
                driverKitAttachment = nil
                driverKitStats = nil
                needsFreshBaseline = true
            }
            restartLoop()
        }
    }

    func setVisible(_ visible: Bool) {
        guard isVisible != visible else { return }
        isVisible = visible
        if !visible {
            needsFreshBaseline = true
            deltaByHandle.removeAll()
        }
        restartLoop()
    }

    func setAppActive(_ active: Bool) {
        guard isAppActive != active else { return }
        isAppActive = active
        if !active {
            needsFreshBaseline = true
            deltaByHandle.removeAll()
        }
        restartLoop()
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
        channel.close()
    }

    func refreshPercentiles(model: AppModel) async {
        guard !isRefreshingPercentiles else { return }
        isRefreshingPercentiles = true
        defer { isRefreshingPercentiles = false }
        await model.refreshSessions()
        await pollOnce()
    }

    private var shouldMaintainConnection: Bool {
        isVisible && isAppActive && hasSessions && liveMetricsSupported && cadence.duration != nil
    }

    private func restartLoop() {
        pollTask?.cancel()
        pollTask = nil

        guard shouldMaintainConnection, let interval = cadence.duration else {
            channel.close()
            return
        }

        pollTask = Task { [weak self] in
            guard let self else { return }
            await self.pollOnce()
            while !Task.isCancelled {
                guard (try? await Task.sleep(for: interval)) != nil else { break }
                guard !Task.isCancelled else { break }
                await self.pollOnce()
            }
        }
    }

    func pollOnce() async {
        guard !inFlight, liveMetricsSupported else { return }
        inFlight = true
        defer {
            inFlight = false
            if !shouldMaintainConnection {
                channel.close()
            }
        }

        do {
            let snapshot = try await channel.fetchLiveMetrics()
            guard !Task.isCancelled else { return }
            let previousHandles = Set(latestByHandle.keys)
            let maxDeltaGapSeconds = max(15.0, cadence.intervalSeconds * 3.5)
            let establishingBaseline = needsFreshBaseline
            needsFreshBaseline = false

            var nextLatest: [String: SessionLiveMetrics] = [:]
            nextLatest.reserveCapacity(snapshot.sessions.count)

            for item in snapshot.sessions {
                if !establishingBaseline,
                   let prev = latestByHandle[item.handle],
                   item.counters.sampledAtUptimeNanos > prev.counters.sampledAtUptimeNanos {
                    let gapSec = Double(item.counters.sampledAtUptimeNanos - prev.counters.sampledAtUptimeNanos) / 1_000_000_000.0
                    if gapSec <= maxDeltaGapSeconds {
                        let delta = SessionRateDelta.between(previous: prev.counters, current: item.counters)
                        deltaByHandle[item.handle] = delta
                        var hist = historyByHandle[item.handle] ?? SessionMetricHistory()
                        hist.append(delta)
                        historyByHandle[item.handle] = hist
                    } else {
                        deltaByHandle[item.handle] = .zero
                    }
                } else {
                    deltaByHandle[item.handle] = .zero
                }
                nextLatest[item.handle] = item
            }

            let activeHandles = Set(nextLatest.keys)
            for stale in deltaByHandle.keys where !activeHandles.contains(stale) {
                deltaByHandle.removeValue(forKey: stale)
                historyByHandle.removeValue(forKey: stale)
            }

            latestByHandle = nextLatest
            driverKitAttachment = snapshot.driverKitAttachment
            driverKitStats = snapshot.driverKitStats
            driverKitSoftwareIOEnabled = snapshot.driverKitSoftwareIOEnabled
            sampleDate = Date()

            if !previousHandles.isEmpty && activeHandles != previousHandles {
                onSessionSetChanged?()
            }
        } catch is CancellationError {
            return
        } catch {
            // If an older daemon lacks `listSessionLiveMetrics`, stop polling silently
            // instead of generating repeated XPC errors.
            if error.localizedDescription.contains("lightweight live session metrics") {
                liveMetricsSupported = false
                stop()
            }
        }
    }
}

struct SessionsView: View {
    @ObservedObject var model: AppModel
    @Binding var selected: SessionInfo.ID?
    @StateObject private var monitor = SessionMonitorController()

    private func displayName(for session: SessionInfo) -> String {
        if let matched = model.targets.first(where: {
            $0.targetIQN == session.targetIQN && $0.lun == session.lun
        }) {
            return matched.displayName
        }
        return session.targetIQN.split(separator: ":").last.map(String.init) ?? session.targetIQN
    }

    private var activeSession: SessionInfo? {
        model.sessions.first(where: { $0.id == selected }) ?? model.sessions.first
    }

    var body: some View {
        Group {
            if model.sessions.isEmpty {
                ContentUnavailableView {
                    Label(L10n.tr("sessions.empty.title"), systemImage: "waveform.path.ecg")
                } description: {
                    Text(L10n.tr("sessions.empty.description"))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let session = activeSession {
                VStack(spacing: 0) {
                    if model.sessions.count > 1 {
                        sessionSwitcherStrip
                        Divider()
                    }
                    SessionDetailDashboard(
                        title: displayName(for: session),
                        session: session,
                        live: monitor.latestByHandle[session.handle] ?? session.liveMetrics,
                        delta: monitor.deltaByHandle[session.handle] ?? .zero,
                        history: monitor.historyByHandle[session.handle] ?? SessionMetricHistory(),
                        dkAttachment: matchingDriverKitAttachment(for: session),
                        dkStats: matchingDriverKitAttachment(for: session) != nil ? monitor.driverKitStats : nil,
                        dkSoftwareIO: monitor.driverKitSoftwareIOEnabled ?? model.setup.driverKit.liveStatus?.softwareIOEnabled,
                        sampleDate: monitor.sampleDate,
                        cadence: $monitor.cadence,
                        isAppActive: monitor.isAppActive,
                        isRefreshingPercentiles: monitor.isRefreshingPercentiles,
                        onRefreshPercentiles: {
                            Task { await monitor.refreshPercentiles(model: model) }
                        }
                    )
                }
            }
        }
        .navigationTitle(L10n.tr("nav.sessions"))
        .onAppear {
            ensureValidSelection()
            monitor.configure(hasSessions: !model.sessions.isEmpty) {
                Task { await model.refreshSessions() }
            }
            monitor.setVisible(true)
            Task { await model.refreshSessions() }
        }
        .onDisappear {
            monitor.setVisible(false)
            monitor.stop()
        }
        .onChange(of: model.sessions.map(\.id)) { _, _ in
            ensureValidSelection()
            monitor.configure(hasSessions: !model.sessions.isEmpty) {
                Task { await model.refreshSessions() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            monitor.setAppActive(true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            monitor.setAppActive(false)
        }
    }

    private func matchingDriverKitAttachment(for session: SessionInfo) -> DriverKitAttachmentInfo? {
        let candidate = monitor.driverKitAttachment ?? model.setup.driverKit.liveStatus?.activeAttachment
        guard let candidate else { return nil }
        if candidate.sessionHandle == session.handle { return candidate }
        if candidate.targetIQN.caseInsensitiveCompare(session.targetIQN) == .orderedSame && candidate.lun == session.lun {
            return candidate
        }
        return nil
    }

    /// Compact horizontal session switcher shown ONLY when 2+ sessions are active,
    /// avoiding the cramped double-sidebar HSplitView layout.
    private var sessionSwitcherStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(model.sessions) { session in
                    let isSelected = session.id == activeSession?.id
                    let delta = monitor.deltaByHandle[session.handle]
                    let totalRate = (delta?.readBytesPerSecond ?? 0) + (delta?.writeBytesPerSecond ?? 0)
                    let live = monitor.latestByHandle[session.handle] ?? session.liveMetrics
                    let isDK = (live?.backend ?? session.backend) == .driverKit

                    Button {
                        selected = session.id
                    } label: {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(linkDotColor(live?.linkState ?? .connected))
                                .frame(width: 7, height: 7)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(displayName(for: session))
                                        .font(.callout.weight(.semibold))
                                        .lineLimit(1)
                                    ProtocolBadge(isNVMe: session.isNVMe)
                                    if isDK {
                                        PolicyChip(label: "DriverKit", systemImage: "bolt.shield.fill", tint: AppBrandTheme.accent)
                                    }
                                }
                                HStack(spacing: 6) {
                                    Text("\(session.isNVMe ? "NSID" : "LUN") \(session.lun)")
                                    if totalRate > 0 {
                                        Text("·")
                                        Text(TelemetryFormat.throughput(totalRate))
                                            .monospacedDigit()
                                    } else if let bytes = session.byteCount {
                                        Text("·")
                                        Text(TelemetryFormat.bytes(bytes))
                                    }
                                }
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(isSelected ? AppBrandTheme.accent.opacity(0.13) : Color(nsColor: .controlBackgroundColor))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(
                                    isSelected ? AppBrandTheme.accent.opacity(0.55) : Color.primary.opacity(0.08),
                                    lineWidth: isSelected ? 1.2 : 1
                                )
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func linkDotColor(_ state: SessionLinkState) -> Color {
        switch state {
        case .connected:  return .green
        case .recovering: return .orange
        case .degraded:   return .red
        }
    }

    private func ensureValidSelection() {
        guard !model.sessions.isEmpty else {
            selected = nil
            return
        }
        if let current = selected, model.sessions.contains(where: { $0.id == current }) {
            return
        }
        selected = model.sessions.first?.id
    }
}

private struct SessionDetailDashboard: View {
    let title: String
    let session: SessionInfo
    let live: SessionLiveMetrics?
    let delta: SessionRateDelta
    let history: SessionMetricHistory
    let dkAttachment: DriverKitAttachmentInfo?
    let dkStats: DriverKitStatsSnapshot?
    let dkSoftwareIO: Bool?
    let sampleDate: Date
    @Binding var cadence: MonitorCadence
    let isAppActive: Bool
    let isRefreshingPercentiles: Bool
    let onRefreshPercentiles: () -> Void

    @State private var showNegotiated = false

    private let kpiColumns = [
        GridItem(.adaptive(minimum: 295), spacing: 14),
    ]

    private let dkWideColumns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    private let dkCompactColumns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    private var effectiveBackend: VolumeStorageBackend? {
        live?.backend ?? session.backend ?? (dkAttachment != nil ? .driverKit : nil)
    }

    private var effectiveWriteThrough: Bool {
        live?.writeThrough ?? session.writeThrough
    }

    private var effectiveBarrierManaged: Bool {
        live?.barrierManagedWriteCache
            ?? session.barrierManagedWriteCache
            ?? (dkAttachment?.writeCacheBarrierVerified ?? false)
    }

    private var effectiveLinkState: SessionLinkState {
        live?.linkState ?? .connected
    }

    private var effectiveRecoveries: Int {
        max(live?.recoveryCount ?? 0, session.recoveryCount)
    }

    private var effectiveCounters: IOTelemetryLiveCounters {
        live?.counters ?? IOTelemetryLiveCounters()
    }

    private var showVolatileCacheWarning: Bool {
        session.writeCacheEnabled == true && !effectiveWriteThrough && !effectiveBarrierManaged
    }

    private var durabilityChip: (label: String, icon: String, tint: Color) {
        if effectiveWriteThrough {
            return (L10n.tr("sessions.durability.fua"), "checkmark.shield.fill", .green)
        }
        if effectiveBarrierManaged {
            return (L10n.tr("sessions.durability.barrier"), "shield.lefthalf.filled.badge.checkmark", .teal)
        }
        return (L10n.tr("sessions.durability.cached"), "exclamationmark.triangle.fill", .orange)
    }

    private var interfaceText: String {
        let name = live?.interfaceName ?? session.interfaceName
        let from = live?.interfaceFallbackFrom ?? session.interfaceFallbackFrom
        guard let name else { return L10n.tr("common.none") }
        guard let from else { return name }
        return L10n.fmt("sessions.field.interface_fallback", name, from)
    }

    private var uptimeText: String {
        guard let started = live?.startedAt ?? session.startedAt ?? dkAttachment?.attachedAt else {
            return L10n.tr("common.none")
        }
        return TelemetryFormat.duration(max(0, sampleDate.timeIntervalSince(started)))
    }

    private var linkStateLabel: String {
        switch effectiveLinkState {
        case .connected:  return L10n.tr("sessions.link.connected")
        case .recovering: return L10n.tr("sessions.link.recovering")
        case .degraded:   return L10n.tr("sessions.link.degraded")
        }
    }

    private var linkStateColor: Color {
        switch effectiveLinkState {
        case .connected:  return .green
        case .recovering: return .orange
        case .degraded:   return .red
        }
    }

    private var diagnosticsReportText: String {
        let c = effectiveCounters
        var lines: [String] = []
        lines.append("# \(L10n.tr("app.name")) Session Diagnostics")
        lines.append("- Target: \(title) (\(session.targetIQN))")
        lines.append("- Protocol: \(session.isNVMe ? "NVMe/TCP" : "iSCSI") · \(session.isNVMe ? "NSID" : "LUN") \(session.lun)")
        if let backend = effectiveBackend {
            lines.append("- Storage Engine: \(backend == .driverKit ? "DriverKit" : "FSKit")")
        }
        if let dk = dkAttachment {
            if let dev = dk.devicePath { lines.append("- Block Device: \(dev)") }
            if !dk.volumePaths.isEmpty { lines.append("- Mount Paths: \(dk.volumePaths.joined(separator: ", "))") }
            lines.append("- Mount Flags: noowners=\(dk.ownersIgnored.map(String.init) ?? "n/a"), noatime=\(dk.noATime.map(String.init) ?? "n/a"), barrierVerified=\(dk.writeCacheBarrierVerified)")
        }
        if let bytes = session.byteCount, let bs = session.blockSize, let count = session.blockCount {
            lines.append("- Geometry: \(TelemetryFormat.bytes(bytes)) (\(count) × \(bs) B)")
        }
        lines.append("- Link: \(linkStateLabel) · Interface: \(interfaceText) · Uptime: \(uptimeText) · Recoveries: \(effectiveRecoveries)")
        let durabilityMode = effectiveWriteThrough ? "FUA Write-Through" : (effectiveBarrierManaged ? "Kernel Barrier-Managed Write Cache" : "Relaxed / Cached")
        lines.append("- Durability: \(durabilityMode) · Target Write Cache: \(session.writeCacheEnabled.map { $0 ? "ON" : "OFF" } ?? "Unknown")")
        if let policy = session.backendSchedulerPolicy {
            lines.append("- Scheduler Policy: \(policy)")
        }
        if let maxWrite = session.maximumWriteCommandBytes {
            lines.append("- Max Write Command: \(TelemetryFormat.bytes(UInt64(max(0, maxWrite))))")
        }
        lines.append("")
        lines.append("## Live Metrics")
        lines.append("- Read: \(TelemetryFormat.throughput(delta.readBytesPerSecond)) (\(TelemetryFormat.iops(delta.readIOPS)) IOPS), total=\(c.readOps) ops / \(TelemetryFormat.bytes(c.readBytes))")
        lines.append("- Write: \(TelemetryFormat.throughput(delta.writeBytesPerSecond)) (\(TelemetryFormat.iops(delta.writeIOPS)) IOPS), total=\(c.writeOps) ops / \(TelemetryFormat.bytes(c.writeBytes))")
        let slowCount = max(live?.slowOperationCount ?? session.slowOperationCount ?? 0, Int(min(c.slowOperationCount, UInt64(Int.max))))
        let longestMs = max(live?.longestOperationMs ?? session.longestOperationMs ?? 0, c.longestLatencyMs)
        lines.append("- Latency: slow(>=1s)=\(slowCount), longest=\(TelemetryFormat.milliseconds(longestMs)), flushAvg=\(c.cumulativeMeanFlushLatencyMs.map(TelemetryFormat.milliseconds) ?? "n/a"), flushMax=\(TelemetryFormat.milliseconds(Double(c.flushLatencyMaxNanos) / 1_000_000.0))")
        lines.append("- Queue: currentInFlight=\(c.currentInFlightCommands) cmds (\(TelemetryFormat.bytes(UInt64(max(0, c.currentInFlightBytes))))), peak=\(c.maxInFlightCommands) cmds (\(TelemetryFormat.bytes(UInt64(max(0, c.maxInFlightBytes)))))")
        lines.append("- Efficiency: coalesced=\(c.coalescedWriteGroupCount) groups (\(c.coalescedWriteRequestCount) reqs), cacheHits=\(c.cacheHitCount)/\(c.totalCacheLookups), flushes=\(c.flushOps), fua=\(c.fuaWriteCount), nonFua=\(c.nonFuaWriteCount), backpressure=\(c.backpressureWaitCount), conflicts=\(c.rangeConflictWaitCount), rmw=\(c.partialBlockRMWCount)")
        if let stats = dkStats {
            lines.append("- DriverKit HBA: parked=\(stats.parked) fetched=\(stats.fetched) completed=\(stats.completed) inflight=\(stats.inflight) parkFull=\(stats.parkFull) wdFail=\(stats.watchdogFail) aborted=\(stats.aborted) zombies=\(stats.zombies) truncated=\(stats.truncated) tick=\(stats.watchdogTick)")
        }
        if let t = session.backendTelemetry {
            lines.append("")
            lines.append("## Percentile Telemetry (\(t.generatedAtISO8601))")
            lines.append("- Read Latency: P50=\(TelemetryFormat.milliseconds(t.requestReadLatencyMs.p50Ms)), P95=\(TelemetryFormat.milliseconds(t.requestReadLatencyMs.p95Ms)), P99=\(TelemetryFormat.milliseconds(t.requestReadLatencyMs.p99Ms)), Max=\(TelemetryFormat.milliseconds(t.requestReadLatencyMs.maxMs))")
            lines.append("- Write Latency: P50=\(TelemetryFormat.milliseconds(t.requestWriteLatencyMs.p50Ms)), P95=\(TelemetryFormat.milliseconds(t.requestWriteLatencyMs.p95Ms)), P99=\(TelemetryFormat.milliseconds(t.requestWriteLatencyMs.p99Ms)), Max=\(TelemetryFormat.milliseconds(t.requestWriteLatencyMs.maxMs))")
        }
        if !session.negotiated.isEmpty {
            lines.append("")
            lines.append("## Negotiated Parameters")
            for key in session.negotiated.keys.sorted() {
                lines.append("- \(key): \(session.negotiated[key] ?? "")")
            }
        }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerCard

                if showVolatileCacheWarning {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(L10n.tr("sessions.warning.volatile_cache"))
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
                    )
                }

                liveMetricsGrid

                if let dkAttachment {
                    driverKitHBACard(attachment: dkAttachment, stats: dkStats)
                }

                deviceAndLinkCard

                if !session.negotiated.isEmpty {
                    negotiatedCard
                }
            }
            .padding(20)
        }
    }

    // MARK: - Header & Live Monitor Controls

    private var headerTitleRow: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(linkStateColor)
                .frame(width: 9, height: 9)
            Text(title)
                .font(.title3.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.tail)
            ProtocolBadge(isNVMe: session.isNVMe)
        }
    }

    private var headerControlButtons: some View {
        HStack(spacing: 8) {
            cadenceMenu
            Button(action: onRefreshPercentiles) {
                HStack(spacing: 4) {
                    if isRefreshingPercentiles {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .medium))
                    }
                    Text(L10n.tr("sessions.live.refresh_percentiles"))
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(isRefreshingPercentiles)
            .fixedSize()

            CopyFeedbackButton(
                textToCopy: diagnosticsReportText,
                title: L10n.tr("sessions.action.copy_diagnostics")
            )
            .fixedSize()
        }
    }

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 12) {
                    headerTitleRow
                    Spacer(minLength: 12)
                    headerControlButtons
                }
                VStack(alignment: .leading, spacing: 10) {
                    headerTitleRow
                    FlowLayout(spacing: 8, lineSpacing: 6) {
                        cadenceMenu
                        Button(action: onRefreshPercentiles) {
                            HStack(spacing: 4) {
                                if isRefreshingPercentiles {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 11, weight: .medium))
                                }
                                Text(L10n.tr("sessions.live.refresh_percentiles"))
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isRefreshingPercentiles)
                        .fixedSize()

                        CopyFeedbackButton(
                            textToCopy: diagnosticsReportText,
                            title: L10n.tr("sessions.action.copy_diagnostics")
                        )
                        .fixedSize()
                    }
                }
            }

            FlowLayout(spacing: 6, lineSpacing: 5) {
                if let backend = effectiveBackend {
                    PolicyChip(
                        label: backend == .driverKit ? "DriverKit" : "FSKit",
                        systemImage: backend == .driverKit ? "bolt.shield.fill" : "externaldrive.connected.to.line.below",
                        tint: backend == .driverKit ? AppBrandTheme.accent : .teal
                    )
                }
                let dur = durabilityChip
                PolicyChip(label: dur.label, systemImage: dur.icon, tint: dur.tint)
                PolicyChip(label: "\(linkStateLabel) · \(uptimeText)", systemImage: "clock", tint: linkStateColor)
                if effectiveRecoveries > 0 {
                    PolicyChip(
                        label: L10n.fmt("sessions.recovered_badge", String(effectiveRecoveries)),
                        systemImage: "arrow.triangle.2.circlepath",
                        tint: .orange
                    )
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                Text(session.targetIQN)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(L10n.tr("sessions.live.low_overhead_hint"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    private var cadenceMenu: some View {
        let isLive = cadence != .paused && isAppActive
        let labelText: String = {
            if cadence == .paused { return L10n.tr("sessions.live.paused") }
            if !isAppActive { return L10n.tr("sessions.live.background_paused") }
            return L10n.fmt("sessions.live.active", cadence.shortLabel)
        }()
        return Menu {
            ForEach(MonitorCadence.allCases) { option in
                Button {
                    cadence = option
                } label: {
                    if cadence == option {
                        Label(option.menuTitle, systemImage: "checkmark")
                    } else {
                        Text(option.menuTitle)
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(isLive ? Color.green : Color.secondary.opacity(0.5))
                    .frame(width: 6, height: 6)
                Text(labelText)
                    .font(.caption.weight(.medium).monospacedDigit())
                    .lineLimit(1)
            }
        }
        .menuStyle(.borderedButton)
        .controlSize(.small)
        .fixedSize()
    }

    // MARK: - 4 Key Live Performance Cards

    private var liveMetricsGrid: some View {
        LazyVGrid(columns: kpiColumns, spacing: 14) {
            readThroughputCard
            writeThroughputCard
            latencyCard
            queueAndPipelineCard
        }
    }

    private var readThroughputCard: some View {
        let c = effectiveCounters
        let peakBps = history.readBps.max() ?? 0
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(AppBrandTheme.iscsiTint)
                Text(L10n.tr("sessions.kpi.read_throughput"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                PolicyChip(
                    label: L10n.fmt("sessions.kpi.iops_unit", TelemetryFormat.iops(delta.readIOPS)),
                    systemImage: "speedometer",
                    tint: AppBrandTheme.iscsiTint
                )
            }

            Text(TelemetryFormat.throughput(delta.readBytesPerSecond))
                .font(.system(.title2, design: .rounded).weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            LiveSparkline(
                values: history.readBps,
                maxSamples: SessionMetricHistory.maxSamples,
                tint: AppBrandTheme.iscsiTint,
                peakLabel: peakBps > 0 ? L10n.fmt("sessions.kpi.spark_peak", TelemetryFormat.throughput(peakBps)) : nil
            )

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text(L10n.fmt("sessions.kpi.total_ops_bytes", TelemetryFormat.compactCount(c.readOps), TelemetryFormat.bytes(c.readBytes)))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if c.readOps > 0 {
                        Text(L10n.fmt("sessions.kpi.avg_io_size", TelemetryFormat.bytes(UInt64(max(0, c.averageReadSizeBytes)))))
                            .lineLimit(1)
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.fmt("sessions.kpi.total_ops_bytes", TelemetryFormat.compactCount(c.readOps), TelemetryFormat.bytes(c.readBytes)))
                        .lineLimit(1)
                    if c.readOps > 0 {
                        Text(L10n.fmt("sessions.kpi.avg_io_size", TelemetryFormat.bytes(UInt64(max(0, c.averageReadSizeBytes)))))
                            .lineLimit(1)
                    }
                }
            }
            .font(.system(.caption2, design: .monospaced))
            .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    private var writeThroughputCard: some View {
        let c = effectiveCounters
        let peakBps = history.writeBps.max() ?? 0
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(AppBrandTheme.accent)
                Text(L10n.tr("sessions.kpi.write_throughput"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                PolicyChip(
                    label: L10n.fmt("sessions.kpi.iops_unit", TelemetryFormat.iops(delta.writeIOPS)),
                    systemImage: "speedometer",
                    tint: AppBrandTheme.accent
                )
            }

            Text(TelemetryFormat.throughput(delta.writeBytesPerSecond))
                .font(.system(.title2, design: .rounded).weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            LiveSparkline(
                values: history.writeBps,
                maxSamples: SessionMetricHistory.maxSamples,
                tint: AppBrandTheme.accent,
                peakLabel: peakBps > 0 ? L10n.fmt("sessions.kpi.spark_peak", TelemetryFormat.throughput(peakBps)) : nil
            )

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text(L10n.fmt("sessions.kpi.total_ops_bytes", TelemetryFormat.compactCount(c.writeOps), TelemetryFormat.bytes(c.writeBytes)))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if c.writeOps > 0 {
                        Text(L10n.fmt("sessions.kpi.avg_io_size", TelemetryFormat.bytes(UInt64(max(0, c.averageWriteSizeBytes)))))
                            .lineLimit(1)
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.fmt("sessions.kpi.total_ops_bytes", TelemetryFormat.compactCount(c.writeOps), TelemetryFormat.bytes(c.writeBytes)))
                        .lineLimit(1)
                    if c.writeOps > 0 {
                        Text(L10n.fmt("sessions.kpi.avg_io_size", TelemetryFormat.bytes(UInt64(max(0, c.averageWriteSizeBytes)))))
                            .lineLimit(1)
                    }
                }
            }
            .font(.system(.caption2, design: .monospaced))
            .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    private var latencyCard: some View {
        let c = effectiveCounters
        let t = session.backendTelemetry
        let rLive = delta.intervalReadLatencyMs ?? c.cumulativeMeanReadLatencyMs
        let wLive = delta.intervalWriteLatencyMs ?? c.cumulativeMeanWriteLatencyMs
        let flushLive = delta.intervalFlushLatencyMs ?? c.cumulativeMeanFlushLatencyMs
        let flushMaxMs = max(
            Double(c.flushLatencyMaxNanos) / 1_000_000.0,
            t?.requestFlushLatencyMs.maxMs ?? 0
        )
        let slowCount = max(
            live?.slowOperationCount ?? session.slowOperationCount ?? 0,
            Int(min(c.slowOperationCount, UInt64(Int.max)))
        )
        let longestMs = max(
            live?.longestOperationMs ?? session.longestOperationMs ?? 0,
            max(c.longestLatencyMs, flushMaxMs)
        )
        let peakLat = history.latencyMs.max() ?? 0

        let headline: String = {
            if rLive == nil && wLive == nil {
                return L10n.tr("sessions.kpi.no_io")
            }
            return L10n.fmt(
                "sessions.kpi.live_rw_latency",
                rLive.map(TelemetryFormat.milliseconds) ?? L10n.tr("common.none"),
                wLive.map(TelemetryFormat.milliseconds) ?? L10n.tr("common.none")
            )
        }()

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "timer")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.teal)
                Text(L10n.tr("sessions.kpi.latency"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if slowCount > 0 {
                    PolicyChip(label: "≥1s: \(slowCount)", systemImage: "exclamationmark.triangle.fill", tint: .orange)
                }
            }

            Text(headline)
                .font(.system(.title3, design: .rounded).weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            LiveSparkline(
                values: history.latencyMs,
                maxSamples: SessionMetricHistory.maxSamples,
                tint: .teal,
                peakLabel: peakLat > 0 ? L10n.fmt("sessions.kpi.spark_peak", TelemetryFormat.milliseconds(peakLat)) : nil
            )

            VStack(alignment: .leading, spacing: 3) {
                if let t, t.requestReadLatencyMs.sampleCount > 0 {
                    Text(L10n.fmt(
                        "sessions.kpi.read_p50_p95",
                        TelemetryFormat.milliseconds(t.requestReadLatencyMs.p50Ms),
                        TelemetryFormat.milliseconds(t.requestReadLatencyMs.p95Ms),
                        TelemetryFormat.milliseconds(t.requestReadLatencyMs.p99Ms)
                    ))
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                }
                if let t, t.requestWriteLatencyMs.sampleCount > 0 {
                    Text(L10n.fmt(
                        "sessions.kpi.write_p50_p95",
                        TelemetryFormat.milliseconds(t.requestWriteLatencyMs.p50Ms),
                        TelemetryFormat.milliseconds(t.requestWriteLatencyMs.p95Ms),
                        TelemetryFormat.milliseconds(t.requestWriteLatencyMs.p99Ms)
                    ))
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                }
                if let flushLive, flushMaxMs > 0 {
                    Text(L10n.fmt(
                        "sessions.kpi.flush_latency",
                        TelemetryFormat.milliseconds(flushLive),
                        TelemetryFormat.milliseconds(flushMaxMs)
                    ))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                }
                if longestMs > 0 {
                    Text(L10n.fmt("sessions.kpi.slow_ops", String(slowCount), TelemetryFormat.milliseconds(longestMs)))
                        .foregroundStyle(slowCount > 0 ? Color.orange : Color.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
            }
            .font(.system(.caption2, design: .monospaced))
            .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    private var queueAndPipelineCard: some View {
        let c = effectiveCounters
        let peakCap = max(1, c.maxInFlightCommands)
        let queueFill = min(1.0, Double(max(0, c.currentInFlightCommands)) / Double(peakCap))
        let hasContention = c.backpressureWaitCount > 0 || c.rangeConflictWaitCount > 0 || c.partialBlockRMWCount > 0

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "square.stack.3d.forward.dottedline")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(AppBrandTheme.aurora)
                Text(L10n.tr("sessions.kpi.queue_pipeline"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 4)
                if let hitRatio = c.cacheHitRatio {
                    PolicyChip(
                        label: L10n.fmt("sessions.kpi.cache_hit_short", TelemetryFormat.percent(hitRatio)),
                        systemImage: "memorychip",
                        tint: .teal
                    )
                }
            }

            Text(L10n.fmt("sessions.kpi.inflight_now_peak", String(c.currentInFlightCommands), String(c.maxInFlightCommands)))
                .font(.system(.title3, design: .rounded).weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            // Queue utilization bar
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(AppBrandTheme.aurora.gradient)
                        .frame(width: max(c.currentInFlightCommands > 0 ? 6 : 0, geo.size.width * queueFill))
                }
            }
            .frame(height: 6)
            .padding(.vertical, 4)

            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.fmt(
                    "sessions.kpi.inflight_bytes",
                    TelemetryFormat.bytes(UInt64(max(0, c.currentInFlightBytes))),
                    TelemetryFormat.bytes(UInt64(max(0, c.maxInFlightBytes)))
                ))
                .lineLimit(1)
                .minimumScaleFactor(0.85)

                if c.coalescedWriteGroupCount > 0, let factor = c.coalesceMergeFactor {
                    Text(L10n.fmt(
                        "sessions.kpi.coalesce_ratio",
                        TelemetryFormat.compactCount(c.coalescedWriteGroupCount),
                        String(format: "%.1f", factor)
                    ))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                }

                Text(L10n.fmt(
                    "sessions.kpi.flush_fua_short",
                    TelemetryFormat.compactCount(c.flushOps),
                    TelemetryFormat.compactCount(c.fuaWriteCount)
                ))
                .lineLimit(1)
                .minimumScaleFactor(0.85)

                if hasContention {
                    Text(L10n.fmt(
                        "sessions.kpi.contention_short",
                        TelemetryFormat.compactCount(c.backpressureWaitCount),
                        TelemetryFormat.compactCount(c.rangeConflictWaitCount),
                        TelemetryFormat.compactCount(c.partialBlockRMWCount)
                    ))
                    .foregroundStyle(c.backpressureWaitCount > 0 ? Color.orange : Color.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                }
            }
            .font(.system(.caption2, design: .monospaced))
            .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    // MARK: - DriverKit Virtual SCSI HBA Card

    private func driverKitHBACard(attachment: DriverKitAttachmentInfo, stats: DriverKitStatsSnapshot?) -> some View {
        let anomalyCount = (stats?.watchdogFail ?? 0) + (stats?.aborted ?? 0) + (stats?.zombies ?? 0) + (stats?.truncated ?? 0)
        let isHealthy = anomalyCount == 0

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "bolt.shield.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(AppBrandTheme.accent)
                Text(L10n.tr("sessions.section.driverkit_hba"))
                    .font(.headline)
                    .lineLimit(1)
                Spacer(minLength: 8)
                PolicyChip(
                    label: isHealthy ? L10n.tr("sessions.dk.healthy") : L10n.tr("sessions.dk.attention"),
                    systemImage: isHealthy ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                    tint: isHealthy ? .green : .orange
                )
            }

            FlowLayout(spacing: 6, lineSpacing: 5) {
                if let softwareIO = dkSoftwareIO {
                    PolicyChip(
                        label: softwareIO ? "Software I/O 64 KiB" : "macOS 27.2 Bounce-Safe 4 KiB",
                        systemImage: "cpu",
                        tint: AppBrandTheme.accent
                    )
                }
                if attachment.writeCacheBarrierVerified {
                    PolicyChip(
                        label: L10n.tr("sessions.dk.chip_barrier"),
                        systemImage: "checkmark.shield.fill",
                        tint: .green
                    )
                }
                if let ownersIgnored = attachment.ownersIgnored {
                    PolicyChip(
                        label: ownersIgnored ? L10n.tr("sessions.dk.chip_noowners") : L10n.tr("sessions.dk.chip_owners"),
                        systemImage: ownersIgnored ? "person.crop.circle.badge.checkmark" : "lock.fill",
                        tint: ownersIgnored ? .teal : .orange
                    )
                }
                if attachment.noATime == true {
                    PolicyChip(
                        label: L10n.tr("sessions.dk.chip_noatime"),
                        systemImage: "bolt.fill",
                        tint: .secondary
                    )
                }
            }

            if let stats {
                ViewThatFits(in: .horizontal) {
                    LazyVGrid(columns: dkWideColumns, spacing: 10) {
                        driverKitStatTiles(attachment: attachment, stats: stats, anomalyCount: anomalyCount, isHealthy: isHealthy)
                    }
                    .frame(minWidth: 560)

                    LazyVGrid(columns: dkCompactColumns, spacing: 10) {
                        driverKitStatTiles(attachment: attachment, stats: stats, anomalyCount: anomalyCount, isHealthy: isHealthy)
                    }
                }
            }
        }
        .padding(16)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    @ViewBuilder
    private func driverKitStatTiles(
        attachment: DriverKitAttachmentInfo,
        stats: DriverKitStatsSnapshot,
        anomalyCount: UInt64,
        isHealthy: Bool
    ) -> some View {
        dkStatTile(
            title: L10n.tr("sessions.dk.completed"),
            value: TelemetryFormat.compactCount(stats.completed),
            subtitle: L10n.fmt("sessions.dk.completed_sub", TelemetryFormat.compactCount(stats.parked)),
            tint: AppBrandTheme.accent
        )
        dkStatTile(
            title: L10n.tr("sessions.dk.inflight"),
            value: String(stats.inflight),
            subtitle: L10n.fmt("sessions.dk.inflight_sub", TelemetryFormat.compactCount(stats.parkFull)),
            tint: AppBrandTheme.aurora
        )
        dkStatTile(
            title: L10n.tr("sessions.dk.anomalies"),
            value: String(anomalyCount),
            subtitle: L10n.fmt(
                "sessions.dk.anomalies_sub",
                String(stats.watchdogFail),
                String(stats.aborted),
                String(stats.zombies)
            ),
            tint: isHealthy ? .green : .orange
        )
        dkStatTile(
            title: L10n.tr("sessions.dk.heartbeat"),
            value: "#\(stats.watchdogTick)",
            subtitle: attachment.devicePath ?? "Target 0",
            tint: .secondary
        )
    }

    private func dkStatTile(title: String, value: String, subtitle: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.system(.callout, design: .rounded).weight(.semibold).monospacedDigit())
                .foregroundStyle(tint == .secondary ? .primary : tint)
                .lineLimit(1)
            Text(subtitle)
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .textBackgroundColor).opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        )
    }

    // MARK: - Device & Link Info Card

    private var deviceAndLinkCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.tr("sessions.section.device"))
                .font(.headline)

            Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 7) {
                detailGridRow(
                    session.isNVMe ? L10n.tr("sessions.field.subsystem") : L10n.tr("sessions.field.target"),
                    session.targetIQN
                )
                detailGridRow(
                    session.isNVMe ? L10n.tr("sessions.field.nsid") : L10n.tr("sessions.field.lun"),
                    String(session.lun)
                )
                if let backend = effectiveBackend {
                    detailGridRow(
                        L10n.tr("sessions.field.backend"),
                        backend == .driverKit ? "DriverKit (io.wangan.xvolume.dext)" : "FSKit (xVolumeFSExtension)"
                    )
                }
                if let dev = dkAttachment?.devicePath {
                    detailGridRow(L10n.tr("sessions.field.bsd_device"), dev)
                }
                if let paths = dkAttachment?.volumePaths, !paths.isEmpty {
                    detailGridRow(L10n.tr("sessions.field.mount_path"), paths.joined(separator: ", "))
                }
                if let bytes = session.byteCount {
                    let geo: String = {
                        if let bs = session.blockSize, let count = session.blockCount {
                            return "\(TelemetryFormat.bytes(bytes)) (\(count) × \(bs) B)"
                        }
                        return TelemetryFormat.bytes(bytes)
                    }()
                    detailGridRow(L10n.tr("sessions.field.capacity"), geo)
                }
                detailGridRow(L10n.tr("sessions.field.link_state"), "\(linkStateLabel) · \(uptimeText)")
                detailGridRow(L10n.tr("sessions.field.interface"), interfaceText)
                if let gen = live?.connectionGeneration, gen > 0 {
                    detailGridRow(L10n.tr("sessions.field.generation"), "#\(gen)")
                }
                detailGridRow(L10n.tr("sessions.field.recoveries"), String(effectiveRecoveries))
                detailGridRow(
                    L10n.tr("sessions.field.write_cache"),
                    session.writeCacheEnabled.map {
                        $0 ? L10n.tr("sessions.field.write_cache_on") : L10n.tr("sessions.field.write_cache_off")
                    } ?? L10n.tr("sessions.field.write_cache_unknown")
                )
                detailGridRow(
                    L10n.tr("sessions.field.write_through"),
                    effectiveWriteThrough
                        ? L10n.tr("sessions.field.write_through_on")
                        : (effectiveBarrierManaged
                            ? L10n.tr("sessions.field.write_through_barrier")
                            : L10n.tr("sessions.field.write_through_off"))
                )
                if let policy = session.backendSchedulerPolicy {
                    detailGridRow(L10n.tr("sessions.field.scheduler"), policy)
                }
                if let maxWrite = session.maximumWriteCommandBytes, maxWrite > 0 {
                    detailGridRow(L10n.tr("sessions.field.max_write"), TelemetryFormat.bytes(UInt64(maxWrite)))
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    private var negotiatedCard: some View {
        DisclosureGroup(isExpanded: $showNegotiated) {
            Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 6) {
                ForEach(session.negotiated.keys.sorted(), id: \.self) { key in
                    detailGridRow(key, session.negotiated[key] ?? "")
                }
            }
            .padding(.top, 10)
        } label: {
            Text(L10n.tr("sessions.section.negotiated"))
                .font(.headline)
        }
        .padding(16)
        .background(cardBackground)
        .overlay(cardBorder)
    }

    @ViewBuilder
    private func detailGridRow(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
                .font(.caption)
                .fixedSize(horizontal: true, vertical: false)
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
    }

    private var cardBorder: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
    }
}
