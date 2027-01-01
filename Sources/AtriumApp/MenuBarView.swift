import AppKit
import AtriumCore
import AtriumSDK
import SwiftUI

struct MenuBarView: View {
    @Bindable var viewModel: AtriumViewModel
    @Environment(\.openWindow) private var openWindow

    private struct PluginRow: Identifiable {
        let id: String
        let name: String
        let iconSymbol: String
        let healthColor: Color
        let statusText: String
        let memoryMB: Double?
        let exposedAccessoryCount: Int
    }

    private var headerHubName: String {
        if viewModel.isDaemonMode {
            return viewModel.daemonSnapshot?.hubName ?? "Atrium Hub"
        }
        return viewModel.snapshot.hubName
    }

    private var activePluginCount: Int {
        viewModel.menuBarActivePluginCount
    }

    private var totalAccessoryCount: Int {
        if viewModel.isDaemonMode {
            return viewModel.daemonSnapshot?.accessories.count ?? 0
        }
        return viewModel.snapshot.accessories.count
    }

    private var cpuPercent: Double {
        if viewModel.isDaemonMode {
            return viewModel.daemonSnapshot?.metrics.cpuPercent ?? 0
        }
        return viewModel.snapshot.metrics.cpuPercent
    }

    private var residentMemoryMB: Double {
        if viewModel.isDaemonMode {
            return viewModel.daemonSnapshot?.metrics.residentMemoryMB ?? 0
        }
        return viewModel.snapshot.metrics.residentMemoryMB
    }

    private var childProcessCount: Int {
        if viewModel.isDaemonMode {
            return viewModel.daemonSnapshot?.metrics.childProcessCount ?? 0
        }
        return viewModel.snapshot.metrics.childProcessCount
    }

    private var pluginRows: [PluginRow] {
        if viewModel.isDaemonMode {
            return (viewModel.daemonSnapshot?.plugins ?? []).map { plugin in
                PluginRow(
                    id: plugin.id,
                    name: plugin.name,
                    iconSymbol: plugin.iconSymbol,
                    healthColor: healthColor(stateKey: plugin.healthState),
                    statusText: plugin.statusDetail ?? plugin.healthLabel,
                    memoryMB: plugin.processMetrics?.residentMemoryMB,
                    exposedAccessoryCount: plugin.exposedAccessoryCount
                )
            }
        }
        return viewModel.snapshot.plugins.map { plugin in
            PluginRow(
                id: plugin.id,
                name: plugin.manifest.name,
                iconSymbol: plugin.manifest.iconSymbol,
                healthColor: healthColor(plugin.health),
                statusText: plugin.statusDetail ?? plugin.health.label,
                memoryMB: plugin.processMetrics?.residentMemoryMB,
                exposedAccessoryCount: plugin.exposedAccessoryCount
            )
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header
            HStack {
                Image(systemName: "square.3.layers.3d.middle.filled")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(headerHubName)
                            .font(.headline)
                        if viewModel.isDaemonMode {
                            Text("Service")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.green.opacity(0.18))
                                .foregroundStyle(.green)
                                .clipShape(Capsule())
                                .help("Running as pre-login macOS LaunchDaemon (PID \(viewModel.daemonState?.pid ?? 0))")
                        }
                    }
                    Text("\(activePluginCount) active plugin(s) • \(totalAccessoryCount) accessory(ies)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 1) {
                    Text(String(format: "%.1f%% CPU", cpuPercent))
                    let procs = childProcessCount + 1
                    Text(String(format: "%.0f MB (%d)", residentMemoryMB, procs))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .help("Combined CPU & RAM across Atrium and \(childProcessCount) external plugin process(es)")
            }

            Divider()

            // Plugin health summary
            if pluginRows.isEmpty {
                Text(viewModel.isDaemonMode ? "Connecting to Atrium system service…" : "No plugins loaded.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(pluginRows) { plugin in
                        HStack(spacing: 8) {
                            Circle()
                                .fill(plugin.healthColor)
                                .frame(width: 8, height: 8)
                            Image(systemName: plugin.iconSymbol)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(width: 14)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(plugin.name)
                                    .font(.callout.weight(.medium))
                                Text(plugin.statusText)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if let mem = plugin.memoryMB {
                                Text(String(format: "%.0fM", mem))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                            if plugin.exposedAccessoryCount > 0 {
                                Text("\(plugin.exposedAccessoryCount)")
                                    .font(.caption2.monospacedDigit())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.quaternary)
                                    .clipShape(Capsule())
                            }
                        }
                    }
                }
            }

            Divider()

            // Quick Actions
            VStack(alignment: .leading, spacing: 4) {
                MenuBarHoverRow(
                    title: "Open Dashboard",
                    systemImage: "macwindow",
                    shortcutText: nil
                ) {
                    AtriumAppDelegate.shared?.showDockIcon()
                    openWindow(id: "dashboard")
                    NSApp.activate(ignoringOtherApps: true)
                }

                if viewModel.isWebServerRunning {
                    MenuBarHoverRow(
                        title: "Open Web Dashboard",
                        systemImage: "globe",
                        shortcutText: nil
                    ) {
                        viewModel.openWebDashboard()
                    }
                }

                MenuBarHoverRow(
                    title: viewModel.isBusy ? "Restarting Hub…" : "Restart Hub",
                    systemImage: "arrow.triangle.2.circlepath",
                    shortcutText: nil
                ) {
                    viewModel.restartHub()
                }
                .disabled(viewModel.isBusy)

                Divider()
                    .padding(.vertical, 2)

                MenuBarHoverRow(
                    title: viewModel.isDaemonMode ? "Quit Menu Bar App" : "Quit Atrium",
                    systemImage: nil,
                    shortcutText: viewModel.isDaemonMode ? "Hub stays on" : nil
                ) {
                    viewModel.shutdownAndQuit()
                }
            }
        }
        .padding(12)
        .frame(width: 320)
    }

    private func healthColor(_ state: PluginHealthState) -> Color {
        switch state {
        case .running: return .green
        case .starting: return .blue
        case .degraded: return .orange
        case .error: return .red
        case .disabled, .stopped: return .gray
        }
    }

    private func healthColor(stateKey: String) -> Color {
        switch stateKey {
        case "running": return .green
        case "starting": return .blue
        case "degraded": return .orange
        case "error": return .red
        default: return .gray
        }
    }
}

private struct MenuBarHoverRow: View {
    let title: String
    let systemImage: String?
    let shortcutText: String?
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .frame(width: 16)
                }
                Text(title)
                Spacer()
                if let shortcutText {
                    Text(shortcutText)
                        .font(.caption)
                        .foregroundStyle(isHovered ? Color.white.opacity(0.85) : Color.secondary)
                }
            }
            .foregroundStyle(isHovered ? Color.white : Color.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovered ? Color.accentColor : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}
