import AtriumDysonPlugin
import AtriumIPC
import Foundation

@main
struct DysonPluginMain {
    static func main() async {
        await AtriumExternalPluginRunner.run(AtriumDysonPlugin())
    }
}
