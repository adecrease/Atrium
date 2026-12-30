import AppKit
import SwiftUI

@main
struct AtriumApp: App {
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
    }
}
