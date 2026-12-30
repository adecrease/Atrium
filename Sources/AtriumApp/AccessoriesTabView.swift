import AppKit
import AtriumCore
import AtriumSDK
import SwiftUI

struct AccessoriesTab: View {
    @Bindable var viewModel: AtriumViewModel

    @State private var searchText = ""
    @State private var selectedPluginID: String = "All"
    @State private var groupByPlugin = true

    private var pluginOptions: [(id: String, name: String)] {
        let idsWithAccessories = Set(viewModel.snapshot.accessories.map(\.pluginID))
        var options: [(id: String, name: String)] = [("All", "All Plugins")]
        for plugin in viewModel.snapshot.plugins where idsWithAccessories.contains(plugin.id) {
            options.append((plugin.id, plugin.manifest.name))
        }
        for extraID in idsWithAccessories.sorted() where !options.contains(where: { $0.id == extraID }) {
            options.append((extraID, extraID))
        }
        return options
    }

    private var filteredAccessories: [ExposedAccessorySnapshot] {
        viewModel.snapshot.accessories.filter { acc in
            let matchesPlugin = selectedPluginID == "All" || acc.pluginID == selectedPluginID
            guard matchesPlugin else { return false }
            guard !searchText.isEmpty else { return true }
            if acc.name.localizedCaseInsensitiveContains(searchText)
                || acc.manufacturer.localizedCaseInsensitiveContains(searchText)
                || acc.model.localizedCaseInsensitiveContains(searchText)
                || acc.bridgeName.localizedCaseInsensitiveContains(searchText)
            {
                return true
            }
            return acc.services.contains { svc in
                svc.displayName.localizedCaseInsensitiveContains(searchText)
            }
        }
    }

    private var groupedAccessories: [(pluginID: String, pluginName: String, accessories: [ExposedAccessorySnapshot])] {
        let grouped = Dictionary(grouping: filteredAccessories, by: \.pluginID)
        let nameByID = Dictionary(uniqueKeysWithValues: viewModel.snapshot.plugins.map { ($0.id, $0.manifest.name) })
        return grouped.keys.sorted { lhs, rhs in
            let lName = nameByID[lhs] ?? lhs
            let rName = nameByID[rhs] ?? rhs
            return lName.localizedCaseInsensitiveCompare(rName) == .orderedAscending
        }.map { id in
            (id, nameByID[id] ?? id, grouped[id] ?? [])
        }
    }

    var body: some View {
        if viewModel.snapshot.accessories.isEmpty {
            ContentUnavailableView(
                "No Accessories Exposed Yet",
                systemImage: "homekit",
                description: Text("Configure and enable a plugin to expose accessories to Apple Home.")
            )
        } else {
            VStack(spacing: 0) {
                // Filter & Search Toolbar
                HStack(spacing: 10) {
                    TextField("Search accessories, models, bridges…", text: $searchText)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 260)

                    Picker("Plugin", selection: $selectedPluginID) {
                        ForEach(pluginOptions, id: \.id) { opt in
                            Text(opt.name).tag(opt.id)
                        }
                    }
                    .frame(width: 190)

                    Toggle("Group", isOn: $groupByPlugin)
                        .toggleStyle(.checkbox)

                    Spacer()

                    Picker(
                        "Units",
                        selection: Binding(
                            get: { viewModel.snapshot.temperatureUnit },
                            set: { viewModel.setTemperatureUnit($0) }
                        )
                    ) {
                        Text("°F").tag(TemperatureDisplayUnit.fahrenheit)
                        Text("°C").tag(TemperatureDisplayUnit.celsius)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 78)

                    Text("\(filteredAccessories.count)/\(viewModel.snapshot.accessories.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)

                Divider()

                if filteredAccessories.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            if groupByPlugin && selectedPluginID == "All" {
                                ForEach(groupedAccessories, id: \.pluginID) { group in
                                    VStack(alignment: .leading, spacing: 10) {
                                        HStack {
                                            Text(group.pluginName)
                                                .font(.headline)
                                            Text("\(group.accessories.count)")
                                                .font(.caption2.monospacedDigit())
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(.quaternary)
                                                .clipShape(Capsule())
                                            Spacer()
                                        }
                                        accessoryGridOrList(group.accessories)
                                    }
                                }
                            } else {
                                accessoryGridOrList(filteredAccessories)
                            }
                        }
                        .padding(20)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func accessoryGridOrList(_ items: [ExposedAccessorySnapshot]) -> some View {
        let cameras = items.filter(\.isCamera)
        let nonCameras = items.filter { !$0.isCamera }

        if !cameras.isEmpty {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 270, maximum: 360), spacing: 12)], spacing: 12) {
                ForEach(cameras) { cam in
                    CameraAccessoryCard(viewModel: viewModel, accessory: cam)
                }
            }
        }

        if !nonCameras.isEmpty {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(nonCameras) { acc in
                    StandardAccessoryCard(
                        viewModel: viewModel,
                        accessory: acc,
                        tempUnit: viewModel.snapshot.temperatureUnit
                    )
                }
            }
        }
    }
}

// MARK: - Camera Card with Live Snapshot Thumbnail

private struct CameraAccessoryCard: View {
    @Bindable var viewModel: AtriumViewModel
    let accessory: ExposedAccessorySnapshot

    @State private var snapshotImage: NSImage?
    @State private var isLoading = false
    @State private var lastUpdated: Date?

    private var motionActive: Bool {
        for svc in accessory.services {
            for ch in svc.characteristics where ch.kind == .motionDetected {
                if case .bool(let b) = ch.value { return b }
            }
        }
        return false
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .topTrailing) {
                    Group {
                        if let snapshotImage {
                            Image(nsImage: snapshotImage)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        } else {
                            ZStack {
                                Color.black.opacity(0.18)
                                if isLoading {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    VStack(spacing: 4) {
                                        Image(systemName: accessory.category == .videoDoorbell ? "bell.and.waves.left.and.right" : "video")
                                            .font(.title2)
                                            .foregroundStyle(.secondary)
                                        Text("No preview")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    .frame(height: 150)
                    .frame(maxWidth: .infinity)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                    HStack(spacing: 6) {
                        if motionActive {
                            Text("Motion")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orange)
                                .foregroundStyle(.white)
                                .clipShape(Capsule())
                        }
                        Button {
                            Task { await loadSnapshot() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption2.weight(.semibold))
                                .padding(5)
                                .background(.ultraThinMaterial)
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help("Refresh Camera Snapshot")
                    }
                    .padding(6)
                }

                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(accessory.name)
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                        Text("\(accessory.model) • \(motionActive ? "Motion Detected" : "Clear")")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    if let lastUpdated {
                        Text(lastUpdated, style: .time)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .padding(4)
        }
        .task(id: accessory.bridgeID) {
            await loadSnapshot()
        }
    }

    private func loadSnapshot() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        if let img = await viewModel.fetchCameraSnapshot(bridgeID: accessory.bridgeID, maxPixelSize: 640) {
            snapshotImage = img
            lastUpdated = Date()
        }
    }
}

// MARK: - Standard Accessory Card with Human-Friendly Controls

private struct StandardAccessoryCard: View {
    @Bindable var viewModel: AtriumViewModel
    let accessory: ExposedAccessorySnapshot
    let tempUnit: TemperatureDisplayUnit

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: Self.iconForCategory(accessory.category))
                        .foregroundStyle(.orange)
                        .frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(accessory.name)
                            .font(.headline)
                        Text("\(accessory.manufacturer) • \(accessory.model) • via \(accessory.bridgeName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                let visibleServices = accessory.services.filter { svc in
                    svc.kind != .serviceLabel
                }

                if visibleServices.allSatisfy({ $0.kind == .statelessProgrammableSwitch }) && !visibleServices.isEmpty {
                    // Compact button strip for multi-button remotes like Lutron Picos
                    HStack(spacing: 6) {
                        Text("Buttons:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(visibleServices) { svc in
                                    Text(svc.displayName)
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(.quaternary)
                                        .clipShape(Capsule())
                                }
                            }
                        }
                    }
                } else {
                    ForEach(visibleServices) { svc in
                        let visibleChars = svc.characteristics.filter { ch in
                            !Self.isInternalMetadata(ch.kind)
                        }
                        if !visibleChars.isEmpty {
                            VStack(alignment: .leading, spacing: 5) {
                                if visibleServices.count > 1 {
                                    Text(svc.displayName)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.top, 2)
                                }
                                ForEach(visibleChars) { ch in
                                    CharacteristicControlRow(
                                        viewModel: viewModel,
                                        accessory: accessory,
                                        service: svc,
                                        characteristic: ch,
                                        tempUnit: tempUnit
                                    )
                                }
                            }
                        }
                    }
                }
            }
            .padding(6)
        }
    }

    private static func isInternalMetadata(_ kind: CharacteristicKind) -> Bool {
        switch kind {
        case .name, .serviceLabelIndex, .serviceLabelNamespace, .temperatureDisplayUnits:
            return true
        default:
            return false
        }
    }

    private static func iconForCategory(_ category: AccessoryCategory) -> String {
        switch category {
        case .thermostat: return "thermometer.medium"
        case .securitySystem: return "lock.shield"
        case .airPurifier, .fan: return "fan.fill"
        case .heater: return "flame.fill"
        case .programmableSwitch: return "button.programmable"
        case .sensor: return "sensor.tag.radiowaves.forward"
        case .lightbulb: return "lightbulb.fill"
        case .switch, .outlet: return "power"
        case .doorLock: return "lock.fill"
        case .garageDoorOpener: return "door.garage.closed"
        case .ipCamera: return "video.fill"
        case .videoDoorbell: return "bell.and.waves.left.and.right"
        default: return "homekit"
        }
    }
}

private struct CharacteristicControlRow: View {
    @Bindable var viewModel: AtriumViewModel
    let accessory: ExposedAccessorySnapshot
    let service: ExposedAccessorySnapshot.ServiceState
    let characteristic: ExposedAccessorySnapshot.CharacteristicState
    let tempUnit: TemperatureDisplayUnit

    var body: some View {
        HStack(spacing: 10) {
            Text(CharacteristicDisplayFormatter.label(for: characteristic.kind))
                .font(.caption)
                .foregroundStyle(.secondary)

            Spacer()

            controlView
        }
    }

    @ViewBuilder
    private var controlView: some View {
        if characteristic.isWritable {
            switch characteristic.kind {
            case .on:
                if case .bool(let isOn) = characteristic.value {
                    Toggle("", isOn: Binding(
                        get: { isOn },
                        set: { write(.bool($0)) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                } else {
                    readOnlyValue
                }

            case .active, .swingMode:
                let intVal = characteristic.value.asInt ?? 0
                Toggle("", isOn: Binding(
                    get: { intVal != 0 },
                    set: { write(.int($0 ? 1 : 0)) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)

            case .securitySystemTargetState:
                enumPicker(options: [
                    (0, "Stay Arm"),
                    (1, "Away Arm"),
                    (2, "Night Arm"),
                    (3, "Disarmed"),
                ])

            case .targetHeatingCoolingState:
                enumPicker(options: [
                    (0, "Off"),
                    (1, "Heat"),
                    (2, "Cool"),
                    (3, "Auto"),
                ])

            case .targetAirPurifierState:
                let current = characteristic.value.asInt ?? 0
                Picker("", selection: Binding(
                    get: { current },
                    set: { write(.int($0)) }
                )) {
                    Text("Manual").tag(0)
                    Text("Auto").tag(1)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 124)
                .controlSize(.small)

            case .targetHeaterCoolerState:
                enumPicker(options: [
                    (0, "Auto"),
                    (1, "Heat"),
                    (2, "Cool"),
                ])

            case .targetTemperature, .heatingThresholdTemperature, .coolingThresholdTemperature:
                if let currentC = characteristic.value.asDouble {
                    TemperatureStepperControl(
                        celsius: currentC,
                        minC: characteristic.minValue ?? 10.0,
                        maxC: characteristic.maxValue ?? 32.0,
                        unit: tempUnit
                    ) { newC in
                        write(.double(newC))
                    }
                } else {
                    readOnlyValue
                }

            case .rotationSpeed, .brightness, .targetPosition:
                if let currentPct = characteristic.value.asDouble {
                    PercentageSliderControl(
                        value: currentPct,
                        minVal: characteristic.minValue ?? 0,
                        maxVal: characteristic.maxValue ?? 100
                    ) { newVal in
                        write(.double(newVal))
                    }
                } else {
                    readOnlyValue
                }

            default:
                if case .bool(let isOn) = characteristic.value {
                    Toggle("", isOn: Binding(
                        get: { isOn },
                        set: { write(.bool($0)) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                } else {
                    readOnlyValue
                }
            }
        } else {
            readOnlyValue
        }
    }

    private func enumPicker(options: [(Int, String)]) -> some View {
        let allowed: [(Int, String)]
        if let valid = characteristic.validValues, !valid.isEmpty {
            let filtered = options.filter { valid.contains($0.0) }
            allowed = filtered.isEmpty ? options : filtered
        } else {
            allowed = options
        }
        let current = characteristic.value.asInt ?? (allowed.first?.0 ?? 0)
        return Picker("", selection: Binding(
            get: { current },
            set: { write(.int($0)) }
        )) {
            ForEach(allowed, id: \.0) { code, label in
                Text(label).tag(code)
            }
        }
        .labelsHidden()
        .frame(width: 120)
        .controlSize(.small)
    }

    private var readOnlyValue: some View {
        Text(CharacteristicDisplayFormatter.format(
            kind: characteristic.kind,
            value: characteristic.value,
            tempUnit: tempUnit
        ))
        .font(.caption.monospacedDigit())
        .foregroundStyle(CharacteristicDisplayFormatter.tint(kind: characteristic.kind, value: characteristic.value))
    }

    private func write(_ value: CharacteristicValue) {
        viewModel.writeCharacteristic(
            pluginID: accessory.pluginID,
            accessoryID: accessory.accessoryID,
            serviceID: service.id,
            characteristic: characteristic.kind,
            value: value
        )
    }
}

private struct TemperatureStepperControl: View {
    let celsius: Double
    let minC: Double
    let maxC: Double
    let unit: TemperatureDisplayUnit
    let onCommit: (Double) -> Void

    private var stepC: Double {
        unit == .fahrenheit ? (5.0 / 9.0) : 0.5
    }

    var body: some View {
        HStack(spacing: 6) {
            Button {
                let next = max(minC, ((celsius - stepC) * 10).rounded() / 10)
                onCommit(next)
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.plain)
            .disabled(celsius <= minC + 0.05)

            Text(unit.format(celsius: celsius, decimals: unit == .fahrenheit ? 0 : 1))
                .font(.caption.weight(.medium).monospacedDigit())
                .frame(minWidth: 44, alignment: .center)

            Button {
                let next = min(maxC, ((celsius + stepC) * 10).rounded() / 10)
                onCommit(next)
            } label: {
                Image(systemName: "plus.circle")
            }
            .buttonStyle(.plain)
            .disabled(celsius >= maxC - 0.05)
        }
    }
}

private struct PercentageSliderControl: View {
    let value: Double
    let minVal: Double
    let maxVal: Double
    let onCommit: (Double) -> Void

    @State private var draft: Double?

    var body: some View {
        HStack(spacing: 8) {
            Slider(
                value: Binding(
                    get: { draft ?? value },
                    set: { draft = $0 }
                ),
                in: minVal...max(minVal + 1, maxVal),
                onEditingChanged: { editing in
                    if !editing, let committed = draft {
                        onCommit(committed.rounded())
                        draft = nil
                    }
                }
            )
            .frame(width: 110)
            .controlSize(.small)

            Text("\(Int((draft ?? value).rounded()))%")
                .font(.caption.monospacedDigit())
                .frame(width: 34, alignment: .trailing)
        }
    }
}

// MARK: - Human-Friendly Characteristic Formatting

enum CharacteristicDisplayFormatter {
    static func label(for kind: CharacteristicKind) -> String {
        switch kind {
        case .on: return "Power"
        case .active: return "Active"
        case .brightness: return "Brightness"
        case .hue: return "Hue"
        case .saturation: return "Saturation"
        case .colorTemperature: return "Color Temp"
        case .outletInUse: return "In Use"
        case .motionDetected: return "Motion"
        case .contactSensorState: return "Contact"
        case .occupancyDetected: return "Occupancy"
        case .currentTemperature: return "Current Temp"
        case .targetTemperature: return "Target Temp"
        case .currentRelativeHumidity: return "Humidity"
        case .currentAmbientLightLevel: return "Ambient Light"
        case .leakDetected: return "Leak"
        case .smokeDetected: return "Smoke"
        case .carbonMonoxideDetected: return "Carbon Monoxide"
        case .lockCurrentState: return "Lock State"
        case .lockTargetState: return "Target Lock"
        case .currentDoorState: return "Door State"
        case .targetDoorState: return "Target Door"
        case .obstructionDetected: return "Obstruction"
        case .currentPosition: return "Position"
        case .targetPosition: return "Target Position"
        case .positionState: return "Movement"
        case .currentHeatingCoolingState: return "Current HVAC"
        case .targetHeatingCoolingState: return "Target Mode"
        case .coolingThresholdTemperature: return "Cool Threshold"
        case .heatingThresholdTemperature: return "Heat Threshold"
        case .rotationSpeed: return "Fan Speed"
        case .rotationDirection: return "Direction"
        case .swingMode: return "Oscillation"
        case .currentAirPurifierState: return "Purifier State"
        case .targetAirPurifierState: return "Purifier Mode"
        case .currentHeaterCoolerState: return "Heater State"
        case .targetHeaterCoolerState: return "Heater Mode"
        case .filterLifeLevel: return "Filter Life"
        case .filterChangeIndication: return "Filter Status"
        case .airQuality: return "Air Quality"
        case .pm25Density: return "PM2.5"
        case .pm10Density: return "PM10"
        case .nitrogenDioxideDensity: return "NO₂"
        case .vocDensity: return "VOC"
        case .batteryLevel: return "Battery"
        case .chargingState: return "Charging"
        case .statusLowBattery: return "Low Battery"
        case .statusActive: return "Online"
        case .statusFault: return "Fault"
        case .statusTampered: return "Tampered"
        case .securitySystemCurrentState: return "Security State"
        case .securitySystemTargetState: return "Target State"
        case .programmableSwitchEvent: return "Button Event"
        default: return kind.canonicalName
        }
    }

    static func format(
        kind: CharacteristicKind,
        value: CharacteristicValue,
        tempUnit: TemperatureDisplayUnit
    ) -> String {
        switch kind {
        case .currentTemperature, .targetTemperature, .heatingThresholdTemperature, .coolingThresholdTemperature:
            if let c = value.asDouble {
                return tempUnit.format(celsius: c, decimals: 1)
            }

        case .currentRelativeHumidity, .filterLifeLevel, .batteryLevel, .rotationSpeed, .brightness, .currentPosition, .targetPosition:
            if let n = value.asDouble {
                return String(format: "%.0f%%", n)
            }

        case .pm25Density, .pm10Density, .nitrogenDioxideDensity, .vocDensity:
            if let n = value.asDouble {
                return String(format: "%.0f µg/m³", n)
            }

        case .currentAmbientLightLevel:
            if let n = value.asDouble {
                return String(format: "%.0f lux", n)
            }

        case .securitySystemCurrentState, .securitySystemTargetState:
            switch value.asInt {
            case 0: return "Stay Arm"
            case 1: return "Away Arm"
            case 2: return "Night Arm"
            case 3: return "Disarmed"
            case 4: return "Alarm Triggered"
            default: break
            }

        case .currentHeatingCoolingState, .targetHeatingCoolingState:
            switch value.asInt {
            case 0: return "Off"
            case 1: return "Heat"
            case 2: return "Cool"
            case 3: return "Auto"
            default: break
            }

        case .currentAirPurifierState:
            switch value.asInt {
            case 0: return "Inactive"
            case 1: return "Idle"
            case 2: return "Purifying"
            default: break
            }

        case .targetAirPurifierState:
            switch value.asInt {
            case 0: return "Manual"
            case 1: return "Auto"
            default: break
            }

        case .currentHeaterCoolerState:
            switch value.asInt {
            case 0: return "Inactive"
            case 1: return "Idle"
            case 2: return "Heating"
            case 3: return "Cooling"
            default: break
            }

        case .targetHeaterCoolerState:
            switch value.asInt {
            case 0: return "Auto"
            case 1: return "Heat"
            case 2: return "Cool"
            default: break
            }

        case .airQuality:
            switch value.asInt {
            case 0: return "Unknown"
            case 1: return "Excellent"
            case 2: return "Good"
            case 3: return "Fair"
            case 4: return "Inferior"
            case 5: return "Poor"
            default: break
            }

        case .contactSensorState:
            switch value.asInt {
            case 0: return "Closed"
            case 1: return "Open"
            default: break
            }

        case .motionDetected:
            if case .bool(let b) = value { return b ? "Detected" : "Clear" }

        case .occupancyDetected, .leakDetected, .smokeDetected, .carbonMonoxideDetected:
            if let i = value.asInt { return i == 0 ? "Clear" : "Detected" }

        case .filterChangeIndication:
            if let i = value.asInt { return i == 0 ? "OK" : "Change Filter" }

        case .statusLowBattery:
            if let i = value.asInt { return i == 0 ? "Normal" : "Low" }

        case .statusFault:
            if let i = value.asInt { return i == 0 ? "None" : "Fault" }

        case .statusTampered:
            if let i = value.asInt { return i == 0 ? "OK" : "Tampered" }

        case .active:
            if let i = value.asInt { return i == 0 ? "Off" : "On" }

        case .swingMode:
            if let i = value.asInt { return i == 0 ? "Off" : "Oscillating" }

        case .programmableSwitchEvent:
            switch value.asInt {
            case 0: return "Single Press"
            case 1: return "Double Press"
            case 2: return "Long Press"
            default: return "Ready"
            }

        default:
            break
        }

        if case .bool(let b) = value {
            return b ? "On" : "Off"
        }
        return value.displayString
    }

    static func tint(kind: CharacteristicKind, value: CharacteristicValue) -> Color {
        switch kind {
        case .securitySystemCurrentState:
            if value.asInt == 4 { return .red }
            if value.asInt == 3 { return .green }
            return .orange
        case .contactSensorState:
            return value.asInt == 1 ? .orange : .primary
        case .motionDetected:
            if case .bool(true) = value { return .orange }
            return .primary
        case .leakDetected, .smokeDetected, .carbonMonoxideDetected, .statusFault, .statusTampered, .filterChangeIndication:
            return (value.asInt ?? 0) != 0 ? .red : .primary
        case .airQuality:
            switch value.asInt {
            case 1, 2: return .green
            case 3: return .orange
            case 4, 5: return .red
            default: return .primary
            }
        default:
            return .primary
        }
    }
}

private extension CharacteristicValue {
    var asInt: Int? {
        switch self {
        case .int(let i): return i
        case .double(let d): return Int(d.rounded())
        case .bool(let b): return b ? 1 : 0
        default: return nil
        }
    }

    var asDouble: Double? {
        switch self {
        case .double(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }
}
