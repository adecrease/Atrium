import AppKit
import AtriumCore
import AtriumSDK
import SwiftUI

struct MenuBarView: View {
    @Bindable var viewModel: AtriumViewModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header
            HStack {
                Image(systemName: "square.3.layers.3d.middle.filled")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 1) {
                    Text(viewModel.snapshot.hubName)
                        .font(.headline)
                    Text("\(viewModel.snapshot.activePluginCount) active plugin(s) • \(viewModel.snapshot.accessories.count) accessory(ies)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 1) {
                    Text(String(format: "%.1f%% CPU", viewModel.snapshot.metrics.cpuPercent))
                    let procs = viewModel.snapshot.metrics.childProcessCount + 1
                    Text(String(format: "%.0f MB (%d)", viewModel.snapshot.metrics.residentMemoryMB, procs))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .help("Combined CPU & RAM across Atrium and \(viewModel.snapshot.metrics.childProcessCount) external plugin process(es)")
            }

            Divider()

            // Plugin health summary
            if viewModel.snapshot.plugins.isEmpty {
                Text("No plugins loaded.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(viewModel.snapshot.plugins) { plugin in
                        HStack(spacing: 8) {
                            Circle()
                                .fill(healthColor(plugin.health))
                                .frame(width: 8, height: 8)
                            Image(systemName: plugin.manifest.iconSymbol)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(width: 14)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(plugin.manifest.name)
                                    .font(.callout.weight(.medium))
                                Text(plugin.statusDetail ?? plugin.health.label)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if let pm = plugin.processMetrics {
                                Text(String(format: "%.0fM", pm.residentMemoryMB))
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
                    title: "Quit Atrium",
                    systemImage: nil,
                    shortcutText: nil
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
