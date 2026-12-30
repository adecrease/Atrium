import AtriumConcord4Plugin
import AtriumIPC

@main
struct Concord4PluginMain {
    static func main() async {
        await AtriumExternalPluginRunner.run(AtriumConcord4Plugin())
    }
}
