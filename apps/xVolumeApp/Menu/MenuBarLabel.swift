//
//  MenuBarLabel.swift
//  Distinct xVolume menu bar symbol and main-window opener.
//

import AppKit
import XVolumeCore
import os
import SwiftUI

struct MenuBarLabel: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Image(systemName: symbol)
            .onChange(of: model.wantsMainWindow, initial: true) { _, wants in
                guard wants else { return }
                model.wantsMainWindow = false
                openWindow(id: "main")
                NSApp.activate()
            }
    }

    private var symbol: String {
        if model.setup.needsAttention || !model.autoAttachFailures.isEmpty {
            return AppBrandTheme.menuBarWarningSymbol
        }
        return model.attachments.attachments.contains(where: \.isFullyAttached)
            ? AppBrandTheme.menuBarActiveSymbol
            : AppBrandTheme.menuBarIdleSymbol
    }
}

enum MainWindowURL {
    @MainActor
    static func open() {
        let url = MainWindowLink.url
        let log = Logger(subsystem: "io.wangan.xvolume.app", category: "autoattach")
        log.notice("asking for the main window by URL")
        NSWorkspace.shared.open([url], withApplicationAt: Bundle.main.bundleURL,
                                configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if let error {
                log.error("main window URL failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
