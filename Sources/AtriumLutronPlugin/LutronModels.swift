import AtriumSDK
import Foundation

// MARK: - Pairing Credentials

public struct LutronPairingCredentials: Sendable, Codable, Equatable {
    public let privateKeyPEM: String
    public let certificatePEM: String
    public let caCertificatePEM: String
    public let leapVersion: String?

    public init(
        privateKeyPEM: String,
        certificatePEM: String,
        caCertificatePEM: String,
        leapVersion: String? = nil
    ) {
        self.privateKeyPEM = privateKeyPEM
        self.certificatePEM = certificatePEM
        self.caCertificatePEM = caCertificatePEM
        self.leapVersion = leapVersion
    }

    public var isComplete: Bool {
        !privateKeyPEM.isEmpty && !certificatePEM.isEmpty && !caCertificatePEM.isEmpty
    }
}

// MARK: - Pico Device & Button Domain Models

/// Known Lutron Pico device types reported over LEAP (`/device`).
public enum LutronPicoType: String, Sendable, Codable, Equatable, CaseIterable {
    case pico1Button = "Pico1Button"
    case pico2Button = "Pico2Button"
    case pico2ButtonRaiseLower = "Pico2ButtonRaiseLower"
    case pico3Button = "Pico3Button"
    case pico3ButtonRaiseLower = "Pico3ButtonRaiseLower"
    case pico4Button = "Pico4Button"
    case pico4ButtonScene = "Pico4ButtonScene"
    case pico4ButtonZone = "Pico4ButtonZone"
    case pico4Button2Group = "Pico4Button2Group"
    case paddleSwitchPico = "PaddleSwitchPico"

    public static func isSupportedPicoDeviceType(_ raw: String) -> Bool {
        LutronPicoType(rawValue: raw) != nil
    }

    public var friendlyModelName: String {
        switch self {
        case .pico1Button: return "Pico 1-Button Remote"
        case .pico2Button: return "Pico 2-Button Remote"
        case .pico2ButtonRaiseLower: return "Pico 2-Button w/ Raise/Lower"
        case .pico3Button: return "Pico 3-Button Remote"
        case .pico3ButtonRaiseLower: return "Pico 5-Button Remote"
        case .pico4Button: return "Pico 4-Button Remote"
        case .pico4ButtonScene: return "Pico 4-Button Scene Remote"
        case .pico4ButtonZone: return "Pico 4-Button Zone Remote"
        case .pico4Button2Group: return "Pico 4-Button 2-Group Remote"
        case .paddleSwitchPico: return "Pico Paddle Remote"
        }
    }

    /// Maps LEAP `ButtonNumber` to `(physicalOrderTopToBottom, displayName)`.
    ///
    /// Matches Lutron LEAP's physical Caséta Pico numbering:
    /// - 5-button `Pico3ButtonRaiseLower`: 0=On, 3=Raise, 1=Favorite, 4=Lower, 2=Off
    /// - 4-button `Pico2ButtonRaiseLower`: 0=On, 3=Raise, 4=Lower, 2=Off
    /// - 3-button `Pico3Button`: 0=On, 1=Favorite, 2=Off
    /// - 2-button `Pico2Button` / `PaddleSwitchPico`: 0=On, 2=Off (or 0=On, 1=Off)
    /// - 4-button Scene/Zone/2Group: 1..4 top-to-bottom
    public func buttonMetadata(forButtonNumber num: Int) -> (order: Int, label: String) {
        switch self {
        case .pico3ButtonRaiseLower:
            switch num {
            case 0: return (1, "On")
            case 3: return (2, "Raise")
            case 1: return (3, "Favorite")
            case 4: return (4, "Lower")
            case 2: return (5, "Off")
            default: return (10 + num, "Button \(num + 1)")
            }
        case .pico2ButtonRaiseLower:
            switch num {
            case 0: return (1, "On")
            case 3: return (2, "Raise")
            case 4: return (3, "Lower")
            case 2: return (4, "Off")
            default: return (10 + num, "Button \(num + 1)")
            }
        case .pico3Button:
            switch num {
            case 0: return (1, "On")
            case 1: return (2, "Favorite")
            case 2: return (3, "Off")
            default: return (10 + num, "Button \(num + 1)")
            }
        case .pico2Button, .paddleSwitchPico:
            switch num {
            case 0: return (1, "On")
            case 1, 2: return (2, "Off")
            default: return (10 + num, "Button \(num + 1)")
            }
        case .pico1Button:
            return (1, "Button 1")
        case .pico4Button, .pico4ButtonScene, .pico4ButtonZone, .pico4Button2Group:
            switch num {
            case 0, 1: return (1, "Button 1")
            case 2: return (2, "Button 2")
            case 3: return (3, "Button 3")
            case 4: return (4, "Button 4")
            default: return (10 + num, "Button \(num)")
            }
        }
    }
}

public struct LutronPicoButton: Sendable, Equatable, Identifiable {
    public var id: String { buttonID }

    /// LEAP button ID extracted from `/button/{id}`.
    public let buttonID: String
    /// Parent LEAP button group ID extracted from `/buttongroup/{id}`.
    public let buttonGroupID: String
    /// Raw LEAP `ButtonNumber`.
    public let buttonNumber: Int
    /// 1-based HomeKit `ServiceLabelIndex` ordered top-to-bottom on the physical Pico.
    public let serviceLabelIndex: Int
    /// Human-readable button name (e.g. "On", "Raise", "Favorite", "Lower", "Off").
    public let label: String

    public init(
        buttonID: String,
        buttonGroupID: String,
        buttonNumber: Int,
        serviceLabelIndex: Int,
        label: String
    ) {
        self.buttonID = buttonID
        self.buttonGroupID = buttonGroupID
        self.buttonNumber = buttonNumber
        self.serviceLabelIndex = serviceLabelIndex
        self.label = label
    }
}

public struct LutronPicoDevice: Sendable, Equatable, Identifiable {
    public var id: String { deviceID }

    /// LEAP device ID extracted from `/device/{id}`.
    public let deviceID: String
    public let name: String
    public let roomName: String?
    public let deviceType: LutronPicoType
    public let modelNumber: String
    public let serialNumber: String
    public let buttonGroupIDs: [String]
    /// Ordered top-to-bottom with contiguous `serviceLabelIndex` (`1...buttons.count`).
    public let buttons: [LutronPicoButton]

    public init(
        deviceID: String,
        name: String,
        roomName: String?,
        deviceType: LutronPicoType,
        modelNumber: String,
        serialNumber: String,
        buttonGroupIDs: [String],
        buttons: [LutronPicoButton]
    ) {
        self.deviceID = deviceID
        self.name = name
        self.roomName = roomName
        self.deviceType = deviceType
        self.modelNumber = modelNumber
        self.serialNumber = serialNumber
        self.buttonGroupIDs = buttonGroupIDs
        self.buttons = buttons
    }
}

// MARK: - LEAP Wire Helpers

public enum LutronLEAPParser {
    /// Extracts numeric ID from any LEAP href like `"/device/4"`, `"/button/23"`, or `"/button/23/status/event"`.
    public static func idFromHref(_ href: String) -> String? {
        let components = href.split(separator: "/").map(String.init)
        for comp in components where !comp.isEmpty && comp.allSatisfy(\.isNumber) {
            return comp
        }
        return nil
    }

    /// Parses `/area` response body into `[areaID: areaName]`.
    public static func parseAreas(from body: [String: JSONValue]?) -> [String: String] {
        guard let areas = body?["Areas"]?.arrayValue else { return [:] }
        var map: [String: String] = [:]
        for item in areas {
            guard let obj = item.objectValue,
                  let href = obj["href"]?.stringValue,
                  let id = idFromHref(href),
                  let name = obj["Name"]?.stringValue
            else { continue }
            map[id] = name
        }
        return map
    }

    /// Parses Caséta `/device` + `/button` responses into strongly-typed `LutronPicoDevice` models.
    public static func parseCasetaPicos(
        devicesBody: [String: JSONValue]?,
        buttonsBody: [String: JSONValue]?,
        areas: [String: String]
    ) -> [LutronPicoDevice] {
        guard let devices = devicesBody?["Devices"]?.arrayValue else { return [] }

        struct RawPico {
            let deviceID: String
            let name: String
            let roomName: String?
            let type: LutronPicoType
            let model: String
            let serial: String
            let groupIDs: [String]
        }

        var rawPicos: [RawPico] = []
        var groupToPicoIndex: [String: Int] = [:]

        for item in devices {
            guard let obj = item.objectValue,
                  let href = obj["href"]?.stringValue,
                  let deviceID = idFromHref(href),
                  let rawType = obj["DeviceType"]?.stringValue,
                  let picoType = LutronPicoType(rawValue: rawType)
            else { continue }

            let groupIDs: [String] = (obj["ButtonGroups"]?.arrayValue ?? []).compactMap { entry in
                entry.objectValue?["href"]?.stringValue.flatMap(idFromHref)
            }
            guard !groupIDs.isEmpty else { continue }

            let areaID = obj["AssociatedArea"]?.objectValue?["href"]?.stringValue.flatMap(idFromHref)
            let roomName = areaID.flatMap { areas[$0] }
            let fqnParts = obj["FullyQualifiedName"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let rawDeviceName = obj["Name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)

            let displayName: String
            if !fqnParts.isEmpty {
                displayName = fqnParts.joined(separator: " ")
            } else if let roomName, let rawDeviceName, !rawDeviceName.isEmpty {
                displayName = "\(roomName) \(rawDeviceName)"
            } else if let rawDeviceName, !rawDeviceName.isEmpty {
                displayName = rawDeviceName
            } else {
                displayName = "\(roomName ?? "Lutron") \(picoType.friendlyModelName)"
            }

            let model = obj["ModelNumber"]?.stringValue ?? picoType.friendlyModelName
            let serial: String
            if let s = obj["SerialNumber"]?.stringValue {
                serial = s
            } else if let i = obj["SerialNumber"]?.intValue {
                serial = String(i)
            } else {
                serial = "LUTRON-PICO-\(deviceID)"
            }

            let idx = rawPicos.count
            rawPicos.append(
                RawPico(
                    deviceID: deviceID,
                    name: displayName,
                    roomName: roomName,
                    type: picoType,
                    model: model,
                    serial: serial,
                    groupIDs: groupIDs
                )
            )
            for gid in groupIDs {
                groupToPicoIndex[gid] = idx
            }
        }

        var buttonsPerPico: [[(buttonID: String, groupID: String, num: Int, order: Int, label: String)]] =
            Array(repeating: [], count: rawPicos.count)

        for item in buttonsBody?["Buttons"]?.arrayValue ?? [] {
            guard let obj = item.objectValue,
                  let href = obj["href"]?.stringValue,
                  let buttonID = idFromHref(href),
                  let parentHref = obj["Parent"]?.objectValue?["href"]?.stringValue,
                  let groupID = idFromHref(parentHref),
                  let picoIdx = groupToPicoIndex[groupID],
                  let buttonNumber = obj["ButtonNumber"]?.intValue
            else { continue }

            let meta = rawPicos[picoIdx].type.buttonMetadata(forButtonNumber: buttonNumber)
            let customName = obj["Engraving"]?.objectValue?["Text"]?.stringValue?
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let finalLabel = (customName?.isEmpty == false ? customName! : meta.label)
            buttonsPerPico[picoIdx].append((buttonID, groupID, buttonNumber, meta.order, finalLabel))
        }

        var result: [LutronPicoDevice] = []
        for (idx, raw) in rawPicos.enumerated() {
            let sortedButtons = buttonsPerPico[idx]
                .sorted { lhs, rhs in
                    if lhs.order != rhs.order { return lhs.order < rhs.order }
                    return lhs.num < rhs.num
                }
                .enumerated()
                .map { offset, btn in
                    LutronPicoButton(
                        buttonID: btn.buttonID,
                        buttonGroupID: btn.groupID,
                        buttonNumber: btn.num,
                        serviceLabelIndex: offset + 1,
                        label: btn.label
                    )
                }

            guard !sortedButtons.isEmpty else { continue }
            result.append(
                LutronPicoDevice(
                    deviceID: raw.deviceID,
                    name: raw.name,
                    roomName: raw.roomName,
                    deviceType: raw.type,
                    modelNumber: raw.model,
                    serialNumber: raw.serial,
                    buttonGroupIDs: raw.groupIDs,
                    buttons: sortedButtons
                )
            )
        }

        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

// MARK: - HomeKit Single / Double / Long Press Gesture State Machine

public enum LutronButtonGesture: Int, Sendable, Equatable {
    /// HAP `ProgrammableSwitchEvent = 0`
    case singlePress = 0
    /// HAP `ProgrammableSwitchEvent = 1`
    case doublePress = 1
    /// HAP `ProgrammableSwitchEvent = 2`
    case longPress = 2

    public var label: String {
        switch self {
        case .singlePress: return "Single Press"
        case .doublePress: return "Double Press"
        case .longPress: return "Long Press"
        }
    }
}

/// Converts raw Lutron LEAP `Press` / `Release` button events into Apple HomeKit
/// `Single Press (0)`, `Double Press (1)`, and `Long Press (2)` events.
public actor LutronButtonGestureDetector {
    private struct ButtonState {
        var isPressed: Bool = false
        var longPressFired: Bool = false
        var awaitingSecondTap: Bool = false
        var longPressTask: Task<Void, Never>?
        var doublePressTask: Task<Void, Never>?
    }

    private var enableDoublePress: Bool
    private var doublePressWindow: Duration
    private var longPressThreshold: Duration
    private let onGesture: @Sendable (String, LutronButtonGesture) async -> Void
    private var states: [String: ButtonState] = [:]

    public init(
        enableDoublePress: Bool = true,
        doublePressWindow: Duration = .milliseconds(300),
        longPressThreshold: Duration = .milliseconds(500),
        onGesture: @escaping @Sendable (String, LutronButtonGesture) async -> Void
    ) {
        self.enableDoublePress = enableDoublePress
        self.doublePressWindow = doublePressWindow
        self.longPressThreshold = longPressThreshold
        self.onGesture = onGesture
    }

    public func updateTimings(
        enableDoublePress: Bool,
        doublePressWindow: Duration,
        longPressThreshold: Duration
    ) {
        self.enableDoublePress = enableDoublePress
        self.doublePressWindow = doublePressWindow
        self.longPressThreshold = longPressThreshold
    }

    public func handleEvent(buttonID: String, eventType: String) async {
        switch eventType {
        case "Press":
            await handlePress(buttonID: buttonID)
        case "Release":
            await handleRelease(buttonID: buttonID)
        case "LongHold":
            cancelTimers(for: buttonID)
            var st = states[buttonID] ?? ButtonState()
            st.longPressFired = true
            st.awaitingSecondTap = false
            states[buttonID] = st
            await onGesture(buttonID, .longPress)
        case "MultiTap":
            cancelTimers(for: buttonID)
            states[buttonID] = ButtonState()
            await onGesture(buttonID, .doublePress)
        default:
            break
        }
    }

    public func reset() {
        for key in states.keys {
            cancelTimers(for: key)
        }
        states.removeAll()
    }

    private func handlePress(buttonID: String) async {
        var st = states[buttonID] ?? ButtonState()

        // Second tap inside the double-press window -> emit Double Press immediately!
        if enableDoublePress && st.awaitingSecondTap {
            st.doublePressTask?.cancel()
            st.doublePressTask = nil
            st.longPressTask?.cancel()
            st.longPressTask = nil
            st.awaitingSecondTap = false
            st.isPressed = true
            st.longPressFired = true // suppress Release after Double Press
            states[buttonID] = st
            await onGesture(buttonID, .doublePress)
            return
        }

        st.isPressed = true
        st.longPressFired = false
        st.longPressTask?.cancel()

        let threshold = longPressThreshold
        st.longPressTask = Task { [weak self] in
            try? await Task.sleep(for: threshold)
            guard !Task.isCancelled, let self else { return }
            await self.fireLongPressIfStillHeld(buttonID: buttonID)
        }
        states[buttonID] = st
    }

    private func handleRelease(buttonID: String) async {
        var st = states[buttonID] ?? ButtonState()
        st.longPressTask?.cancel()
        st.longPressTask = nil

        let wasLongPress = st.longPressFired
        let wasPressed = st.isPressed
        st.isPressed = false
        st.longPressFired = false

        guard wasPressed, !wasLongPress else {
            states[buttonID] = st
            return
        }

        if !enableDoublePress {
            states[buttonID] = st
            await onGesture(buttonID, .singlePress)
            return
        }

        // Wait briefly for a potential second press before firing Single Press
        st.awaitingSecondTap = true
        st.doublePressTask?.cancel()
        let window = doublePressWindow
        st.doublePressTask = Task { [weak self] in
            try? await Task.sleep(for: window)
            guard !Task.isCancelled, let self else { return }
            await self.fireSinglePressAfterWindow(buttonID: buttonID)
        }
        states[buttonID] = st
    }

    private func fireLongPressIfStillHeld(buttonID: String) async {
        guard var st = states[buttonID], st.isPressed, !st.longPressFired else { return }
        st.longPressFired = true
        st.longPressTask = nil
        states[buttonID] = st
        await onGesture(buttonID, .longPress)
    }

    private func fireSinglePressAfterWindow(buttonID: String) async {
        guard var st = states[buttonID], st.awaitingSecondTap else { return }
        st.awaitingSecondTap = false
        st.doublePressTask = nil
        states[buttonID] = st
        await onGesture(buttonID, .singlePress)
    }

    private func cancelTimers(for buttonID: String) {
        states[buttonID]?.longPressTask?.cancel()
        states[buttonID]?.doublePressTask?.cancel()
        states[buttonID]?.longPressTask = nil
        states[buttonID]?.doublePressTask = nil
    }
}
