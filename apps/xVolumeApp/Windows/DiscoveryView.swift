//
//  DiscoveryView.swift
//  Streamlined portal discovery with collapsible advanced options and Add & Attach flow for xVolume.
//

import SwiftUI
import XVolumeCore

struct DiscoveryView: View {
    @ObservedObject var model: AppModel
    var onAddedAndAttached: () -> Void = {}

    @State private var host = LastPortal.suggestedHost(nvme: false)
    @State private var port = String(LastPortal.port(nvme: false))
    @State private var isNVMe = false
    @State private var chapUser = ""
    @State private var chapSecret = ""
    @State private var networkInterface: String?
    @State private var interfaceFallback = false
    @State private var showAdvanced = false

    @State private var found: [DiscoveredTargetInfo] = []
    @State private var lastSearch: Search?
    @State private var isSearching = false
    @State private var searched = false
    @State private var failure: String?
    @State private var busyTargets: Set<String> = []

    private var advancedSummaryBadges: [String] {
        var badges: [String] = []
        if !isNVMe && (!chapUser.isEmpty || !chapSecret.isEmpty) {
            badges.append(L10n.tr("discover.advanced.summary_chap"))
        }
        if let nic = networkInterface, !nic.isEmpty {
            badges.append(L10n.fmt("discover.advanced.summary_nic", nic))
        }
        return badges
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                portalBarCard
                HostIdentityInlineBar(
                    label: isNVMe ? L10n.tr("identity.nqn.label") : L10n.tr("identity.iqn.label"),
                    value: isNVMe ? model.daemonInfo?.hostNQN : model.daemonInfo?.initiatorName
                )
            }
            .padding(20)

            Divider()

            resultsArea
        }
        .navigationTitle(L10n.tr("nav.discover"))
        .onChange(of: isNVMe) { wasNVMe, nvme in
            LastPortal.switchProtocol(host: &host, port: &port, from: wasNVMe, to: nvme)
        }
    }

    private var portalBarCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Picker(L10n.tr("editor.field.protocol"), selection: $isNVMe) {
                    Text("iSCSI").tag(false)
                    Text("NVMe/TCP").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 176)
                .fixedSize()

                TextField(L10n.tr("discover.portal.address_prompt"), text: $host)
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 160)
                    .onSubmit(search)

                TextField(L10n.tr("editor.field.port"), text: $port)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 78)
                    .onSubmit(search)

                Button(action: search) {
                    HStack(spacing: 6) {
                        if isSearching {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "magnifyingglass")
                        }
                        Text(isSearching ? L10n.tr("discover.action.searching")
                                         : L10n.tr("discover.action.discover"))
                            .lineLimit(1)
                    }
                    .frame(minWidth: 84)
                }
                .buttonStyle(.borderedProminent)
                .tint(AppBrandTheme.accent)
                .fixedSize()
                .disabled(host.trimmingCharacters(in: .whitespaces).isEmpty || isSearching || !model.isReady)
            }

            DisclosureGroup(isExpanded: $showAdvanced) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 16) {
                        if !isNVMe {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(L10n.tr("editor.access.section_chap"))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                TextField(L10n.tr("editor.access.chap_user"), text: $chapUser)
                                    .textFieldStyle(.roundedBorder)
                                SecureField(L10n.tr("editor.access.chap_secret"), text: $chapSecret)
                                    .textFieldStyle(.roundedBorder)
                            }
                            .frame(maxWidth: .infinity)
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Text(L10n.tr("editor.access.section_network"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            InterfacePicker(name: $networkInterface, fallback: $interfaceFallback)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .padding(.top, 8)
                }
            } label: {
                FlowLayout(spacing: 8, lineSpacing: 5) {
                    Text(L10n.tr("discover.advanced.title"))
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    ForEach(advancedSummaryBadges, id: \.self) { badge in
                        PolicyChip(label: badge, systemImage: "checkmark.circle", tint: AppBrandTheme.accent)
                    }
                }
            }

            Text(isNVMe ? L10n.tr("discover.nvme_hint") : L10n.tr("discover.iscsi_hint"))
                .font(.caption)
                .foregroundStyle(.secondary)

            if let failure {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(failure)
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(10)
                .background(Color.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var resultsArea: some View {
        if isSearching {
            VStack(spacing: 10) {
                ProgressView()
                Text(L10n.tr("discover.action.searching"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !searched {
            ContentUnavailableView {
                Label(L10n.tr("discover.empty.title"), systemImage: "network")
            } description: {
                Text(L10n.tr("discover.empty.description"))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if found.isEmpty {
            ContentUnavailableView {
                Label(L10n.tr("discover.none.title"), systemImage: "magnifyingglass")
            } description: {
                Text(L10n.tr("discover.none.description"))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L10n.fmt("discover.results.count", String(found.count)))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)

                    ForEach(found, id: \.targetIQN) { target in
                        discoveredRow(target)
                    }
                }
                .padding(20)
            }
        }
    }

    private func discoveredRow(_ target: DiscoveredTargetInfo) -> some View {
        let kind: VolumeProtocolKind = (lastSearch?.isNVMe ?? VolumeProtocolKind.infer(targetName: target.targetIQN).isNVMe)
            ? .nvmeTCP : .iscsi
        let isBusy = busyTargets.contains(target.targetIQN)
        let iconTint = kind.isNVMe ? AppBrandTheme.aurora : AppBrandTheme.iscsiTint

        return HStack(spacing: 12) {
            Image(systemName: kind.isNVMe ? "bolt.horizontal.fill" : "square.stack.3d.up")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(iconTint)
                .frame(width: 34, height: 34)
                .background(
                    iconTint.opacity(0.13),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(shortName(from: target.targetIQN))
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    ProtocolBadge(kind: kind)
                }
                Text(target.targetIQN)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !target.addresses.isEmpty {
                    Text(target.addresses.joined(separator: " · "))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 8)

            if isBusy {
                ProgressView().controlSize(.small)
            } else {
                switch offer(for: target, from: lastSearch) {
                case .add:
                    HStack(spacing: 8) {
                        Button(L10n.tr("discover.action.add")) {
                            if let lastSearch { add(target, from: lastSearch, attachAfter: false) }
                        }
                        .buttonStyle(.bordered)
                        Button(L10n.tr("discover.action.add_attach")) {
                            if let lastSearch { add(target, from: lastSearch, attachAfter: true) }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AppBrandTheme.accent)
                    }
                    .fixedSize()
                case .saved:
                    PolicyChip(label: L10n.tr("discover.status.added"),
                               systemImage: "checkmark.circle.fill",
                               tint: .green)
                case .updateCredentials(let records):
                    HStack(spacing: 8) {
                        Text(records.allSatisfy { $0.chapUser == nil }
                             ? L10n.tr("discover.status.no_chap")
                             : L10n.tr("discover.status.other_chap"))
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                        Button(L10n.tr("discover.action.use_creds")) {
                            if let lastSearch { useCredentials(of: lastSearch, on: records) }
                        }
                        .buttonStyle(.bordered)
                    }
                    .fixedSize()
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    // MARK: - Search & Add Logic

    private struct Search {
        var host: String
        var port: UInt16
        var isNVMe: Bool
        var chapUser: String
        var chapSecret: String
        var networkInterface: String?
        var interfaceFallback: Bool
    }

    private func offer(for target: DiscoveredTargetInfo, from search: Search?) -> DiscoveryOffer {
        guard let search else { return .saved }
        return DiscoveryOffer.for(target.targetIQN, at: search.host, port: search.port,
                                  saved: model.targets,
                                  chapUser: search.chapUser, chapSecret: search.chapSecret)
    }

    private func useCredentials(of search: Search, on records: [TargetRecord]) {
        Task {
            for var record in records {
                record.chapUser = search.chapUser
                await model.save(record, secret: search.chapSecret)
            }
        }
    }

    private func search() {
        isSearching = true
        failure = nil
        let asked = Search(host: TargetPortal.host(typed: host),
                           port: UInt16(port) ?? LastPortal.defaultPort(nvme: isNVMe),
                           isNVMe: isNVMe,
                           chapUser: isNVMe ? "" : chapUser,
                           chapSecret: isNVMe ? "" : chapSecret,
                           networkInterface: networkInterface,
                           interfaceFallback: interfaceFallback)
        Task {
            defer { isSearching = false; searched = true }
            do {
                defer {
                    if !found.isEmpty {
                        LastPortal.remember(host: asked.host, port: asked.port, nvme: asked.isNVMe)
                    }
                }
                let interface = InterfaceBinding.named(asked.networkInterface,
                                                       fallback: asked.interfaceFallback)
                if asked.isNVMe {
                    found = try await DaemonConnection.discoverSubsystems(
                        host: asked.host, port: asked.port, interface: interface)
                } else {
                    found = try await DaemonConnection.discoverTargets(
                        host: asked.host, port: asked.port,
                        chapUser: asked.chapUser.isEmpty ? nil : asked.chapUser,
                        chapSecret: asked.chapSecret.isEmpty ? nil : asked.chapSecret,
                        interface: interface)
                }
                lastSearch = asked
            } catch {
                found = []
                lastSearch = nil
                let ns = error as NSError
                failure = [ns.localizedDescription, ns.localizedRecoverySuggestion]
                    .compactMap { $0 }.joined(separator: " ")
            }
        }
    }

    private func add(_ target: DiscoveredTargetInfo, from search: Search, attachAfter: Bool) {
        let record = TargetRecord(
            id: UUID().uuidString,
            displayName: shortName(from: target.targetIQN),
            host: search.host,
            port: search.port,
            targetIQN: target.targetIQN,
            lun: search.isNVMe ? 1 : 0,
            chapUser: search.chapUser.isEmpty ? nil : search.chapUser,
            networkInterface: search.networkInterface,
            interfaceFallback: search.networkInterface == nil ? nil : search.interfaceFallback,
            protocolKind: search.isNVMe ? .nvmeTCP : .iscsi)
        busyTargets.insert(target.targetIQN)
        Task {
            defer { busyTargets.remove(target.targetIQN) }
            guard let stored = await model.saveReturningStored(
                record,
                secret: search.chapSecret.isEmpty ? nil : search.chapSecret
            ) else { return }
            if attachAfter {
                await model.attach(stored)
                onAddedAndAttached()
            }
        }
    }

    private func shortName(from iqn: String) -> String {
        iqn.split(separator: ":").last.map(String.init) ?? iqn
    }
}
