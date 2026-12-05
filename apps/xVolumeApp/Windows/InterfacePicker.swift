//
//  InterfacePicker.swift
//  Localized network-interface picker shared by TargetEditor and DiscoveryView.
//

import SwiftUI
import XVolumeCore

struct InterfacePicker: View {
    @Binding var name: String?
    @Binding var fallback: Bool
    @State private var choices: [InterfaceChoice] = []

    var body: some View {
        Group {
            Picker(L10n.tr("interface.label"), selection: $name) {
                Text(L10n.tr("interface.automatic")).tag(String?.none)
                ForEach(choices) { choice in
                    Text(choice.label).tag(String?.some(choice.name))
                }
            }
            if name != nil {
                Picker(L10n.tr("interface.unavailable"), selection: $fallback) {
                    Text(L10n.tr("interface.strict")).tag(false)
                    Text(L10n.tr("interface.prefer")).tag(true)
                }
                Text(fallback
                     ? L10n.tr("interface.prefer_help")
                     : L10n.tr("interface.strict_help"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear(perform: refresh)
    }

    private func refresh() {
        choices = InterfaceChoices.list(snapshot: SystemInterfaces.snapshot(),
                                        displayNames: NetworkInterfaceNames.localized(),
                                        stored: name)
    }
}
