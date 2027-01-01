import AppKit
import SwiftUI

@main
struct AtriumApp: App {
    @NSApplicationDelegateAdaptor(AtriumAppDelegate.self) private var appDelegate
    @State private var viewModel: AtriumViewModel

    init() {
        NSApplication.shared.setActivationPolicy(.accessory)
        let vm = AtriumViewModel()
        _viewModel = State(initialValue: vm)
        vm.start()
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(viewModel: viewModel)
        } label: {
            Label {
                Text("Atrium")
            } icon: {
                Image(systemName: viewModel.menuBarActivePluginCount > 0 ? "square.3.layers.3d.middle.filled" : "square.3.layers.3d")
            }
        }
        .menuBarExtraStyle(.window)

        Window("Atrium", id: "dashboard") {
            Group {
                if viewModel.isDaemonMode {
                    DaemonDashboardWebView(viewModel: viewModel)
                } else {
                    DashboardWindowView(viewModel: viewModel)
                }
            }
            .frame(minWidth: 780, idealWidth: 960, maxWidth: .infinity, minHeight: 520, idealHeight: 640, maxHeight: .infinity)
        }
        .defaultSize(width: 960, height: 640)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .appTermination) {
                Button("Close Window") {
                    AtriumAppDelegate.shared?.closeDashboardWindows()
                }
                .keyboardShortcut("q", modifiers: .command)
            }
        }
    }
}

/// Ensures Command+Q on the Dashboard closes the window without stopping the hub;
/// quitting is only permitted from the menu bar "Quit Atrium" item (or system shutdown / AppleEvent quit).
@MainActor
final class AtriumAppDelegate: NSObject, NSApplicationDelegate {
    static weak var shared: AtriumAppDelegate?

    var allowTermination = false
    private var isSystemPoweringOff = false
    private var keyMonitor: Any?
    private var powerOffObserver: NSObjectProtocol?
    private var windowObservers: [NSObjectProtocol] = []

    override init() {
        super.init()
        Self.shared = self
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.shared = self

        powerOffObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isSystemPoweringOff = true
            }
        }

        let nc = NotificationCenter.default
        let showNames: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didBecomeMainNotification,
        ]
        for name in showNames {
            let obs = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let win = note.object as? NSWindow
                MainActor.assumeIsolated {
                    if let win, self?.isDashboardWindow(win) == true {
                        self?.showDockIcon()
                    }
                }
            }
            windowObservers.append(obs)
        }

        let closeObs = nc.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] note in
            let closing = note.object as? NSWindow
            MainActor.assumeIsolated {
                if let closing, self?.isDashboardWindow(closing) == true {
                    self?.syncDockVisibility(excluding: closing)
                }
            }
        }
        windowObservers.append(closeObs)

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "q" {
                MainActor.assumeIsolated {
                    self?.closeDashboardWindows()
                }
                return nil
            }
            return event
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        for window in NSApp.windows where isDashboardWindow(window) {
            window.deminiaturize(nil)
            window.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if allowTermination || isSystemPoweringOff {
            return .terminateNow
        }
        if let event = NSAppleEventManager.shared().currentAppleEvent,
           event.eventClass == AEEventClass(kCoreEventClass),
           event.eventID == AEEventID(kAEQuitApplication)
        {
            return .terminateNow
        }
        closeDashboardWindows()
        return .terminateCancel
    }

    func showDockIcon() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
    }

    func closeDashboardWindows() {
        for window in NSApp.windows where window.isVisible && isDashboardWindow(window) {
            for sheet in window.sheets {
                window.endSheet(sheet)
            }
            window.close()
        }
        syncDockVisibility(excluding: nil)
    }

    private func isDashboardWindow(_ window: NSWindow) -> Bool {
        window.level == .normal
            && window.sheetParent == nil
            && window.styleMask.contains(.titled)
            && !window.isKind(of: NSPanel.self)
    }

    private func syncDockVisibility(excluding: NSWindow?) {
        let hasOpenDashboard = NSApp.windows.contains { window in
            window !== excluding && (window.isVisible || window.isMiniaturized) && isDashboardWindow(window)
        }
        let target: NSApplication.ActivationPolicy = hasOpenDashboard ? .regular : .accessory
        if NSApp.activationPolicy() != target {
            NSApp.setActivationPolicy(target)
        }
    }
}
