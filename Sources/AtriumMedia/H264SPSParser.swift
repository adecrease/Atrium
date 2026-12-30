import Foundation

/// Decoded metadata from an H.264 Sequence Parameter Set (SPS, NAL unit type 7).
public struct H264SPSInfo: Sendable, Equatable {
    public let profileIDC: UInt8
    public let constraintSetFlags: UInt8
    public let levelIDC: UInt8
    public let width: Int
    public let height: Int

    public var profileName: String {
        switch profileIDC {
        case 66: "Baseline"
        case 77: "Main"
        case 88: "Extended"
        case 100: "High"
        case 110: "High 10"
        case 122: "High 4:2:2"
        default: "Profile(\(profileIDC))"
        }
    }

    /// Human-readable H.264 level string (e.g., `levelIDC = 40` -> `"4.0"`, `51` -> `"5.1"`).
    public var levelString: String {
        "\(levelIDC / 10).\(levelIDC % 10)"
    }

    /// True if dimensions fit within Apple HKSV's 1080p ceiling (including 1600x1200 4:3 doorbells).
    public var fitsHKSVResolutionLimit: Bool {
        max(width, height) <= 1920 && min(width, height) <= 1200
    }
}

/// Pure-Swift ISO/IEC 14496-10 H.264 SPS bitstream parser for extracting exact stream
/// width, height, profile, and level without invoking a video decoder.
public enum H264SPSParser {
    /// Parses a raw H.264 SPS NAL unit (starting with NAL header byte `0x67` / type 7).
    public static func parse(_ spsNAL: Data) -> H264SPSInfo? {
        guard spsNAL.count >= 4 else { return nil }
        let headerByte = spsNAL[spsNAL.startIndex]
        guard (headerByte & 0x1F) == 7 else { return nil }

        // Strip H.264 emulation prevention bytes (0x00 0x00 0x03 -> 0x00 0x00) to obtain RBSP.
        let rbsp = removeEmulationPreventionBytes(spsNAL.dropFirst())
        var reader = BitReader(data: rbsp)

        guard let profileIDC = reader.readBits(8).map(UInt8.init),
              let constraintFlags = reader.readBits(8).map(UInt8.init),
              let levelIDC = reader.readBits(8).map(UInt8.init),
              reader.readUE() != nil // seq_parameter_set_id
        else {
            return nil
        }

        var chromaFormatIDC: UInt32 = 1
        var separateColourPlaneFlag: UInt32 = 0

        let highProfiles: Set<UInt8> = [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135]
        if highProfiles.contains(profileIDC) {
            guard let chroma = reader.readUE() else { return nil }
            chromaFormatIDC = chroma
            if chromaFormatIDC == 3 {
                guard let sep = reader.readBits(1) else { return nil }
                separateColourPlaneFlag = sep
            }
            guard reader.readUE() != nil, // bit_depth_luma_minus8
                  reader.readUE() != nil, // bit_depth_chroma_minus8
                  reader.readBits(1) != nil, // qpprime_y_zero_transform_bypass_flag
                  let seqScalingMatrixPresent = reader.readBits(1)
            else {
                return nil
            }
            if seqScalingMatrixPresent == 1 {
                let count = (chromaFormatIDC != 3) ? 8 : 12
                for i in 0..<count {
                    guard let listPresent = reader.readBits(1) else { return nil }
                    if listPresent == 1 {
                        guard skipScalingList(&reader, size: i < 6 ? 16 : 64) else { return nil }
                    }
                }
            }
        }

        guard reader.readUE() != nil, // log2_max_frame_num_minus4
              let picOrderCntType = reader.readUE()
        else {
            return nil
        }

        if picOrderCntType == 0 {
            guard reader.readUE() != nil else { return nil } // log2_max_pic_order_cnt_lsb_minus4
        } else if picOrderCntType == 1 {
            guard reader.readBits(1) != nil, // delta_pic_order_always_zero_flag
                  reader.readSE() != nil, // offset_for_non_ref_pic
                  reader.readSE() != nil, // offset_for_top_to_bottom_field
                  let numRefFramesInCycle = reader.readUE()
            else {
                return nil
            }
            for _ in 0..<numRefFramesInCycle {
                guard reader.readSE() != nil else { return nil }
            }
        }

        guard reader.readUE() != nil, // max_num_ref_frames
              reader.readBits(1) != nil, // gaps_in_frame_num_value_allowed_flag
              let picWidthInMbsMinus1 = reader.readUE(),
              let picHeightInMapUnitsMinus1 = reader.readUE(),
              let frameMbsOnlyFlag = reader.readBits(1)
        else {
            return nil
        }

        if frameMbsOnlyFlag == 0 {
            guard reader.readBits(1) != nil else { return nil } // mb_adaptive_frame_field_flag
        }

        guard reader.readBits(1) != nil, // direct_8x8_inference_flag
              let frameCroppingFlag = reader.readBits(1)
        else {
            return nil
        }

        var cropLeft: UInt32 = 0
        var cropRight: UInt32 = 0
        var cropTop: UInt32 = 0
        var cropBottom: UInt32 = 0

        if frameCroppingFlag == 1 {
            guard let left = reader.readUE(),
                  let right = reader.readUE(),
                  let top = reader.readUE(),
                  let bottom = reader.readUE()
            else {
                return nil
            }
            cropLeft = left
            cropRight = right
            cropTop = top
            cropBottom = bottom
        }

        let chromaArrayType = (separateColourPlaneFlag == 0) ? chromaFormatIDC : 0
        let cropUnitX: Int
        let cropUnitY: Int
        if chromaArrayType == 0 {
            cropUnitX = 1
            cropUnitY = Int(2 - frameMbsOnlyFlag)
        } else {
            let subWidthC = (chromaFormatIDC == 1 || chromaFormatIDC == 2) ? 2 : 1
            let subHeightC = (chromaFormatIDC == 1) ? 2 : 1
            cropUnitX = subWidthC
            cropUnitY = subHeightC * Int(2 - frameMbsOnlyFlag)
        }

        let rawWidth = Int(picWidthInMbsMinus1 + 1) * 16
        let rawHeight = Int(2 - frameMbsOnlyFlag) * Int(picHeightInMapUnitsMinus1 + 1) * 16
        let width = rawWidth - Int(cropLeft + cropRight) * cropUnitX
        let height = rawHeight - Int(cropTop + cropBottom) * cropUnitY

        guard width > 0 && height > 0 else { return nil }

        return H264SPSInfo(
            profileIDC: profileIDC,
            constraintSetFlags: constraintFlags,
            levelIDC: levelIDC,
            width: width,
            height: height
        )
    }

    private static func removeEmulationPreventionBytes(_ input: Data) -> Data {
        var output = Data()
        output.reserveCapacity(input.count)
        var zeroCount = 0
        for byte in input {
            if zeroCount == 2 && byte == 0x03 {
                zeroCount = 0
                continue
            }
            output.append(byte)
            if byte == 0x00 {
                zeroCount += 1
            } else {
                zeroCount = 0
            }
        }
        return output
    }

    private static func skipScalingList(_ reader: inout BitReader, size: Int) -> Bool {
        var lastScale = 8
        var nextScale = 8
        for _ in 0..<size {
            if nextScale != 0 {
                guard let delta = reader.readSE() else { return false }
                nextScale = (lastScale + Int(delta) + 256) % 256
            }
            lastScale = (nextScale == 0) ? lastScale : nextScale
        }
        return true
    }

    private struct BitReader {
        let bytes: [UInt8]
        var bitOffset: Int = 0

        init(data: Data) {
            self.bytes = Array(data)
        }

        mutating func readBits(_ count: Int) -> UInt32? {
            guard count >= 0 && count <= 32 else { return nil }
            guard bitOffset + count <= bytes.count * 8 else { return nil }
            var value: UInt32 = 0
            for _ in 0..<count {
                let byteIndex = bitOffset >> 3
                let bitIndex = 7 - (bitOffset & 7)
                let bit = (bytes[byteIndex] >> bitIndex) & 1
                value = (value << 1) | UInt32(bit)
                bitOffset += 1
            }
            return value
        }

        mutating func readUE() -> UInt32? {
            var leadingZeros = 0
            while true {
                guard let bit = readBits(1) else { return nil }
                if bit == 1 { break }
                leadingZeros += 1
                if leadingZeros > 31 { return nil }
            }
            if leadingZeros == 0 { return 0 }
            guard let suffix = readBits(leadingZeros) else { return nil }
            return ((1 as UInt32) << leadingZeros) - 1 + suffix
        }

        mutating func readSE() -> Int32? {
            guard let codeNum = readUE() else { return nil }
            let magnitude = Int32((codeNum + 1) >> 1)
            return (codeNum & 1) == 1 ? magnitude : -magnitude
        }
    }
}
