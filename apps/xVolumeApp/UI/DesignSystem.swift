//
//  DesignSystem.swift
//  Brand theme and shared native macOS UI components for xVolume.
//

import AppKit
import SwiftUI
import XVolumeCore

enum AppBrandTheme {
    static let accent = Color(red: 0.357, green: 0.239, blue: 0.961)       // Electric Violet #5B3DF5
    static let deepIndigo = Color(red: 0.118, green: 0.086, blue: 0.337)   // Deep Space Indigo #1E1656
    static let aurora = Color(red: 0.133, green: 0.827, blue: 0.933)       // Aurora Cyan #22D3EE
    static let iscsiTint = Color(red: 0.220, green: 0.455, blue: 0.965)    // Cobalt #3874F6

    static var heroGradient: LinearGradient {
        LinearGradient(
            colors: [accent, deepIndigo],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static let menuBarIdleSymbol = "square.stack.3d.up"
    static let menuBarActiveSymbol = "square.stack.3d.up.fill"
    static let menuBarWarningSymbol = "exclamationmark.triangle.fill"

    static var appVersionString: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.9.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        if let build, !build.isEmpty {
            return "v\(short) (\(build))"
        }
        return "v\(short)"
    }

    @MainActor
    static let appIconImage: NSImage = {
        if let url = Bundle.main.builtInPlugInsURL?.appendingPathComponent(
            "xVolume Dock.docktileplugin/Contents/Resources/DockIcon.png"
        ), let img = NSImage(contentsOf: url) {
            return img
        }
        return NSApp.applicationIconImage ?? NSImage(size: NSSize(width: 64, height: 64))
    }()
}

// MARK: - Protocol & Policy Badges

struct ProtocolBadge: View {
    let kind: VolumeProtocolKind

    init(kind: VolumeProtocolKind) {
        self.kind = kind
    }

    init(isNVMe: Bool) {
        self.kind = isNVMe ? .nvmeTCP : .iscsi
    }

    private var label: String {
        switch kind {
        case .iscsi:       return "iSCSI"
        case .nvmeTCP:     return "NVMe/TCP"
        case .nvmeRDMA:    return "NVMe/RDMA"
        case .nbd:         return "NBD"
        case .rbd:         return "RBD"
        case .aoe:         return "AoE"
        case .smb:         return "SMB"
        case .nfs:         return "NFS"
        case .s3:          return "S3"
        case .virtualDisk: return "Virtual"
        }
    }

    private var tint: Color {
        switch kind {
        case .iscsi:                return AppBrandTheme.iscsiTint
        case .nvmeTCP, .nvmeRDMA:   return AppBrandTheme.aurora
        case .nbd, .rbd, .aoe:      return AppBrandTheme.accent
        case .smb, .nfs:            return .orange
        case .s3:                   return .mint
        case .virtualDisk:          return .pink
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(tint)
                .frame(width: 5, height: 5)
            Text(label)
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(tint.opacity(0.13), in: Capsule())
        .overlay(Capsule().strokeBorder(tint.opacity(0.30), lineWidth: 0.5))
        .fixedSize(horizontal: true, vertical: false)
    }
}

struct PolicyChip: View {
    let label: String
    let systemImage: String
    var tint: Color = .secondary

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.system(size: 9.5, weight: .semibold))
            Text(label)
                .font(.system(size: 10.5, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(tint.opacity(0.11), in: Capsule())
        .fixedSize(horizontal: true, vertical: false)
    }
}

/// Native wrapping flow layout for badge/chip rows so tags wrap cleanly onto a
/// second row instead of colliding or truncating when the window narrows.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var cursorX: CGFloat = 0
        var cursorY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let natural = subview.sizeThatFits(.unspecified)
            let clampedWidth = maxWidth.isFinite ? min(natural.width, max(0, maxWidth)) : natural.width
            let size = clampedWidth < natural.width
                ? subview.sizeThatFits(ProposedViewSize(width: clampedWidth, height: nil))
                : natural
            if cursorX > 0 && cursorX + size.width > maxWidth + 0.5 {
                cursorY += rowHeight + lineSpacing
                cursorX = 0
                rowHeight = 0
            }
            usedWidth = max(usedWidth, cursorX + size.width)
            cursorX += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: min(maxWidth, usedWidth), height: cursorY + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = max(0, bounds.width)
        var cursorX = bounds.minX
        var cursorY = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let natural = subview.sizeThatFits(.unspecified)
            let clampedWidth = min(natural.width, maxWidth)
            let size = clampedWidth < natural.width
                ? subview.sizeThatFits(ProposedViewSize(width: clampedWidth, height: nil))
                : natural
            if cursorX > bounds.minX && cursorX + size.width > bounds.maxX + 0.5 {
                cursorY += rowHeight + lineSpacing
                cursorX = bounds.minX
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: cursorX, y: cursorY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: size.width, height: size.height)
            )
            cursorX += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// Ultra-lightweight pure-Path sparkline for live session telemetry cards
/// (avoids Swift Charts allocation overhead during periodic monitoring ticks).
/// Samples are right-aligned onto fixed `maxSamples` time slots so incoming
/// points scroll smoothly from right to left without horizontal jumping.
struct LiveSparkline: View {
    let values: [Double]
    var maxSamples: Int = 45
    var tint: Color = AppBrandTheme.accent
    var height: CGFloat = 34
    var peakLabel: String? = nil

    var body: some View {
        let clean = values.suffix(max(2, maxSamples)).map { ($0.isFinite && $0 > 0) ? $0 : 0.0 }
        let rawPeak = clean.max() ?? 0
        let peak = max(rawPeak, 1e-6)
        let hasActivity = rawPeak > 0
        let slots = max(2, maxSamples)

        VStack(alignment: .trailing, spacing: 2) {
            if let peakLabel {
                Text(hasActivity ? peakLabel : " ")
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .opacity(hasActivity ? 1 : 0)
            }

            GeometryReader { geo in
                let w = max(0, geo.size.width - 3)
                let h = geo.size.height

                ZStack(alignment: .topLeading) {
                    // Subtle baseline
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: h - 1))
                        p.addLine(to: CGPoint(x: geo.size.width, y: h - 1))
                    }
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)

                    if clean.count >= 2 && w > 4 && h > 4 {
                        let stepX = w / CGFloat(slots - 1)
                        let startSlot = slots - clean.count
                        let pts: [CGPoint] = clean.enumerated().map { idx, val in
                            let norm = hasActivity ? min(1.0, max(0.0, val / peak)) : 0.0
                            let x = CGFloat(startSlot + idx) * stepX
                            let y = h - 2 - CGFloat(norm) * (h - 6)
                            return CGPoint(x: x, y: y)
                        }

                        Path { p in
                            p.move(to: CGPoint(x: pts[0].x, y: h - 1))
                            for pt in pts { p.addLine(to: pt) }
                            p.addLine(to: CGPoint(x: pts[pts.count - 1].x, y: h - 1))
                            p.closeSubpath()
                        }
                        .fill(
                            LinearGradient(
                                colors: [tint.opacity(hasActivity ? 0.24 : 0.06), tint.opacity(0.01)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )

                        Path { p in
                            p.move(to: pts[0])
                            for pt in pts.dropFirst() { p.addLine(to: pt) }
                        }
                        .stroke(
                            tint.opacity(hasActivity ? 0.92 : 0.35),
                            style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round)
                        )

                        if let last = pts.last, hasActivity {
                            Circle()
                                .fill(tint)
                                .frame(width: 4.5, height: 4.5)
                                .position(last)
                        }
                    } else if clean.count == 1 && w > 4 && h > 4 {
                        let norm = hasActivity ? 1.0 : 0.0
                        let y = h - 2 - CGFloat(norm) * (h - 6)
                        Circle()
                            .fill(tint.opacity(hasActivity ? 0.92 : 0.4))
                            .frame(width: 4.5, height: 4.5)
                            .position(x: w, y: y)
                    }
                }
            }
            .frame(height: height)
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Metric Cards

struct MetricCard: View {
    let title: String
    let value: String
    var subtitle: String?
    var detail: String?
    let systemImage: String
    var tint: Color = AppBrandTheme.accent

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }

            Text(value)
                .font(.system(.title3, design: .rounded).weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}

struct CompactKPICapsule: View {
    let title: String
    let value: String
    let systemImage: String
    var tint: Color = AppBrandTheme.accent

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 28, height: 28)
                .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(value)
                    .font(.system(.callout, design: .rounded).weight(.semibold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
    }
}

// MARK: - Copy Button with Transient Feedback

struct CopyFeedbackButton: View {
    let textToCopy: String
    var title: String = L10n.tr("common.copy")
    var compact: Bool = false

    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(textToCopy, forType: .string)
            withAnimation(.easeInOut(duration: 0.15)) { copied = true }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(1500))
                withAnimation(.easeInOut(duration: 0.2)) { copied = false }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: compact ? 10 : 11, weight: .medium))
                if !compact || copied {
                    Text(copied ? L10n.tr("common.copied") : title)
                        .font(compact ? .caption2.weight(.medium) : .caption.weight(.medium))
                }
            }
            .foregroundStyle(copied ? Color.green : AppBrandTheme.accent)
        }
        .buttonStyle(.bordered)
        .controlSize(compact ? .mini : .small)
        .help(copied ? L10n.tr("common.copied") : title)
    }
}

// MARK: - Host Identity Popover & Inline Bar

struct HostIdentityPopover: View {
    let daemonInfo: DaemonInfo?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(nsImage: AppBrandTheme.appIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.tr("identity.title"))
                        .font(.headline)
                    Text(L10n.tr("identity.subtitle"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider()

            if let info = daemonInfo {
                identityRow(
                    label: L10n.tr("identity.iqn.label"),
                    value: info.initiatorName,
                    note: L10n.tr("identity.iqn.note"),
                    tint: AppBrandTheme.iscsiTint
                )
                identityRow(
                    label: L10n.tr("identity.nqn.label"),
                    value: info.hostNQN,
                    note: L10n.tr("identity.nqn.note"),
                    tint: AppBrandTheme.aurora
                )
            } else {
                Label(L10n.tr("identity.unavailable"), systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            }
        }
        .padding(16)
        .frame(width: 400)
    }

    private func identityRow(label: String, value: String?, note: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(label)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tint)
                Spacer()
                if let value, !value.isEmpty {
                    CopyFeedbackButton(textToCopy: value)
                }
            }
            Text(value ?? L10n.tr("common.none"))
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )
            Text(note)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct HostIdentityInlineBar: View {
    let label: String
    let value: String?

    var body: some View {
        if let value, !value.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "person.text.rectangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                CopyFeedbackButton(textToCopy: value, compact: true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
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

// MARK: - Formatting Helpers

enum TelemetryFormat {
    static func milliseconds(_ value: Double) -> String {
        if !value.isFinite || value <= 0 { return "0 ms" }
        if value < 1 { return String(format: "%.2f ms", value) }
        if value < 100 { return String(format: "%.1f ms", value) }
        return String(format: "%.0f ms", value)
    }

    static func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(value, UInt64(Int64.max))), countStyle: .file)
    }

    static func throughput(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite, bytesPerSecond > 0 else { return "0 B/s" }
        let kib = 1024.0
        let mib = kib * 1024.0
        let gib = mib * 1024.0
        if bytesPerSecond >= gib {
            return String(format: "%.2f GB/s", bytesPerSecond / gib)
        }
        if bytesPerSecond >= mib {
            let v = bytesPerSecond / mib
            return v >= 100 ? String(format: "%.0f MB/s", v) : String(format: "%.1f MB/s", v)
        }
        if bytesPerSecond >= kib {
            return String(format: "%.0f KB/s", bytesPerSecond / kib)
        }
        return String(format: "%.0f B/s", bytesPerSecond)
    }

    static func iops(_ value: Double) -> String {
        guard value.isFinite, value > 0 else { return "0" }
        if value >= 1_000_000 { return String(format: "%.2fM", value / 1_000_000.0) }
        if value >= 10_000 { return String(format: "%.1fK", value / 1_000.0) }
        if value >= 1_000 { return String(format: "%.2fK", value / 1_000.0) }
        return String(format: "%.0f", value)
    }

    static func compactCount(_ value: UInt64) -> String {
        if value >= 1_000_000 { return String(format: "%.2fM", Double(value) / 1_000_000.0) }
        if value >= 10_000 { return String(format: "%.1fK", Double(value) / 1_000.0) }
        return String(value)
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let days = total / 86_400
        let hours = (total % 86_400) / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        if days > 0 {
            return String(format: "%dd %02d:%02d:%02d", days, hours, mins, secs)
        }
        return String(format: "%02d:%02d:%02d", hours, mins, secs)
    }

    static func percent(_ ratio: Double) -> String {
        String(format: "%.1f%%", max(0, min(1, ratio)) * 100.0)
    }
}
