# Atrium

**Atrium** is a native macOS 15+ (Apple Silicon, Swift 6) HomeKit hub and hybrid plugin platform with zero external runtime dependencies—no Node.js, Docker, or `ffmpeg` required.

## Highlights

- **Pure-Swift HAP-IP Engine (`AtriumHAP`)**: Main Bridge, per-plugin Child Bridges, standalone HomeKit cameras/doorbells, SRP-6a + ChaCha20-Poly1305 encrypted sessions, Bonjour (`_hap._tcp`), HomeKit Secure Video (HKSV / HDS), Live View (SRTP), and two-way talkback audio.
- **Native Media Pipeline (`AtriumMedia`)**: Pure-Swift RTSPS ingest, RTP H.264/AAC/Opus depacketizers, GOP ring buffer, fMP4 segmenter, and native `ImageIO` JPEG snapshot resizing.
- **Hybrid Plugin Architecture (`AtriumSDK` + `AtriumIPC`)**:
  - **In-Process Swift plugins** for high-throughput media (UniFi Protect).
  - **Out-of-Process JSON-RPC 2.0 plugins** over Unix domain sockets with crash isolation, supervised restarts, bidirectional secret persistence, and live child-process CPU/RAM telemetry.
- **Native macOS Menu Bar & Dashboard (`AtriumApp`)**:
  - Live overview, per-plugin declarative config forms (with collapsible sections), Main vs. Child Bridge switcher, QR pairing sheets, Bridge rename & fixed-port settings.
  - Searchable/filterable Accessories view with human-friendly controls (Thermostat, Security System, Air Purifier, Heater, Switches) and live camera snapshot previews.
  - Rolling on-disk logs (`~/Library/Logs/Atrium/atrium.log`), one-click log export, and full `.zip` **Backup & Restore** (`config.json`, `accessory-map.json`, `pairings/`, `plugin-data/`, and optional `secrets.json`).

## Included Plugins

| Plugin | Runtime | Protocol | Highlights |
| --- | --- | --- | --- |
| **UniFi Protect** (`dev.atrium.unifi-protect`) | In-Process Swift | Local UDM/NVR Integration API + RTSPS | HKSV recording, Live View, snapshots, doorbell ring, two-way talkback |
| **Concord 4 Alarm** (`dev.atrium.concord4`) | Out-of-Process IPC | SuperBus 2000 RS-232 / TCP `ser2net` | Partitions (Stay/Away/Night/Disarm) + zone sensors |
| **Google Nest** (`dev.atrium.nest`) | Out-of-Process IPC | Official Google SDM API v1 + Cloud Pub/Sub | OAuth 2.0 + real-time Pub/Sub thermostat events & mode/setpoint control |
| **Lutron Caséta Picos** (`dev.atrium.lutron`) | Out-of-Process IPC | Local LAN LAP (8083) + LEAP (8081) mTLS | 1-button hub pairing, multi-button Pico remotes with Single/Double/Long press |
| **Dyson Air Purifiers** (`dev.atrium.dyson`) | Out-of-Process IPC | Local LAN MQTT v3.1 + Bonjour (`_dyson_mqtt._tcp`) | Pure Cool & Hot+Cool (HP7C), Air Purifier, Heater, AQ/PM2.5/VOC/Temp/Humidity, 1-time MyDyson OTP importer |

## Building & Installing

Build the release `.app` bundle and all external plugins into `dist/Atrium.app` and `~/Library/Application Support/Atrium/plugins/`:

```bash
./Scripts/build-app.sh
```

Build, install cleanly into `/Applications/Atrium.app`, and launch (recommended for **Launch at Login**):

```bash
./Scripts/install-app.sh
```

Run the test suite:

```bash
swift test -c release
```

## CLI (`atrium-cli`)

`Atrium.app` bundles `atrium-cli` at `Atrium.app/Contents/MacOS/atrium-cli`:

```bash
swift run atrium-cli paths    # Print data, config, plugins, and pairings directories
swift run atrium-cli plugins  # List built-in and discovered external plugins
swift run atrium-cli run      # Run headless without the GUI
```

## Storage Layout

- **Data & Config**: `~/Library/Application Support/Atrium/`
  - `config.json` — Hub name, bridge ports, temperature units, plugin settings
  - `accessory-map.json` — Stable HomeKit AID/IID mappings
  - `pairings/` — HomeKit pairing state per bridge/camera
  - `plugins/` — Installed out-of-process plugin bundles (`manifest.json` + binary)
  - `plugin-data/` — Per-plugin private storage
  - `secrets.json` — Local secret store (chmod `0600`)
- **Rolling Logs**: `~/Library/Logs/Atrium/atrium.log` (rotates automatically at 5 MB, keeping 3 archives)

## Authoring an External Plugin

Drop a folder into `~/Library/Application Support/Atrium/plugins/<your-plugin>/` containing:

1. `manifest.json` — Plugin ID, name, version, executable path, declarative `configSchema`, and `actions`.
2. Any executable (Swift, Go, Rust, Python, etc.) speaking newline-delimited JSON-RPC 2.0 over the Unix domain socket passed in `ATRIUM_SOCKET_PATH` and authenticating with `ATRIUM_SESSION_TOKEN` via `plugin.hello`.

For Swift plugins, link `AtriumSDK` + `AtriumIPC` and run your `AtriumPlugin` actor with `AtriumExternalPluginRunner.run(plugin:)`.
