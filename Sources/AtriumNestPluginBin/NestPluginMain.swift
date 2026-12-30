import AtriumIPC
import AtriumNestPlugin
import Foundation

@main
struct NestPluginMain {
    static func main() async {
        await AtriumExternalPluginRunner.run(AtriumNestPlugin())
    }
}
