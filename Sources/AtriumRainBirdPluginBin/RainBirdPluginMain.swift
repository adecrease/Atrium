import AtriumIPC
import AtriumRainBirdPlugin

@main
struct RainBirdPluginMain {
    static func main() async {
        await AtriumExternalPluginRunner.run(AtriumRainBirdPlugin())
    }
}
