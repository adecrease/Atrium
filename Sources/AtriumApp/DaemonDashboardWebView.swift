import AppKit
import SwiftUI
import WebKit

/// Native macOS window wrapper displaying the running background LaunchDaemon's Web Dashboard
/// inside a `WKWebView` so `Atrium.app` never spawns a duplicate hub or collides on HAP/Matter ports.
struct DaemonDashboardWebView: View {
    @Bindable var viewModel: AtriumViewModel
    @State private var reloadToken = UUID()

    var body: some View {
        VStack(spacing: 0) {
            if let url = viewModel.daemonLocalDashboardURL {
                DaemonWKWebViewRepresentable(url: url, reloadToken: reloadToken)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label("Atrium System Service", systemImage: "server.rack")
                } description: {
                    Text("The Atrium background LaunchDaemon is running (PID \(viewModel.daemonState?.pid ?? 0)), but its Web Dashboard is currently disabled.")
                } actions: {
                    Button("Retry Connection") {
                        Task { await viewModel.refreshDaemonStatus() }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(viewModel.daemonSnapshot?.isRunning == true ? Color.green : Color.orange)
                        .frame(width: 7, height: 7)
                    Text("System Service")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .help("Connected to Atrium LaunchDaemon (PID \(viewModel.daemonState?.pid ?? 0))")
            }
            ToolbarItem(placement: .automatic) {
                Button {
                    reloadToken = UUID()
                } label: {
                    Label("Reload", systemImage: "arrow.clockwise")
                }
                .help("Reload Dashboard")
            }
            if viewModel.isWebServerRunning {
                ToolbarItem(placement: .automatic) {
                    Button {
                        viewModel.openWebDashboard()
                    } label: {
                        Label("Open in Browser", systemImage: "safari")
                    }
                    .help("Open Web Dashboard in your default browser")
                }
            }
        }
    }
}

private struct DaemonWKWebViewRepresentable: NSViewRepresentable {
    let url: URL
    let reloadToken: UUID

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        context.coordinator.lastURL = url
        context.coordinator.lastReloadToken = reloadToken
        webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        if context.coordinator.lastURL != url || context.coordinator.lastReloadToken != reloadToken {
            context.coordinator.lastURL = url
            context.coordinator.lastReloadToken = reloadToken
            webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var lastURL: URL?
        var lastReloadToken: UUID?

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            // Keep localhost daemon navigation inside the window; open external links (e.g. OAuth / docs) in default browser.
            if let targetURL = navigationAction.request.url,
               let host = targetURL.host?.lowercased(),
               host != "127.0.0.1" && host != "localhost" && !host.hasSuffix(".local")
            {
                NSWorkspace.shared.open(targetURL)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }
}
