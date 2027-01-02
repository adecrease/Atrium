// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Atrium",
    platforms: [
        .macOS(.v15),
    ],
    products: [
        .executable(name: "Atrium", targets: ["AtriumApp"]),
        .executable(name: "atrium-cli", targets: ["AtriumCLI"]),
        .executable(name: "atrium-plugin-concord4", targets: ["AtriumConcord4PluginBin"]),
        .executable(name: "atrium-plugin-nest", targets: ["AtriumNestPluginBin"]),
        .executable(name: "atrium-plugin-lutron", targets: ["AtriumLutronPluginBin"]),
        .executable(name: "atrium-plugin-dyson", targets: ["AtriumDysonPluginBin"]),
        .executable(name: "atrium-plugin-roomba", targets: ["AtriumRoombaPluginBin"]),
        .executable(name: "atrium-plugin-rainbird", targets: ["AtriumRainBirdPluginBin"]),
        .library(name: "AtriumMedia", targets: ["AtriumMedia"]),
        .library(name: "AtriumHAP", targets: ["AtriumHAP"]),
        .library(name: "AtriumMatter", targets: ["AtriumMatter"]),
        .library(name: "AtriumSDK", targets: ["AtriumSDK"]),
        .library(name: "AtriumIPC", targets: ["AtriumIPC"]),
        .library(name: "AtriumCore", targets: ["AtriumCore"]),
        .library(name: "AtriumWeb", targets: ["AtriumWeb"]),
        .library(name: "AtriumProtectPlugin", targets: ["AtriumProtectPlugin"]),
        .library(name: "AtriumConcord4Plugin", targets: ["AtriumConcord4Plugin"]),
        .library(name: "AtriumNestPlugin", targets: ["AtriumNestPlugin"]),
        .library(name: "AtriumLutronPlugin", targets: ["AtriumLutronPlugin"]),
        .library(name: "AtriumDysonPlugin", targets: ["AtriumDysonPlugin"]),
        .library(name: "AtriumRoombaPlugin", targets: ["AtriumRoombaPlugin"]),
        .library(name: "AtriumRainBirdPlugin", targets: ["AtriumRainBirdPlugin"]),
    ],
    targets: [
        // Pure-Swift RTSPS ingest, RTP/H.264/Audio depacketizers, GOP ring buffer, SRTP, fMP4, Talkback
        .target(
            name: "AtriumMedia"
        ),

        // Pure-Swift HAP-IP server, Bonjour, TLV8, SRP-6a, Pairing, Service Catalog, Bridge & Camera/HKSV/HDS
        .target(
            name: "AtriumHAP",
            dependencies: [
                "AtriumMedia",
            ]
        ),

        // Pure-Swift Matter 1.4 protocol stack (TLV, Base38 QR, P-256 SPAKE2+, AES-CCM, MRP, PASE, CASE, IM, RVC Clusters)
        .target(
            name: "AtriumMatter"
        ),

        // Public plugin contract: AtriumPlugin, PluginContext, ConfigSchema, Accessory & Camera descriptors
        .target(
            name: "AtriumSDK",
            dependencies: [
                "AtriumMedia",
            ]
        ),

        // Out-of-process JSON-RPC 2.0 plugin host over Unix domain sockets
        .target(
            name: "AtriumIPC",
            dependencies: [
                "AtriumSDK",
            ]
        ),

        // Central hub runtime: AtriumEngine, HAPBridgeManager, AccessoryIDRegistry, ConfigStore, LogHub
        .target(
            name: "AtriumCore",
            dependencies: [
                "AtriumSDK",
                "AtriumHAP",
                "AtriumMatter",
                "AtriumMedia",
                "AtriumIPC",
            ]
        ),

        // Built-in pure-Swift Web Dashboard HTTP/SSE server & SPA assets
        .target(
            name: "AtriumWeb",
            dependencies: [
                "AtriumCore",
                "AtriumSDK",
                "AtriumHAP",
            ]
        ),

        // Flagship first-party UniFi Protect plugin (HKSV, Live View, Doorbell, Two-Way Audio)
        .target(
            name: "AtriumProtectPlugin",
            dependencies: [
                "AtriumSDK",
                "AtriumMedia",
            ]
        ),

        // GE / Interlogix Concord 4 Security Panel plugin library
        .target(
            name: "AtriumConcord4Plugin",
            dependencies: [
                "AtriumSDK",
            ]
        ),

        // Standalone out-of-process JSON-RPC 2.0 executable for Concord 4
        .executableTarget(
            name: "AtriumConcord4PluginBin",
            dependencies: [
                "AtriumConcord4Plugin",
                "AtriumIPC",
            ]
        ),

        // Google Nest Learning Thermostat plugin library
        .target(
            name: "AtriumNestPlugin",
            dependencies: [
                "AtriumSDK",
            ]
        ),

        // Standalone out-of-process JSON-RPC 2.0 executable for Google Nest
        .executableTarget(
            name: "AtriumNestPluginBin",
            dependencies: [
                "AtriumNestPlugin",
                "AtriumIPC",
            ]
        ),

        // Lutron Caséta / Pro / RA2 Select LEAP Pico remote plugin library
        .target(
            name: "AtriumLutronPlugin",
            dependencies: [
                "AtriumSDK",
            ]
        ),

        // Standalone out-of-process JSON-RPC 2.0 executable for Lutron Caséta Picos
        .executableTarget(
            name: "AtriumLutronPluginBin",
            dependencies: [
                "AtriumLutronPlugin",
                "AtriumIPC",
            ]
        ),

        // Pure-Swift local MQTT Dyson Pure Cool & Hot+Cool plugin library
        .target(
            name: "AtriumDysonPlugin",
            dependencies: [
                "AtriumSDK",
            ]
        ),

        // Standalone out-of-process JSON-RPC 2.0 executable for Dyson fans
        .executableTarget(
            name: "AtriumDysonPluginBin",
            dependencies: [
                "AtriumDysonPlugin",
                "AtriumIPC",
            ]
        ),

        // Pure-Swift local TLS MQTT iRobot Roomba plugin exposing Matter 1.4 RVC
        .target(
            name: "AtriumRoombaPlugin",
            dependencies: [
                "AtriumSDK",
            ]
        ),

        // Standalone out-of-process JSON-RPC 2.0 executable for iRobot Roomba (Matter)
        .executableTarget(
            name: "AtriumRoombaPluginBin",
            dependencies: [
                "AtriumRoombaPlugin",
                "AtriumIPC",
            ]
        ),

        // Pure-Swift local LAN Rain Bird LNK/LNK2 Irrigation System plugin library
        .target(
            name: "AtriumRainBirdPlugin",
            dependencies: [
                "AtriumSDK",
            ]
        ),

        // Standalone out-of-process JSON-RPC 2.0 executable for Rain Bird Irrigation
        .executableTarget(
            name: "AtriumRainBirdPluginBin",
            dependencies: [
                "AtriumRainBirdPlugin",
                "AtriumIPC",
            ]
        ),

        // Native macOS MenuBarExtra + SwiftUI Dashboard application (only links in-process media plugins)
        .executableTarget(
            name: "AtriumApp",
            dependencies: [
                "AtriumCore",
                "AtriumWeb",
                "AtriumSDK",
                "AtriumHAP",
                "AtriumProtectPlugin",
            ]
        ),

        // Headless CLI, LaunchDaemon runner & diagnostics tool
        .executableTarget(
            name: "AtriumCLI",
            dependencies: [
                "AtriumCore",
                "AtriumWeb",
                "AtriumSDK",
                "AtriumIPC",
                "AtriumProtectPlugin",
            ]
        ),

        // Swift Testing suites
        .testTarget(
            name: "AtriumMediaTests",
            dependencies: ["AtriumMedia"]
        ),
        .testTarget(
            name: "AtriumHAPTests",
            dependencies: [
                "AtriumHAP",
                "AtriumMedia",
            ]
        ),
        .testTarget(
            name: "AtriumMatterTests",
            dependencies: [
                "AtriumMatter",
            ]
        ),
        .testTarget(
            name: "AtriumCoreTests",
            dependencies: [
                "AtriumCore",
                "AtriumSDK",
                "AtriumHAP",
                "AtriumMedia",
            ]
        ),
        .testTarget(
            name: "AtriumWebTests",
            dependencies: [
                "AtriumWeb",
                "AtriumCore",
                "AtriumSDK",
                "AtriumHAP",
            ]
        ),
        .testTarget(
            name: "AtriumIPCTests",
            dependencies: [
                "AtriumIPC",
                "AtriumCore",
                "AtriumSDK",
                "AtriumHAP",
            ]
        ),
        .testTarget(
            name: "AtriumProtectPluginTests",
            dependencies: [
                "AtriumProtectPlugin",
                "AtriumCore",
                "AtriumSDK",
            ]
        ),
        .testTarget(
            name: "AtriumConcord4PluginTests",
            dependencies: [
                "AtriumConcord4Plugin",
                "AtriumCore",
                "AtriumSDK",
                "AtriumHAP",
            ]
        ),
        .testTarget(
            name: "AtriumNestPluginTests",
            dependencies: [
                "AtriumNestPlugin",
                "AtriumCore",
                "AtriumSDK",
                "AtriumHAP",
            ]
        ),
        .testTarget(
            name: "AtriumLutronPluginTests",
            dependencies: [
                "AtriumLutronPlugin",
                "AtriumCore",
                "AtriumSDK",
                "AtriumHAP",
            ]
        ),
        .testTarget(
            name: "AtriumDysonPluginTests",
            dependencies: [
                "AtriumDysonPlugin",
                "AtriumCore",
                "AtriumSDK",
                "AtriumHAP",
            ]
        ),
        .testTarget(
            name: "AtriumRoombaPluginTests",
            dependencies: [
                "AtriumRoombaPlugin",
                "AtriumCore",
                "AtriumSDK",
                "AtriumMatter",
            ]
        ),
        .testTarget(
            name: "AtriumRainBirdPluginTests",
            dependencies: [
                "AtriumRainBirdPlugin",
                "AtriumCore",
                "AtriumSDK",
                "AtriumHAP",
            ]
        ),
    ]
)
