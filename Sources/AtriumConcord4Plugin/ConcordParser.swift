import Foundation

public struct ConcordZoneStateBreakdown: Sendable, Equatable {
    public let raw: UInt8
    public let tripped: Bool
    public let faulted: Bool
    public let alarm: Bool
    public let trouble: Bool
    public let bypassed: Bool

    public init(mask: UInt8) {
        let flags = ConcordZoneStateFlags(rawValue: mask)
        self.raw = mask
        self.tripped = flags.contains(.tripped)
        self.faulted = flags.contains(.faulted)
        self.alarm = flags.contains(.alarm)
        self.trouble = flags.contains(.trouble)
        self.bypassed = flags.contains(.bypassed)
    }
}

public struct ConcordFeatureStateBreakdown: Sendable, Equatable {
    public let raw: UInt8
    public let chime: Bool
    public let energySaver: Bool
    public let noDelay: Bool
    public let latchkey: Bool
    public let silentArming: Bool
    public let quickArm: Bool

    public init(mask: UInt8) {
        let flags = ConcordFeatureStateFlags(rawValue: mask)
        self.raw = mask
        self.chime = flags.contains(.chime)
        self.energySaver = flags.contains(.energySaver)
        self.noDelay = flags.contains(.noDelay)
        self.latchkey = flags.contains(.latchkey)
        self.silentArming = flags.contains(.silentArming)
        self.quickArm = flags.contains(.quickArm)
    }
}

/// Typed Concord 4 panel message decoded from a validated binary frame `[LI, CMD, ...DATA, CS]`.
public enum ConcordParsedMessage: Sendable, Equatable {
    case automationEventLost
    case equipmentListComplete
    case clearAutomationImage
    case zoneData(
        partitionNumber: Int,
        areaNumber: Int,
        groupNumber: Int,
        zoneNumber: Int,
        zoneType: ConcordZoneType,
        state: ConcordZoneStateBreakdown,
        zoneName: String
    )
    case partitionData(
        partitionNumber: Int,
        areaNumber: Int,
        armingLevel: ConcordArmingLevel,
        partitionName: String
    )
    case zoneStatus(
        partitionNumber: Int,
        areaNumber: Int,
        zoneNumber: Int,
        state: ConcordZoneStateBreakdown
    )
    case armingLevel(
        partitionNumber: Int,
        areaNumber: Int,
        userNumber: Int,
        armingLevel: ConcordArmingLevel
    )
    case alarmTrouble(
        partitionNumber: Int,
        areaNumber: Int,
        sourceType: Int,
        sourceNumber: Int,
        generalType: ConcordAlarmGeneralType?,
        specificType: Int,
        eventSpecificData: Int
    )
    case entryExitDelay(
        partitionNumber: Int,
        areaNumber: Int,
        delayFlags: UInt8,
        isExitDelay: Bool,
        isEndDelay: Bool,
        delaySeconds: Int
    )
    case touchpadDisplay(
        partitionNumber: Int,
        areaNumber: Int,
        messageType: Int,
        displayText: String
    )
    case featureState(
        partitionNumber: Int,
        areaNumber: Int,
        features: ConcordFeatureStateBreakdown
    )
    case unknown(commandID: UInt8, subcommandID: UInt8?, bytes: [UInt8])
}

public enum ConcordParser {
    /// Parses a validated binary Concord frame `[LI, CMD, ...DATA, CS]` into a typed `ConcordParsedMessage`.
    public static func parseFrame(_ bytes: [UInt8]) -> ConcordParsedMessage {
        guard bytes.count >= 3 else {
            return .unknown(commandID: bytes.count > 1 ? bytes[1] : 0, subcommandID: nil, bytes: bytes)
        }

        let cmdRaw = bytes[1]
        guard let cmd = ConcordCommand(rawValue: cmdRaw) else {
            return .unknown(commandID: cmdRaw, subcommandID: nil, bytes: bytes)
        }

        switch cmd {
        case .equipmentListRequest:
            return .automationEventLost

        case .equipmentListComplete:
            return .equipmentListComplete

        case .clearAutomationImage:
            return .clearAutomationImage

        case .zoneData:
            guard bytes.count >= 10 else { break }
            let partitionNumber = Int(bytes[2])
            let areaNumber = Int(bytes[3])
            let groupNumber = Int(bytes[4])
            let zoneNumber = (Int(bytes[5]) << 8) | Int(bytes[6])
            let zoneType = ConcordZoneType(rawValue: bytes[7]) ?? .hardwired
            let state = ConcordZoneStateBreakdown(mask: bytes[8])
            let tokenSlice = bytes[9..<(bytes.count - 1)]
            let decodedName = ConcordTextDecoder.decode(tokenSlice, titleCase: true)
            return .zoneData(
                partitionNumber: partitionNumber,
                areaNumber: areaNumber,
                groupNumber: groupNumber,
                zoneNumber: zoneNumber,
                zoneType: zoneType,
                state: state,
                zoneName: decodedName.isEmpty ? "Zone \(zoneNumber)" : decodedName
            )

        case .partitionData:
            guard bytes.count >= 6 else { break }
            let partitionNumber = Int(bytes[2])
            let areaNumber = Int(bytes[3])
            let armingLevel = ConcordArmingLevel(rawValue: bytes[4]) ?? .off
            let tokenSlice = bytes[5..<(bytes.count - 1)]
            let decodedName = ConcordTextDecoder.decode(tokenSlice, titleCase: true)
            return .partitionData(
                partitionNumber: partitionNumber,
                areaNumber: areaNumber,
                armingLevel: armingLevel,
                partitionName: decodedName.isEmpty ? "Partition \(partitionNumber)" : decodedName
            )

        case .zoneStatus:
            guard bytes.count >= 8 else { break }
            return .zoneStatus(
                partitionNumber: Int(bytes[2]),
                areaNumber: Int(bytes[3]),
                zoneNumber: (Int(bytes[4]) << 8) | Int(bytes[5]),
                state: ConcordZoneStateBreakdown(mask: bytes[6])
            )

        case .panelEvent:
            guard bytes.count >= 4 else { break }
            let subRaw = bytes[2]
            guard let sub = PanelEventSubcommand(rawValue: subRaw) else {
                return .unknown(commandID: cmdRaw, subcommandID: subRaw, bytes: bytes)
            }

            switch sub {
            case .armingLevel:
                guard bytes.count >= 9 else { break }
                return .armingLevel(
                    partitionNumber: Int(bytes[3]),
                    areaNumber: Int(bytes[4]),
                    userNumber: (Int(bytes[5]) << 8) | Int(bytes[6]),
                    armingLevel: ConcordArmingLevel(rawValue: bytes[7]) ?? .off
                )

            case .alarmTrouble:
                guard bytes.count >= 14 else { break }
                let sourceNum = (Int(bytes[6]) << 16) | (Int(bytes[7]) << 8) | Int(bytes[8])
                return .alarmTrouble(
                    partitionNumber: Int(bytes[3]),
                    areaNumber: Int(bytes[4]),
                    sourceType: Int(bytes[5]),
                    sourceNumber: sourceNum,
                    generalType: ConcordAlarmGeneralType(rawValue: bytes[9]),
                    specificType: Int(bytes[10]),
                    eventSpecificData: (Int(bytes[11]) << 8) | Int(bytes[12])
                )

            case .entryExitDelay:
                guard bytes.count >= 9 else { break }
                let flags = bytes[5]
                return .entryExitDelay(
                    partitionNumber: Int(bytes[3]),
                    areaNumber: Int(bytes[4]),
                    delayFlags: flags,
                    isExitDelay: (flags & 0x40) != 0,
                    isEndDelay: (flags & 0x80) != 0,
                    delaySeconds: (Int(bytes[6]) << 8) | Int(bytes[7])
                )

            case .touchpadDisplay:
                guard bytes.count >= 7 else { break }
                let tokenSlice = bytes[6..<(bytes.count - 1)]
                return .touchpadDisplay(
                    partitionNumber: Int(bytes[3]),
                    areaNumber: Int(bytes[4]),
                    messageType: Int(bytes[5]),
                    displayText: ConcordTextDecoder.decode(tokenSlice, titleCase: false)
                )

            case .featureState:
                guard bytes.count >= 7 else { break }
                return .featureState(
                    partitionNumber: Int(bytes[3]),
                    areaNumber: Int(bytes[4]),
                    features: ConcordFeatureStateBreakdown(mask: bytes[5])
                )

            default:
                return .unknown(commandID: cmdRaw, subcommandID: subRaw, bytes: bytes)
            }

        default:
            break
        }

        return .unknown(commandID: cmdRaw, subcommandID: nil, bytes: bytes)
    }
}
