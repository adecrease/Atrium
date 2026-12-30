import Darwin
import Foundation

/// Discovered Dyson fan on the local LAN via Bonjour `_dyson_mqtt._tcp`.
public struct DysonDiscoveredLANDevice: Sendable, Equatable {
    public let serial: String
    /// Exact MQTT topic prefix advertised in the Bonjour instance name (e.g. "438", "527E", "527K", "475").
    public let mqttProductType: String
    public let ipAddress: String
    public let port: UInt16

    public init(serial: String, mqttProductType: String, ipAddress: String, port: UInt16 = 1883) {
        self.serial = serial
        self.mqttProductType = mqttProductType
        self.ipAddress = ipAddress
        self.port = port
    }
}

/// Pure-Foundation Bonjour browser for `_dyson_mqtt._tcp.` that resolves each Dyson fan's
/// LAN IPv4 address and exact MQTT topic prefix without opening extra MQTT sockets.
public final class DysonBonjourDiscovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate, @unchecked Sendable {
    private let onDiscovered: @Sendable (DysonDiscoveredLANDevice) -> Void
    private var browser: NetServiceBrowser?
    private var resolvingServices: Set<NetService> = []
    private var thread: Thread?
    private var runLoop: CFRunLoop?
    private var stopped = false

    public init(onDiscovered: @escaping @Sendable (DysonDiscoveredLANDevice) -> Void) {
        self.onDiscovered = onDiscovered
        super.init()
    }

    public func start() {
        guard thread == nil else { return }
        stopped = false
        let t = Thread { [weak self] in
            guard let self else { return }
            self.runLoop = CFRunLoopGetCurrent()
            let b = NetServiceBrowser()
            b.delegate = self
            b.searchForServices(ofType: "_dyson_mqtt._tcp.", inDomain: "local.")
            self.browser = b
            while !self.stopped {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.5))
            }
            b.stop()
            self.browser = nil
            self.resolvingServices.removeAll()
        }
        t.name = "dev.atrium.dyson.bonjour"
        self.thread = t
        t.start()
    }

    public func stop() {
        stopped = true
        if let rl = runLoop {
            CFRunLoopStop(rl)
        }
        thread = nil
        runLoop = nil
    }

    /// Parses Bonjour instance name `<productType>_<serial>` (e.g. `527K_XX1-US-123456A`) into `(productType, serial)`.
    public static func parseServiceName(_ name: String) -> (productType: String, serial: String)? {
        let parts = name.split(separator: "_", maxSplits: 1).map(String.init)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        return (parts[0], parts[1])
    }

    // MARK: - NetServiceBrowserDelegate

    public func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        resolvingServices.insert(service)
        service.delegate = self
        service.resolve(withTimeout: 8.0)
    }

    // MARK: - NetServiceDelegate

    public func netServiceDidResolveAddress(_ sender: NetService) {
        defer { resolvingServices.remove(sender) }
        guard let parsed = Self.parseServiceName(sender.name),
              let ip = Self.extractIPv4(from: sender.addresses ?? [])
        else { return }
        let port = sender.port > 0 ? UInt16(sender.port) : 1883
        onDiscovered(
            DysonDiscoveredLANDevice(
                serial: parsed.serial,
                mqttProductType: parsed.productType,
                ipAddress: ip,
                port: port
            )
        )
    }

    public func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        resolvingServices.remove(sender)
    }

    private static func extractIPv4(from addresses: [Data]) -> String? {
        for addrData in addresses {
            let ip: String? = addrData.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress, rawBuf.count >= MemoryLayout<sockaddr_in>.size else {
                    return nil
                }
                let sa = base.assumingMemoryBound(to: sockaddr.self)
                guard sa.pointee.sa_family == UInt8(AF_INET) else { return nil }
                var sin = base.assumingMemoryBound(to: sockaddr_in.self).pointee
                var cstr = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET, &sin.sin_addr, &cstr, socklen_t(INET_ADDRSTRLEN)) != nil else {
                    return nil
                }
                let bytes = cstr.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
                return String(decoding: bytes, as: UTF8.self)
            }
            if let ip, !ip.hasPrefix("169.254.") {
                return ip
            }
        }
        return nil
    }
}
