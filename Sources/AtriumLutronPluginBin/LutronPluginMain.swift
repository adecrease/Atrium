import AtriumIPC
import AtriumLutronPlugin
import Foundation

@main
struct LutronPluginMain {
    static func main() async {
        await AtriumExternalPluginRunner.run(AtriumLutronPlugin())
    }
}
