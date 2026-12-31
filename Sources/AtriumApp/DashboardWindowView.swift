import AppKit
import AtriumCore
import AtriumHAP
import AtriumSDK
import SwiftUI

enum DashboardSection: String, CaseIterable, Identifiable {
    case overview = "Overview"
    case plugins = "Plugins"
    case bridges = "Bridges & Pairing"
    case accessories = "Accessories"
    case logs = "Live Logs"
    case settings = "Settings"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .overview: return "gauge.with.dots.needle.33percent"
        case .plugins: return "puzzlepiece.extension"
        case .bridges: return "qrcode"
        case .accessories: return "homekit"
        case .logs: return "text.alignleft"
        case .settings: return "gearshape"
        }
    }
}

struct DashboardWindowView: View {
    @Bindable var viewModel: AtriumViewModel
    @State private var selectedSection: DashboardSection? = .overview
    @State private var selectedPluginID: String?
    @State private var pairingBridgeID: String?

    var body: some View {
        NavigationSplitView {
            List(DashboardSection.allCases, selection: $selectedSection) { section in
                Label(section.rawValue, systemImage: section.icon)
                    .tag(section)
            }
            .navigationSplitViewColumnWidth(min: 175, ideal: 195, max: 230)
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 4) {
                    Divider()
                    HStack {
                        Circle()
                            .fill(viewModel.snapshot.isRunning ? .green : .orange)
                            .frame(width: 7, height: 7)
                        Text(viewModel.snapshot.isRunning ? "Hub Running" : "Starting…")
                            .font(.caption.weight(.medium))
                        Spacer()
                    }
                    Text(
                        String(
                            format: "%.1f%% CPU • %.0f MB (%d)",
                            viewModel.snapshot.metrics.cpuPercent,
                            viewModel.snapshot.metrics.residentMemoryMB,
                            viewModel.snapshot.metrics.childProcessCount + 1
                        )
                    )
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .help("Combined CPU & RAM across Atrium and \(viewModel.snapshot.metrics.childProcessCount) external plugin process(es)")
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }
        } detail: {
            VStack(spacing: 0) {
                if let banner = viewModel.bannerMessage {
                    ActionBannerView(
                        message: banner,
                        isError: viewModel.bannerIsError,
                        onDismiss: { viewModel.bannerMessage = nil }
                    )
                    Divider()
                }

                Group {
                    switch selectedSection ?? .overview {
                    case .overview:
                        OverviewTab(
                            viewModel: viewModel,
                            onSelectSection: { selectedSection = $0 },
                            onOpenPlugin: { id in
                                selectedPluginID = id
                                selectedSection = .plugins
                            },
                            onShowQR: { pairingBridgeID = $0 }
                        )
                    case .plugins:
                        PluginsTab(
                            viewModel: viewModel,
                            selectedPluginID: $selectedPluginID,
                            onShowQR: { pairingBridgeID = $0 }
                        )
                    case .bridges:
                        BridgesTab(viewModel: viewModel, onShowQR: { pairingBridgeID = $0 })
                    case .accessories:
                        AccessoriesTab(viewModel: viewModel)
                    case .logs:
                        LogsTab(viewModel: viewModel)
                    case .settings:
                        SettingsTab(viewModel: viewModel)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(DashboardWindowResizabilityAccessor())
        .sheet(isPresented: Binding(
            get: { pairingBridgeID != nil },
            set: { if !$0 { pairingBridgeID = nil } }
        )) {
            if let bid = pairingBridgeID,
               let bridge = viewModel.snapshot.bridges.first(where: { $0.id == bid })
            {
                BridgePairingSheet(bridge: bridge) {
                    viewModel.resetPairing(bridgeID: bid)
                }
            }
        }
    }
}

// MARK: - Overview Tab

private struct OverviewTab: View {
    @Bindable var viewModel: AtriumViewModel
    let onSelectSection: (DashboardSection) -> Void
    let onOpenPlugin: (String) -> Void
    let onShowQR: (String) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(viewModel.snapshot.hubName)
                            .font(.largeTitle.weight(.bold))
                        Text("Native macOS HomeKit Hub & Hybrid Plugin Platform")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        viewModel.rescanExternalPlugins()
                    } label: {
                        Label("Rescan Plugins", systemImage: "arrow.clockwise")
                    }
                }

                // Telemetry Stat Cards
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 155), spacing: 12)], spacing: 12) {
                    StatCard(
                        title: "Plugins",
                        value: "\(viewModel.snapshot.activePluginCount)/\(viewModel.snapshot.plugins.count)",
                        subtitle: "Active",
                        icon: "puzzlepiece.extension",
                        tint: .blue
                    )
                    StatCard(
                        title: "Accessories",
                        value: "\(viewModel.snapshot.accessories.count)",
                        subtitle: "Exposed to HomeKit",
                        icon: "homekit",
                        tint: .orange
                    )
                    StatCard(
                        title: "Bridges & Cameras",
                        value: "\(viewModel.snapshot.pairedBridgeCount)/\(viewModel.snapshot.bridges.count)",
                        subtitle: "Paired in Home",
                        icon: "qrcode",
                        tint: .green
                    )
                    StatCard(
                        title: "Resources",
                        value: String(format: "%.0f MB", viewModel.snapshot.metrics.residentMemoryMB),
                        subtitle: String(
                            format: "%.1f%% CPU • %d proc(s) • Up %@",
                            viewModel.snapshot.metrics.cpuPercent,
                            viewModel.snapshot.metrics.childProcessCount + 1,
                            formatDuration(viewModel.snapshot.metrics.uptimeSeconds)
                        ),
                        icon: "cpu",
                        tint: .purple
                    )
                }

                // Plugins Quick Status
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Installed Plugins")
                            .font(.headline)
                        Spacer()
                        Button("Manage Plugins") { onSelectSection(.plugins) }
                            .buttonStyle(.link)
                    }

                    ForEach(viewModel.snapshot.plugins) { plugin in
                        HStack(spacing: 12) {
                            Image(systemName: plugin.manifest.iconSymbol)
                                .font(.title2)
                                .foregroundStyle(.orange)
                                .frame(width: 34)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(plugin.manifest.name)
                                        .font(.headline)
                                    Text(plugin.manifest.runtimeKind == .inProcess ? "In-Process" : "External IPC")
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(.quaternary)
                                        .clipShape(Capsule())
                                    if let pm = plugin.processMetrics {
                                        Text(String(format: "%.0f MB • %.1f%%", pm.residentMemoryMB, pm.cpuPercent))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                        if pm.restartCount > 0 {
                                            Text("\(pm.restartCount) restart(s)")
                                                .font(.caption2.weight(.medium))
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.orange.opacity(0.18))
                                                .foregroundStyle(.orange)
                                                .clipShape(Capsule())
                                        }
                                    }
                                }
                                Text(plugin.statusDetail ?? plugin.health.label)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Configure") {
                                onOpenPlugin(plugin.id)
                            }
                        }
                        .padding(12)
                        .background(.quaternary.opacity(0.45))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }

                // Quick Pairing Card for Main Bridge
                if let mainBridge = viewModel.snapshot.bridges.first(where: { $0.kind == .mainBridge }) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Main HomeKit Bridge")
                                .font(.headline)
                            Spacer()
                            Button("All Bridges & Cameras") { onSelectSection(.bridges) }
                                .buttonStyle(.link)
                        }

                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(mainBridge.name)
                                    .font(.callout.weight(.semibold))
                                Text("Setup Code: \(mainBridge.setupCode ?? "—") • Port: \(mainBridge.port.map(String.init) ?? "—") • \(mainBridge.isPaired ? "Paired" : "Ready to Pair")")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                onShowQR(mainBridge.id)
                            } label: {
                                Label("Pair QR", systemImage: "qrcode")
                            }
                        }
                        .padding(12)
                        .background(.quaternary.opacity(0.45))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }
            }
            .padding(24)
        }
    }
}

private struct StatCard: View {
    let title: String
    let value: String
    let subtitle: String
    let icon: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Image(systemName: icon)
                    .foregroundStyle(tint)
            }
            Text(value)
                .font(.title2.weight(.bold).monospacedDigit())
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .background(.quaternary.opacity(0.45))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - Plugins Tab (Generic Schema Form + Generic Device Summaries)

private struct PluginsTab: View {
    @Bindable var viewModel: AtriumViewModel
    @Binding var selectedPluginID: String?
    let onShowQR: (String) -> Void

    private var activePlugin: PluginRuntimeSnapshot? {
        if let id = selectedPluginID,
           let match = viewModel.snapshot.plugins.first(where: { $0.id == id })
        {
            return match
        }
        return viewModel.snapshot.plugins.first
    }

    var body: some View {
        HSplitView {
            // Left plugin list
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Plugins")
                        .font(.headline)
                    Spacer()
                    Button {
                        viewModel.revealExternalPluginsFolder()
                    } label: {
                        Image(systemName: "folder")
                    }
                    .help("Open External Plugins Folder")
                    Button {
                        viewModel.rescanExternalPlugins()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("Rescan External Plugins")
                }
                .padding(12)

                Divider()

                List(viewModel.snapshot.plugins, selection: $selectedPluginID) { plugin in
                    HStack(spacing: 8) {
                        Image(systemName: plugin.manifest.iconSymbol)
                            .foregroundStyle(plugin.isEnabled ? .orange : .secondary)
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(plugin.manifest.name)
                                .font(.callout.weight(.medium))
                            Text(plugin.health.label)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .tag(plugin.id)
                }
            }
            .frame(minWidth: 200, idealWidth: 220, maxWidth: 260)

            // Right plugin detail + declarative config + discovered devices
            if let plugin = activePlugin {
                PluginDetailView(
                    viewModel: viewModel,
                    plugin: plugin,
                    onShowQR: onShowQR
                )
                .id(plugin.id)
            } else {
                ContentUnavailableView(
                    "No Plugin Selected",
                    systemImage: "puzzlepiece.extension",
                    description: Text("Select a plugin on the left or drop an external plugin bundle into the plugins folder.")
                )
            }
        }
        .onAppear {
            if selectedPluginID == nil {
                selectedPluginID = viewModel.snapshot.plugins.first?.id
            }
        }
    }
}

private struct PluginDetailView: View {
    @Bindable var viewModel: AtriumViewModel
    let plugin: PluginRuntimeSnapshot
    let onShowQR: (String) -> Void

    @State private var stringDrafts: [String: String] = [:]
    @State private var secretDrafts: [String: String] = [:]
    @State private var boolDrafts: [String: Bool] = [:]
    @State private var expandedSections: Set<String> = []
    @State private var initialized = false

    private struct ConfigFieldSection: Identifiable {
        let id: String
        let title: String?
        let fields: [ConfigField]
    }

    private var groupedConfigSections: [ConfigFieldSection] {
        var order: [String] = []
        var map: [String: (title: String?, fields: [ConfigField])] = [:]
        for field in plugin.manifest.configSchema.fields {
            let key = field.section ?? "__general__"
            if map[key] == nil {
                order.append(key)
                map[key] = (field.section, [])
            }
            map[key]?.fields.append(field)
        }
        return order.compactMap { key in
            guard let item = map[key] else { return nil }
            return ConfigFieldSection(id: key, title: item.title, fields: item.fields)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // Header
                HStack(alignment: .top) {
                    Image(systemName: plugin.manifest.iconSymbol)
                        .font(.system(size: 32))
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text(plugin.manifest.name)
                                .font(.title2.weight(.bold))
                            Text("v\(plugin.manifest.version)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(plugin.manifest.runtimeKind == .inProcess ? "In-Process Swift" : "External JSON-RPC")
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.quaternary)
                                .clipShape(Capsule())
                        }
                        Text(plugin.manifest.summary)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Text(plugin.statusDetail ?? plugin.health.label)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(plugin.health.isHealthy ? .green : .orange)
                        if let pm = plugin.processMetrics {
                            HStack(spacing: 10) {
                                Text("PID \(pm.pid)")
                                Text(String(format: "%.1f MB", pm.residentMemoryMB))
                                Text(String(format: "%.1f%% CPU", pm.cpuPercent))
                                Text("Up \(formatDuration(pm.uptimeSeconds))")
                                if pm.restartCount > 0 {
                                    Text("\(pm.restartCount) restart(s)")
                                        .foregroundStyle(.orange)
                                        .fontWeight(.semibold)
                                }
                            }
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Toggle(
                        "Enabled",
                        isOn: Binding(
                            get: { plugin.isEnabled },
                            set: { viewModel.setPluginEnabled(plugin.id, isEnabled: $0) }
                        )
                    )
                    .toggleStyle(.switch)
                }

                // Action Bar
                HStack(spacing: 8) {
                    Button {
                        viewModel.restartPlugin(plugin.id)
                    } label: {
                        Label("Restart", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(viewModel.isBusy)

                    ForEach(plugin.manifest.actions) { action in
                        Button(role: action.isDestructive ? .destructive : nil) {
                            viewModel.performAction(pluginID: plugin.id, actionID: action.id)
                        } label: {
                            if let sym = action.symbol {
                                Label(action.title, systemImage: sym)
                            } else {
                                Text(action.title)
                            }
                        }
                        .disabled(viewModel.isBusy)
                    }
                }

                // HomeKit Bridge Exposure Mode (Main Bridge vs. Dedicated Child Bridge)
                bridgeModeSection

                // Auto-Rendered Declarative Configuration Form (with optional collapsible sections)
                if !plugin.manifest.configSchema.fields.isEmpty {
                    let sections = groupedConfigSections
                    let hasNamedSections = sections.contains(where: { $0.title != nil })
                    GroupBox("Configuration") {
                        VStack(alignment: .leading, spacing: 12) {
                            if hasNamedSections {
                                ForEach(sections) { section in
                                    if let title = section.title {
                                        DisclosureGroup(
                                            isExpanded: Binding(
                                                get: { expandedSections.contains(section.id) },
                                                set: { isOpen in
                                                    if isOpen {
                                                        expandedSections.insert(section.id)
                                                    } else {
                                                        expandedSections.remove(section.id)
                                                    }
                                                }
                                            )
                                        ) {
                                            VStack(alignment: .leading, spacing: 12) {
                                                ForEach(section.fields) { field in
                                                    configFieldRow(field)
                                                }
                                            }
                                            .padding(.top, 8)
                                            .padding(.leading, 4)
                                        } label: {
                                            HStack {
                                                Text(title)
                                                    .font(.callout.weight(.semibold))
                                                Text("(\(section.fields.count))")
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        if section.id != sections.last?.id {
                                            Divider()
                                        }
                                    } else {
                                        ForEach(section.fields) { field in
                                            configFieldRow(field)
                                        }
                                    }
                                }
                            } else {
                                ForEach(plugin.manifest.configSchema.fields) { field in
                                    configFieldRow(field)
                                }
                            }

                            HStack {
                                Spacer()
                                Button("Save & Apply") {
                                    saveForm()
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(viewModel.isBusy)
                            }
                            .padding(.top, 4)
                        }
                        .padding(8)
                    }
                }

                // Generic Discovered Devices List (e.g. UniFi Protect cameras with toggles & channel pickers)
                if !plugin.devices.isEmpty {
                    GroupBox("Managed Devices (\(plugin.devices.count))") {
                        VStack(spacing: 10) {
                            ForEach(plugin.devices) { device in
                                deviceRow(device)
                                if device.id != plugin.devices.last?.id {
                                    Divider()
                                }
                            }
                        }
                        .padding(8)
                    }
                }
            }
            .padding(20)
        }
        .onAppear { loadDrafts() }
        .onChange(of: plugin.settings) { _, _ in
            if !initialized { loadDrafts() }
        }
    }

    @ViewBuilder
    private var bridgeModeSection: some View {
        let childBridge = viewModel.snapshot.bridges.first(where: {
            $0.kind == .childBridge && $0.pluginID == plugin.id
        })
        let mainBridge = viewModel.snapshot.bridges.first(where: {
            $0.kind == .mainBridge
        })
        let hasStandaloneCameras = viewModel.snapshot.bridges.contains(where: {
            $0.pluginID == plugin.id && $0.kind == .standaloneCamera
        })

        let matterNodes = viewModel.snapshot.bridges.filter {
            $0.kind == .matterNode && $0.pluginID == plugin.id
        }

        GroupBox(matterNodes.isEmpty ? "HomeKit Bridge" : "Matter 1.4 Commissioning") {
            VStack(alignment: .leading, spacing: 10) {
                if !matterNodes.isEmpty {
                    ForEach(matterNodes) { node in
                        HStack(spacing: 10) {
                            Image(systemName: "circle.hexagongrid.fill")
                                .foregroundStyle(node.isPaired ? .green : .purple)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(node.name)
                                        .font(.callout.weight(.semibold))
                                    Text(node.isPaired ? "Commissioned" : "Ready to Commission")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(node.isPaired ? Color.green.opacity(0.15) : Color.purple.opacity(0.15))
                                        .foregroundStyle(node.isPaired ? .green : .purple)
                                        .clipShape(Capsule())
                                }
                                Text("Code: \(node.setupCode ?? "—")  •  UDP Port: \(node.port.map(String.init) ?? "—")  •  \(node.deviceID ?? "")")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                onShowQR(node.id)
                            } label: {
                                Label("Pair Matter QR", systemImage: "qrcode")
                            }
                        }
                    }
                    Text("Standalone Matter 1.4 nodes pair directly into Apple Home for native Robot Vacuum controls and Siri room cleaning.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    HStack(alignment: .center, spacing: 12) {
                        Text("Exposure Mode")
                            .font(.callout.weight(.medium))
                        Picker(
                            "Exposure Mode",
                            selection: Binding(
                                get: { plugin.bridgeMode },
                                set: { newMode in
                                    guard newMode != plugin.bridgeMode else { return }
                                    viewModel.setPluginBridgeMode(plugin.id, mode: newMode)
                                }
                            )
                        ) {
                            ForEach(PluginBridgeMode.allCases, id: \.self) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .disabled(viewModel.isBusy)
                    }

                    if plugin.bridgeMode == .childBridge {
                        if let childBridge {
                            HStack(spacing: 10) {
                                Image(systemName: "network")
                                    .foregroundStyle(childBridge.isPaired ? .green : .blue)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(childBridge.name)
                                            .font(.callout.weight(.semibold))
                                        Text(childBridge.isPaired ? "Paired" : "Unpaired")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(childBridge.isPaired ? Color.green.opacity(0.15) : Color.blue.opacity(0.15))
                                            .foregroundStyle(childBridge.isPaired ? .green : .blue)
                                            .clipShape(Capsule())
                                    }
                                    Text("Code: \(childBridge.setupCode ?? "—")  •  Port: \(childBridge.port.map(String.init) ?? "—")  •  \(childBridge.accessoryCount) accessory(ies)")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button {
                                    onShowQR(childBridge.id)
                                } label: {
                                    Label("Pair QR", systemImage: "qrcode")
                                }
                            }
                        } else {
                            Text("Enable this plugin to start its dedicated Child Bridge and pair it in Apple Home.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        HStack(spacing: 10) {
                            Text("Bridged accessories share Atrium's Main Hub pairing. Switch to Child Bridge to pair this plugin independently.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            if let mainBridge {
                                Button {
                                    onShowQR(mainBridge.id)
                                } label: {
                                    Label("Hub QR", systemImage: "qrcode")
                                }
                                .controlSize(.small)
                            }
                        }
                    }

                    if hasStandaloneCameras {
                        Text("Note: Standalone HKSV cameras always pair individually as required by Apple Home.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(8)
        }
    }

    @ViewBuilder
    private func configFieldRow(_ field: ConfigField) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(field.label)
                    .font(.callout.weight(.medium))
                if field.isRequired {
                    Text("*")
                        .foregroundStyle(.red)
                }
                if field.kind == .secret && plugin.setSecretKeys.contains(field.key) {
                    Text("Saved")
                        .font(.caption2)
                        .foregroundStyle(.green)
                }
            }

            switch field.kind {
            case .string, .host:
                TextField(
                    field.placeholder ?? "",
                    text: Binding(
                        get: { stringDrafts[field.key] ?? "" },
                        set: { stringDrafts[field.key] = $0 }
                    )
                )
                .textFieldStyle(.roundedBorder)

            case .secret:
                SecureField(
                    plugin.setSecretKeys.contains(field.key)
                        ? "•••••••• (leave blank to keep existing)"
                        : (field.placeholder ?? "Enter secret"),
                    text: Binding(
                        get: { secretDrafts[field.key] ?? "" },
                        set: { secretDrafts[field.key] = $0 }
                    )
                )
                .textFieldStyle(.roundedBorder)

            case .integer:
                TextField(
                    field.placeholder ?? "",
                    text: Binding(
                        get: { stringDrafts[field.key] ?? "" },
                        set: { stringDrafts[field.key] = $0 }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 140)

            case .boolean:
                Toggle(
                    field.placeholder ?? field.label,
                    isOn: Binding(
                        get: { boolDrafts[field.key] ?? false },
                        set: { boolDrafts[field.key] = $0 }
                    )
                )

            case .select(let options):
                Picker(
                    "",
                    selection: Binding(
                        get: { stringDrafts[field.key] ?? options.first?.value ?? "" },
                        set: { stringDrafts[field.key] = $0 }
                    )
                ) {
                    ForEach(options) { opt in
                        Text(opt.label).tag(opt.value)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 240)
            }

            if let help = field.helpText {
                Text(help)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func deviceRow(_ device: PluginDeviceSummary) -> some View {
        let matchingBridge = viewModel.snapshot.bridges.first(where: {
            $0.pluginID == plugin.id && $0.id.hasSuffix("-\(device.id)")
        })

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: device.iconSymbol)
                    .foregroundStyle(device.isExposedToHomeKit ? .orange : .secondary)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(device.name)
                            .font(.callout.weight(.semibold))
                        Text(device.statusLabel)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(device.isHealthy ? Color.green.opacity(0.15) : Color.orange.opacity(0.18))
                            .foregroundStyle(device.isHealthy ? .green : .orange)
                            .clipShape(Capsule())
                    }
                    Text(device.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                // Interactive plugin-defined device controls
                HStack(spacing: 10) {
                    ForEach(device.controls) { control in
                        switch control {
                        case .toggle(_, let label, let isOn, let actionID, let payloadKey):
                            Toggle(
                                label,
                                isOn: Binding(
                                    get: { isOn },
                                    set: { newVal in
                                        viewModel.performAction(
                                            pluginID: plugin.id,
                                            actionID: actionID,
                                            payload: [
                                                "deviceId": .string(device.id),
                                                payloadKey: .bool(newVal),
                                            ]
                                        )
                                    }
                                )
                            )
                            .toggleStyle(.switch)
                            .controlSize(.small)

                        case .picker(_, _, let selection, let options, let actionID, let payloadKey):
                            Picker(
                                "",
                                selection: Binding(
                                    get: { selection },
                                    set: { newVal in
                                        viewModel.performAction(
                                            pluginID: plugin.id,
                                            actionID: actionID,
                                            payload: [
                                                "deviceId": .string(device.id),
                                                payloadKey: .string(newVal),
                                            ]
                                        )
                                    }
                                )
                            ) {
                                ForEach(options) { opt in
                                    Text(opt.label).tag(opt.value)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 130)
                            .controlSize(.small)

                        case .button(_, let label, let sym, let actionID):
                            Button {
                                viewModel.performAction(
                                    pluginID: plugin.id,
                                    actionID: actionID,
                                    payload: ["deviceId": .string(device.id)]
                                )
                            } label: {
                                if let sym {
                                    Label(label, systemImage: sym)
                                } else {
                                    Text(label)
                                }
                            }
                            .controlSize(.small)
                        }
                    }

                    if let bridge = matchingBridge {
                        Button {
                            onShowQR(bridge.id)
                        } label: {
                            Label(bridge.isPaired ? "Paired" : "Pair QR", systemImage: bridge.isPaired ? "checkmark.seal" : "qrcode")
                        }
                        .controlSize(.small)
                    }
                }
            }

            if !device.metrics.isEmpty {
                HStack(spacing: 12) {
                    ForEach(device.metrics.keys.sorted(), id: \.self) { key in
                        if let val = device.metrics[key] {
                            Text("\(key): \(val)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.leading, 32)
            }

            if let err = device.lastError {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .padding(.leading, 32)
            }
        }
    }

    private func loadDrafts() {
        for field in plugin.manifest.configSchema.fields {
            let existing = plugin.settings[field.key] ?? field.defaultValue
            switch field.kind {
            case .string, .host, .select:
                stringDrafts[field.key] = existing?.stringValue ?? ""
            case .integer:
                if let i = existing?.intValue {
                    stringDrafts[field.key] = String(i)
                } else {
                    stringDrafts[field.key] = ""
                }
            case .boolean:
                boolDrafts[field.key] = existing?.boolValue ?? false
            case .secret:
                secretDrafts[field.key] = ""
            }
        }
        if let firstNamed = groupedConfigSections.first(where: { $0.title != nil }) {
            expandedSections = [firstNamed.id]
        }
        initialized = true
    }

    private func saveForm() {
        var merged = plugin.settings
        var secretsToSave: [String: String] = [:]

        for field in plugin.manifest.configSchema.fields {
            switch field.kind {
            case .string, .host, .select:
                let val = (stringDrafts[field.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if val.isEmpty {
                    merged.removeValue(forKey: field.key)
                } else {
                    merged[field.key] = .string(val)
                }
            case .integer:
                let raw = (stringDrafts[field.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if let i = Int(raw) {
                    merged[field.key] = .int(i)
                }
            case .boolean:
                merged[field.key] = .bool(boolDrafts[field.key] ?? false)
            case .secret:
                let raw = (secretDrafts[field.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty {
                    secretsToSave[field.key] = raw
                }
            }
        }

        viewModel.savePluginConfig(pluginID: plugin.id, settings: merged, secrets: secretsToSave)
        secretDrafts.removeAll()
    }
}

// MARK: - Bridges & Pairing Tab

private struct BridgesTab: View {
    @Bindable var viewModel: AtriumViewModel
    let onShowQR: (String) -> Void

    @State private var editingBridge: BridgeRuntimeSnapshot?
    @State private var resetConfirmBridge: BridgeRuntimeSnapshot?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Bridges & Standalone Accessories")
                    .font(.title2.weight(.bold))
                Text("Pair Atrium's Main Bridge for shared plugins, dedicated Child Bridges for isolated plugins, or standalone HomeKit cameras individually for HKSV & Live View.")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                ForEach(viewModel.snapshot.bridges) { bridge in
                    HStack(spacing: 14) {
                        Image(systemName: iconForBridge(bridge))
                            .font(.title2)
                            .foregroundStyle(bridge.isPaired ? .green : .blue)
                            .frame(width: 30)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text(bridge.name)
                                    .font(.headline)
                                Text(kindLabelForBridge(bridge))
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.quaternary)
                                    .clipShape(Capsule())
                                Text(bridge.isPaired ? "Paired" : "Unpaired")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(bridge.isPaired ? Color.green.opacity(0.15) : Color.blue.opacity(0.15))
                                    .foregroundStyle(bridge.isPaired ? .green : .blue)
                                    .clipShape(Capsule())
                            }

                            HStack(spacing: 12) {
                                Text("Code: \(bridge.setupCode ?? "—")")
                                Text("Port: \(bridge.port.map(String.init) ?? "—")")
                                Text("c#: \(bridge.configurationNumber)")
                                Text("\(bridge.accessoryCount) accessory(ies)")
                            }
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        }

                        Spacer()

                        HStack(spacing: 8) {
                            if bridge.kind == .mainBridge || bridge.kind == .childBridge {
                                Button {
                                    editingBridge = bridge
                                } label: {
                                    Label("Configure", systemImage: "slider.horizontal.3")
                                }
                                .controlSize(.small)
                            }

                            if bridge.isPaired {
                                Button(role: .destructive) {
                                    resetConfirmBridge = bridge
                                } label: {
                                    Label("Reset", systemImage: "arrow.counterclockwise")
                                }
                                .controlSize(.small)
                                .help("Reset HomeKit pairing for this bridge")
                            }

                            Button {
                                onShowQR(bridge.id)
                            } label: {
                                Label("Pair QR", systemImage: "qrcode")
                            }
                        }
                    }
                    .padding(14)
                    .background(.quaternary.opacity(0.45))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
            .padding(24)
        }
        .sheet(item: $editingBridge) { bridge in
            BridgeConfigSheet(viewModel: viewModel, bridge: bridge)
        }
        .alert(
            "Reset HomeKit Pairing?",
            isPresented: Binding(
                get: { resetConfirmBridge != nil },
                set: { if !$0 { resetConfirmBridge = nil } }
            ),
            presenting: resetConfirmBridge
        ) { bridge in
            Button("Reset Pairing", role: .destructive) {
                viewModel.resetPairing(bridgeID: bridge.id)
            }
            Button("Cancel", role: .cancel) {}
        } message: { bridge in
            Text("Resetting \"\(bridge.name)\" clears its paired controllers so it can be paired again in Apple Home. Remove the old bridge from Apple Home if it is still listed there.")
        }
    }

    private func iconForBridge(_ bridge: BridgeRuntimeSnapshot) -> String {
        switch bridge.kind {
        case .mainBridge, .childBridge: return "network"
        case .matterNode: return "circle.hexagongrid.fill"
        case .standaloneCamera:
            return bridge.category == .videoDoorbell ? "bell.and.waves.left.and.right" : "video"
        case .standaloneAccessory:
            return "homekit"
        }
    }

    private func kindLabelForBridge(_ bridge: BridgeRuntimeSnapshot) -> String {
        switch bridge.kind {
        case .mainBridge: return "Main Bridge"
        case .childBridge: return "Child Bridge"
        case .matterNode: return "Matter 1.4"
        case .standaloneCamera: return "Standalone Camera"
        case .standaloneAccessory: return "Standalone"
        }
    }
}

private struct BridgeConfigSheet: View {
    @Bindable var viewModel: AtriumViewModel
    let bridge: BridgeRuntimeSnapshot

    @Environment(\.dismiss) private var dismiss
    @State private var nameDraft = ""
    @State private var portDraft = ""
    @State private var validationError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(bridge.kind == .mainBridge ? "Configure Main Bridge" : "Configure Child Bridge")
                .font(.headline)

            VStack(alignment: .leading, spacing: 6) {
                Text("HomeKit Display Name")
                    .font(.caption.weight(.medium))
                TextField("Bridge Name", text: $nameDraft)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Fixed TCP Port (Optional)")
                    .font(.caption.weight(.medium))
                TextField("Auto (leave blank)", text: $portDraft)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 180)
                Text("Leave blank to let macOS assign an automatic port, or enter 1024–65535 for a fixed port.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if let validationError {
                Text(validationError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Divider()

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save & Apply") {
                    save()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 360)
        .onAppear {
            nameDraft = bridge.name
            if bridge.kind == .mainBridge {
                portDraft = viewModel.snapshot.mainBridgePort.map(String.init) ?? ""
            } else if let pluginID = bridge.pluginID,
                      let plugin = viewModel.snapshot.plugins.first(where: { $0.id == pluginID })
            {
                portDraft = plugin.childBridgePort.map(String.init) ?? ""
            }
        }
    }

    private func save() {
        let trimmedName = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            validationError = "Bridge name cannot be empty."
            return
        }

        let trimmedPort = portDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        var parsedPort: UInt16?
        if !trimmedPort.isEmpty {
            guard let p = UInt16(trimmedPort), p >= 1024 else {
                validationError = "Port must be blank or a number between 1024 and 65535."
                return
            }
            parsedPort = p
        }

        if bridge.kind == .mainBridge {
            viewModel.updateMainBridgeConfig(name: trimmedName, port: parsedPort)
        } else if let pluginID = bridge.pluginID {
            viewModel.updateChildBridgeConfig(pluginID: pluginID, name: trimmedName, port: parsedPort)
        }
        dismiss()
    }
}

// MARK: - Live Logs Tab

private struct LogsTab: View {
    @Bindable var viewModel: AtriumViewModel
    @State private var searchText = ""
    @State private var selectedSource: String = "All"
    @State private var minLevel: PluginLogLevel = .debug

    private var sources: [String] {
        var set = Set(viewModel.snapshot.recentLogs.map(\.source))
        set.insert("core")
        set.insert("hap")
        return ["All"] + set.sorted()
    }

    private var filteredLogs: [AtriumLogEntry] {
        viewModel.snapshot.recentLogs.filter { entry in
            entry.level >= minLevel
                && (selectedSource == "All" || entry.source == selectedSource)
                && (searchText.isEmpty || entry.message.localizedCaseInsensitiveContains(searchText) || entry.source.localizedCaseInsensitiveContains(searchText))
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                TextField("Filter logs…", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 240)

                Picker("Source", selection: $selectedSource) {
                    ForEach(sources, id: \.self) { src in
                        Text(src).tag(src)
                    }
                }
                .frame(width: 170)

                Picker("Level", selection: $minLevel) {
                    ForEach(PluginLogLevel.allCases, id: \.self) { lvl in
                        Text(lvl.rawValue.capitalized).tag(lvl)
                    }
                }
                .frame(width: 120)

                Spacer()

                Button("Copy") {
                    let text = filteredLogs.map { "[\($0.timestamp.ISO8601Format())] [\($0.level.rawValue.uppercased())] [\($0.source)] \($0.message)" }.joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }

                Button("Export…") {
                    viewModel.exportLogs()
                }

                Button("Clear") {
                    viewModel.clearLogs()
                }
            }
            .padding(12)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(filteredLogs.reversed()) { entry in
                        HStack(alignment: .top, spacing: 8) {
                            Text(entry.timestamp, style: .time)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 68, alignment: .leading)
                            Text(entry.level.rawValue.uppercased())
                                .font(.caption2.weight(.semibold).monospaced())
                                .foregroundStyle(colorForLevel(entry.level))
                                .frame(width: 56, alignment: .leading)
                            Text(entry.source)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .frame(width: 150, alignment: .leading)
                                .lineLimit(1)
                            Text(entry.message)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 2)
                    }
                }
                .padding(.vertical, 8)
            }
        }
    }

    private func colorForLevel(_ level: PluginLogLevel) -> Color {
        switch level {
        case .debug: return .secondary
        case .info: return .blue
        case .warning: return .orange
        case .error: return .red
        }
    }
}

// MARK: - Settings Tab

private struct SettingsTab: View {
    @Bindable var viewModel: AtriumViewModel
    @State private var hubNameDraft = ""
    @State private var mainPortDraft = ""
    @State private var webPortDraft = "8581"
    @State private var includeSecretsInBackup = true

    var body: some View {
        Form {
            Section("Hub Identity & Runtime") {
                HStack {
                    TextField("Hub Name", text: $hubNameDraft)
                    Button("Save") {
                        saveMainBridge()
                    }
                }

                HStack {
                    TextField("Main Bridge Fixed Port (optional)", text: $mainPortDraft)
                    Button("Apply Port") {
                        saveMainBridge()
                    }
                }

                Picker(
                    "Temperature Units",
                    selection: Binding(
                        get: { viewModel.snapshot.temperatureUnit },
                        set: { viewModel.setTemperatureUnit($0) }
                    )
                ) {
                    ForEach(TemperatureDisplayUnit.allCases, id: \.self) { unit in
                        Text(unit.displayName).tag(unit)
                    }
                }

                Toggle(
                    "Launch Atrium at Login",
                    isOn: Binding(
                        get: { viewModel.launchAtLogin },
                        set: { viewModel.setLaunchAtLogin($0) }
                    )
                )

                VStack(alignment: .leading, spacing: 4) {
                    Toggle(
                        "Prevent Mac from sleeping while running",
                        isOn: Binding(
                            get: { viewModel.snapshot.preventSystemSleep },
                            set: { viewModel.setPreventSystemSleep($0) }
                        )
                    )
                    Text("Keeps HomeKit/Matter bridges and remote access reachable 24/7. Your display can still sleep normally.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                LabeledContent("Install Location") {
                    HStack(spacing: 6) {
                        Image(systemName: viewModel.isInstalledInApplications ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(viewModel.isInstalledInApplications ? .green : .orange)
                        Text(viewModel.appBundlePath)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }

                HStack {
                    Button {
                        viewModel.restartHub()
                    } label: {
                        Label("Restart Atrium Hub", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(viewModel.isBusy)
                }
            }

            Section("Remote Web Dashboard") {
                Toggle(
                    "Enable Web Dashboard",
                    isOn: Binding(
                        get: { viewModel.snapshot.webDashboardEnabled },
                        set: { enabled in
                            let port = UInt16(webPortDraft.trimmingCharacters(in: .whitespacesAndNewlines))
                                ?? viewModel.snapshot.webDashboardPort
                            viewModel.updateWebDashboardConfig(
                                enabled: enabled,
                                port: port,
                                bindAllInterfaces: viewModel.snapshot.webDashboardBindAllInterfaces
                            )
                        }
                    )
                )

                VStack(alignment: .leading, spacing: 4) {
                    Toggle(
                        "Accessible on LAN & VPN (0.0.0.0)",
                        isOn: Binding(
                            get: { viewModel.snapshot.webDashboardBindAllInterfaces },
                            set: { bindAll in
                                let port = UInt16(webPortDraft.trimmingCharacters(in: .whitespacesAndNewlines))
                                    ?? viewModel.snapshot.webDashboardPort
                                viewModel.updateWebDashboardConfig(
                                    enabled: viewModel.snapshot.webDashboardEnabled,
                                    port: port,
                                    bindAllInterfaces: bindAll
                                )
                            }
                        )
                    )
                    Text("Turn on to open Atrium from your iPhone, iPad, or another Mac over your LAN or Tailscale/VPN. Turn off to restrict to localhost only (127.0.0.1).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    TextField("Web Dashboard Port", text: $webPortDraft)
                    Button("Apply Port") {
                        saveWebPort()
                    }
                    .disabled(viewModel.isBusy)
                }

                if viewModel.isWebServerRunning {
                    LabeledContent("Status") {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(.green)
                                .frame(width: 8, height: 8)
                            Text("Listening on port \(viewModel.webServerPort ?? viewModel.snapshot.webDashboardPort)")
                                .font(.caption.monospacedDigit())
                            Button {
                                viewModel.openWebDashboard()
                            } label: {
                                Label("Open in Browser", systemImage: "safari")
                            }
                            .controlSize(.small)
                        }
                    }

                    ForEach(viewModel.webDashboardURLs, id: \.self) { urlStr in
                        HStack {
                            Text(urlStr)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                            Spacer()
                            Button("Copy") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(urlStr, forType: .string)
                            }
                            .controlSize(.small)
                        }
                    }
                } else if viewModel.snapshot.webDashboardEnabled {
                    Text("Web Dashboard is starting…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Backup & Restore") {
                Toggle("Include saved credentials (secrets.json)", isOn: $includeSecretsInBackup)
                Text("Backups archive config.json, accessory-map.json, HomeKit pairings, and plugin data so your Apple Home rooms, scenes, and automations survive reinstalls or hardware migrations.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button {
                        viewModel.exportBackup(includeSecrets: includeSecretsInBackup)
                    } label: {
                        Label("Export Backup…", systemImage: "square.and.arrow.up")
                    }
                    .disabled(viewModel.isBusy)

                    Button {
                        viewModel.restoreBackup()
                    } label: {
                        Label("Restore Backup…", systemImage: "square.and.arrow.down")
                    }
                    .disabled(viewModel.isBusy)
                }
            }

            Section("External Plugins (JSON-RPC 2.0)") {
                LabeledContent("Plugins Directory") {
                    Text(viewModel.engine.paths.externalPluginsDirectoryURL.path)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
                HStack {
                    Button("Open Plugins Folder") {
                        viewModel.revealExternalPluginsFolder()
                    }
                    Button("Rescan Plugins") {
                        viewModel.rescanExternalPlugins()
                    }
                }
            }

            Section("Storage & Diagnostics") {
                LabeledContent("Data Directory") {
                    Text(viewModel.engine.paths.baseDirectory.path)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
                LabeledContent("Rolling Log File") {
                    Text(viewModel.engine.paths.currentLogFileURL.path)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
                HStack {
                    Button("Reveal Data Directory") {
                        viewModel.revealDataFolder()
                    }
                    Button("Open Logs Folder") {
                        viewModel.revealLogsFolder()
                    }
                    Button("Export Logs…") {
                        viewModel.exportLogs()
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            hubNameDraft = viewModel.snapshot.hubName
            mainPortDraft = viewModel.snapshot.mainBridgePort.map(String.init) ?? ""
            webPortDraft = String(viewModel.snapshot.webDashboardPort)
        }
    }

    private func saveMainBridge() {
        let trimmedPort = mainPortDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = UInt16(trimmedPort)
        viewModel.updateMainBridgeConfig(name: hubNameDraft, port: port)
    }

    private func saveWebPort() {
        let trimmed = webPortDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = UInt16(trimmed), port >= 1024 else {
            viewModel.bannerIsError = true
            viewModel.bannerMessage = "Web Dashboard port must be between 1024 and 65535."
            return
        }
        viewModel.updateWebDashboardConfig(
            enabled: viewModel.snapshot.webDashboardEnabled,
            port: port,
            bindAllInterfaces: viewModel.snapshot.webDashboardBindAllInterfaces
        )
    }
}

// MARK: - Selectable Action Banner & Formatting Helpers

private struct ActionBannerView: View {
    let message: String
    let isError: Bool
    let onDismiss: () -> Void

    @State private var copied = false

    private var detectedURL: URL? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return nil
        }
        let range = NSRange(message.startIndex..<message.endIndex, in: message)
        return detector.firstMatch(in: message, options: [], range: range)?.url
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(isError ? .red : .green)
                .padding(.top, 2)

            Text(message)
                .font(.caption)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                if let url = detectedURL {
                    Button {
                        NSWorkspace.shared.open(url)
                    } label: {
                        Label("Open Link", systemImage: "safari")
                    }
                    .controlSize(.small)
                }

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(detectedURL?.absoluteString ?? message, forType: .string)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .controlSize(.small)

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption2)
                }
                .buttonStyle(.plain)
                .padding(.leading, 2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(isError ? Color.red.opacity(0.12) : Color.green.opacity(0.10))
    }
}

private func formatDuration(_ seconds: TimeInterval) -> String {
    let total = max(0, Int(seconds))
    let days = total / 86_400
    let hours = (total % 86_400) / 3600
    let minutes = (total % 3600) / 60
    if days > 0 {
        return "\(days)d \(hours)h"
    } else if hours > 0 {
        return "\(hours)h \(minutes)m"
    } else if minutes > 0 {
        return "\(minutes)m"
    } else {
        return "\(total)s"
    }
}

/// Ensures the underlying AppKit `NSWindow` always allows free resizing & full-screen/zoom
/// even when hosted inside a SwiftUI `Window` scene on an `LSUIElement` menu-bar app.
private struct DashboardWindowResizabilityAccessor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in
            configure(window: view?.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { [weak nsView] in
            configure(window: nsView?.window)
        }
    }

    private func configure(window: NSWindow?) {
        guard let window else { return }
        if !window.styleMask.contains(.resizable) {
            window.styleMask.insert(.resizable)
        }
        window.minSize = NSSize(width: 780, height: 520)
        window.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    }
}
