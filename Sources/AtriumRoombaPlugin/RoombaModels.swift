import AtriumSDK
import Foundation

// MARK: - iRobot Roomba Local LAN Models & Matter RVC Mapping

public struct RoombaDiscoveredDevice: Sendable, Equatable {
    public let ip: String
    public let blid: String
    public let robotName: String
    public let sku: String
    public let firmware: String
    public let mac: String

    public init(ip: String, blid: String, robotName: String, sku: String, firmware: String, mac: String) {
        self.ip = ip
        self.blid = blid
        self.robotName = robotName
        self.sku = sku
        self.firmware = firmware
        self.mac = mac
    }

    public static func parseDiscoveryJSON(_ data: Data) -> RoombaDiscoveredDevice? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ip = obj["ip"] as? String
        else { return nil }

        let robotID = (obj["robotid"] as? String)
            ?? (obj["hostname"] as? String)?.split(separator: "-").last.map(String.init)
            ?? ""
        guard !robotID.isEmpty else { return nil }

        return RoombaDiscoveredDevice(
            ip: ip,
            blid: robotID,
            robotName: (obj["robotname"] as? String) ?? "Roomba",
            sku: (obj["sku"] as? String) ?? "Roomba",
            firmware: (obj["sw"] as? String) ?? "1.0.0",
            mac: (obj["mac"] as? String) ?? ""
        )
    }
}

/// Configured Roomba smart-map region mapped to a Matter `ServiceArea` (`0x0150`) area ID.
public struct RoombaRoomRegion: Sendable, Codable, Equatable, Hashable {
    public let regionID: String
    public let areaID: UInt32
    public let name: String
    public let areaTypeTag: UInt8?

    public init(regionID: String, areaID: UInt32, name: String, areaTypeTag: UInt8? = nil) {
        self.regionID = regionID
        self.areaID = areaID
        self.name = name
        self.areaTypeTag = areaTypeTag ?? Self.inferAreaTypeTag(from: name)
    }

    public func toMatterArea() -> MatterRVCAreaDescriptor {
        MatterRVCAreaDescriptor(id: areaID, name: name, areaTypeTag: areaTypeTag)
    }

    /// Parses comma-separated room definitions such as `"3:Kitchen, 5:Living Room, 6:Dining Room"`.
    /// Entries without a `:Name` label (e.g. `"3, 5, 6"`) default to `"Room 3"`, `"Room 5"`, etc.
    public static func parseRoomsString(_ raw: String) -> [RoombaRoomRegion] {
        let parts = raw
            .split(whereSeparator: { $0 == "," || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var result: [RoombaRoomRegion] = []
        var nextAutoID: UInt32 = 100

        for part in parts {
            let pieces = part.split(separator: ":", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let rid = pieces[0]
            guard !rid.isEmpty else { continue }
            let name = pieces.count > 1 && !pieces[1].isEmpty ? pieces[1] : "Room \(rid)"
            let areaID: UInt32
            if let numeric = UInt32(rid) {
                areaID = numeric
            } else {
                areaID = nextAutoID
                nextAutoID += 1
            }
            result.append(RoombaRoomRegion(regionID: rid, areaID: areaID, name: name))
        }
        return result
    }

    /// Maps common room names to Matter 1.4 `AreaNamespaceTag` values for Siri room matching.
    public static func inferAreaTypeTag(from name: String) -> UInt8? {
        let lower = name.lowercased()
        if lower.contains("kitchen") { return 48 }
        if lower.contains("living") { return 51 }
        if lower.contains("dining") { return 20 }
        if lower.contains("bedroom") || lower.contains("master") { return 7 }
        if lower.contains("office") || lower.contains("study") { return 56 }
        if lower.contains("hall") { return 37 }
        if lower.contains("bath") || lower.contains("powder") { return 6 }
        if lower.contains("entry") || lower.contains("foyer") { return 23 }
        if lower.contains("laundry") { return 49 }
        if lower.contains("mud") { return 54 }
        if lower.contains("family") || lower.contains("den") { return 26 }
        if lower.contains("basement") { return 5 }
        if lower.contains("play") { return 59 }
        if lower.contains("closet") { return 16 }
        if lower.contains("garage") { return 31 }
        return nil
    }
}

/// Live telemetry parsed from Roomba's local MQTT `state.reported` JSON payloads.
public struct RoombaLiveState: Sendable, Equatable {
    public var isConnected: Bool = false
    public var phase: String = "charge"
    public var cycle: String = "none"
    public var errorCode: Int = 0
    public var notReadyCode: Int = 0
    public var batteryPercent: UInt8 = 100
    public var binFull: Bool = false
    public var binPresent: Bool = true
    public var activePmapID: String?
    public var activeUserPmapvID: String?
    public var activeRegionIDs: [String] = []
    public var softwareVersion: String?
    public var lastUpdated: Date?

    public init() {}

    /// Merges a Roomba MQTT `delta` / `wifistat` JSON payload (`{"state":{"reported":{...}}}`).
    public mutating func applyMQTTJSON(_ data: Data) -> Bool {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let state = root["state"] as? [String: Any],
              let reported = state["reported"] as? [String: Any]
        else { return false }

        var changed = false

        if let bat = reported["batPct"] as? Int {
            let clamped = UInt8(max(0, min(100, bat)))
            if batteryPercent != clamped { batteryPercent = clamped; changed = true }
        }

        if let bin = reported["bin"] as? [String: Any] {
            if let full = bin["full"] as? Bool, binFull != full {
                binFull = full; changed = true
            }
            if let present = bin["present"] as? Bool, binPresent != present {
                binPresent = present; changed = true
            }
        }

        if let sw = reported["softwareVer"] as? String, !sw.isEmpty, softwareVersion != sw {
            softwareVersion = sw; changed = true
        }

        if let mission = reported["cleanMissionStatus"] as? [String: Any] {
            if let p = mission["phase"] as? String, phase != p {
                phase = p; changed = true
            }
            if let c = mission["cycle"] as? String, cycle != c {
                cycle = c; changed = true
            }
            if let err = mission["error"] as? Int, errorCode != err {
                errorCode = err; changed = true
            }
            if let nr = mission["notReady"] as? Int, notReadyCode != nr {
                notReadyCode = nr; changed = true
            }
        }

        if let lastCmd = reported["lastCommand"] as? [String: Any] {
            if let pid = lastCmd["pmap_id"] as? String, !pid.isEmpty {
                activePmapID = pid
            }
            if let vid = lastCmd["user_pmapv_id"] as? String, !vid.isEmpty {
                activeUserPmapvID = vid
            }
            if let regs = lastCmd["regions"] as? [[String: Any]] {
                let ids = regs.compactMap { $0["region_id"] as? String }
                if ids != activeRegionIDs { activeRegionIDs = ids; changed = true }
            }
        }

        // Also extract pmap_id / user_pmapv_id from reported `pmaps` array if available
        if activePmapID == nil, let pmaps = reported["pmaps"] as? [[String: String]], let first = pmaps.first {
            if let (k, v) = first.first {
                activePmapID = k
                activeUserPmapvID = v
            }
        }

        lastUpdated = Date()
        return changed
    }

    /// Maps Roomba telemetry to a Matter 1.4 Robotic Vacuum Cleaner state snapshot.
    public func toMatterRVCState(
        rooms: [RoombaRoomRegion],
        selectedAreaIDs: [UInt32],
        cleanMode: String
    ) -> MatterRVCStateSnapshot {
        let opState: String
        let runMode: String
        var isCharging = false

        switch phase {
        case "run":
            opState = "running"
            runMode = "cleaning"
        case "hmUsrDock", "hmMidMsn", "hmPostMsn":
            opState = "seekingCharger"
            runMode = "idle"
        case "charge", "evac":
            isCharging = batteryPercent < 100
            opState = batteryPercent < 100 ? "charging" : "docked"
            runMode = "idle"
        case "stuck":
            opState = "error"
            runMode = "idle"
        case "stop":
            if errorCode != 0 {
                opState = "error"
                runMode = "idle"
            } else if cycle != "none" && !cycle.isEmpty {
                opState = "paused"
                runMode = "cleaning"
            } else {
                opState = "stopped"
                runMode = "idle"
            }
        default:
            opState = "docked"
            runMode = "idle"
        }

        var opError = "noError"
        var errDetail = ""
        if !binPresent {
            opError = "dustBinMissing"
            errDetail = "Dust bin is missing"
        } else if binFull {
            opError = "dustBinFull"
            errDetail = "Dust bin is full"
        } else if phase == "stuck" || errorCode != 0 {
            opError = "stuck"
            errDetail = errorCode != 0 ? "Roomba error \(errorCode)" : "Roomba is stuck"
        }

        return MatterRVCStateSnapshot(
            runMode: runMode,
            cleanMode: cleanMode,
            operationalState: opState,
            operationalError: opError,
            operationalErrorDetails: errDetail,
            batteryPercent: batteryPercent,
            isCharging: isCharging,
            supportedAreas: rooms.map { $0.toMatterArea() },
            selectedAreaIDs: selectedAreaIDs,
            currentAreaID: nil
        )
    }

    public var humanPhaseLabel: String {
        if !isConnected { return "Connecting…" }
        if !binPresent { return "Bin Missing" }
        if binFull { return "Bin Full" }
        switch phase {
        case "run": return "Cleaning"
        case "charge": return batteryPercent >= 100 ? "Docked (100%)" : "Charging (\(batteryPercent)%)"
        case "evac": return "Emptying Bin"
        case "hmUsrDock", "hmMidMsn", "hmPostMsn": return "Returning to Dock"
        case "stuck": return "Stuck"
        case "stop": return errorCode != 0 ? "Error \(errorCode)" : (cycle != "none" ? "Paused" : "Stopped")
        default: return phase.capitalized
        }
    }
}
