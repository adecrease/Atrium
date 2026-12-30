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
                Image(systemName: viewModel.snapshot.activePluginCount > 0 ? "square.3.layers.3d.middle.filled" : "square.3.layers.3d")
            }
        }
        .menuBarExtraStyle(.window)

        Window("Atrium", id: "dashboard") {
            DashboardWindowView(viewModel: viewModel)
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

    func closeDashboardWindows() {
        for window in NSApp.windows where window.isVisible && window.level == .normal {
            for sheet in window.sheets {
                window.endSheet(sheet)
            }
            window.close()
        }
    }
}
