//
//  SidebarRow.swift
//  One item in the main window's sidebar, with status, badge count, or warning.
//

import SwiftUI

struct SidebarRow: View {
    let title: String
    let symbol: String
    var isWorking = false
    var needsAttention = false
    var badgeText: String?

    var body: some View {
        HStack(spacing: 6) {
            Label(title, systemImage: symbol)
                .lineLimit(1)
            Spacer(minLength: 4)
            if isWorking {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(L10n.tr("common.working"))
            } else if needsAttention {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if let badgeText, !badgeText.isEmpty {
                Text(badgeText)
                    .font(.system(.caption2, design: .rounded).weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.primary.opacity(0.08), in: Capsule())
                    .fixedSize()
            }
        }
    }
}
