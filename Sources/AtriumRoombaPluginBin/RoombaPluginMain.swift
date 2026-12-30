import AtriumIPC
import AtriumRoombaPlugin
import Foundation

@main
struct RoombaPluginMain {
    static func main() async {
        await AtriumExternalPluginRunner.run(AtriumRoombaPlugin())
    }
}
