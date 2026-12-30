import AppKit
import AtriumCore
import CoreImage
import SwiftUI

/// Renders a crisp, pixel-aligned Apple HomeKit QR code sheet for any Bridge, Child Bridge, or Standalone Accessory.
struct BridgePairingSheet: View {
    let bridge: BridgeRuntimeSnapshot
    let onResetPairing: () -> Void

    @Environment(\.dismiss) private var dismiss

    private var kindLabel: String {
        switch bridge.kind {
        case .mainBridge: return "HomeKit Bridge"
        case .childBridge: return "Child Bridge"
        case .matterNode: return "Matter 1.4 Device"
        case .standaloneCamera: return bridge.category == .videoDoorbell ? "Video Doorbell" : "Standalone IP Camera"
        case .standaloneAccessory: return "Standalone Accessory"
        }
    }

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(bridge.name)
                        .font(.headline)
                    Text("\(bridge.model) • \(kindLabel)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Label(
                    bridge.isPaired ? "Paired" : "Ready to Pair",
                    systemImage: bridge.isPaired ? "checkmark.seal.fill" : "qrcode"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(bridge.isPaired ? .green : .blue)
            }

            if let uri = bridge.setupURI, let qrImage = Self.makeQRImage(from: uri) {
                VStack(spacing: 10) {
                    Image(nsImage: qrImage)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 196, height: 196)
                        .padding(14)
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .shadow(color: .black.opacity(0.12), radius: 6, y: 2)

                    if let code = bridge.setupCode {
                        Text(code)
                            .font(.system(size: 24, weight: .bold, design: .monospaced))
                            .textSelection(.enabled)
                    }

                    Text(
                        bridge.kind == .matterNode
                            ? "Open Apple Home → + → Add Accessory and scan this Matter QR code (or tap More Options to enter the 11-digit code)."
                            : "Open Apple Home → + → Add Accessory and scan this code."
                    )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            } else {
                Text("This bridge is not currently running.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 32)
            }

            HStack(spacing: 14) {
                if let deviceID = bridge.deviceID {
                    Text("ID: \(deviceID)")
                }
                if let port = bridge.port {
                    Text("Port: \(port)")
                }
                Text("c#: \(bridge.configurationNumber)")
            }
            .font(.caption2.monospaced())
            .foregroundStyle(.secondary)

            Divider()

            HStack {
                if bridge.isPaired {
                    Button("Reset Pairing", role: .destructive) {
                        onResetPairing()
                    }
                }
                Spacer()
                Button("Done") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 370)
    }

    private static func makeQRImage(from text: String) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }

        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let rep = NSCIImageRep(ciImage: scaled)
        let nsImage = NSImage(size: rep.size)
        nsImage.addRepresentation(rep)
        return nsImage
    }
}
