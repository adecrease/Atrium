import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

/// Decodes a single H.264 IDR keyframe from `GOPRingBuffer` directly into a JPEG snapshot
/// using Apple Silicon's hardware `VideoToolbox` decoder and native `ImageIO` JPEG encoder
/// (zero HTTP load on UniFi Protect NVR, zero external dependencies).
public enum H264KeyframeSnapshotDecoder {
    /// Decodes the latest IDR keyframe currently buffered in `ringBuffer` if it is fresh enough.
    /// Returns `nil` if the ring buffer has no recent keyframe or lacks SPS/PPS parameter sets.
    public static func decodeLatestKeyframeJPEG(
        from ringBuffer: GOPRingBuffer,
        maxAgeSeconds: TimeInterval = 15.0,
        quality: Double = 0.82
    ) async -> Data? {
        guard let latest = await ringBuffer.latestKeyframe(),
              Date().timeIntervalSince(latest.receivedAt) <= maxAgeSeconds,
              latest.track.videoCodec == .h264,
              let sps = latest.track.sps, !sps.isEmpty,
              let pps = latest.track.pps, !pps.isEmpty
        else {
            return nil
        }

        let avccPayload = latest.keyframe.payload
        return await Task.detached(priority: .userInitiated) {
            decodeAVCCKeyframeToJPEG(
                sps: sps,
                pps: pps,
                avccPayload: avccPayload,
                quality: quality
            )
        }.value
    }

    /// Synchronously decodes a single AVCC-framed H.264 IDR access unit using `VTDecompressionSession`
    /// and encodes the decoded frame to JPEG.
    public static func decodeAVCCKeyframeToJPEG(
        sps: Data,
        pps: Data,
        avccPayload: Data,
        quality: Double = 0.82
    ) -> Data? {
        // Strip inline SPS/PPS NALs from the sample payload since they live in the CMFormatDescription.
        let filteredNALs = unpackAVCC(avccPayload).filter { nal in
            guard let first = nal.first else { return false }
            let nalType = first & 0x1F
            return nalType != 7 && nalType != 8 && nalType != 9
        }
        guard !filteredNALs.isEmpty else { return nil }
        let sampleData = EncodedAccessUnit.packAVCC(nalUnits: filteredNALs)

        guard let formatDesc = makeFormatDescription(sps: sps, pps: pps) else {
            return nil
        }

        guard let sampleBuffer = makeSampleBuffer(avccData: sampleData, formatDescription: formatDesc) else {
            return nil
        }

        guard let pixelBuffer = decodeSingleFrame(sampleBuffer: sampleBuffer, formatDescription: formatDesc) else {
            return nil
        }

        var cgImage: CGImage?
        let cgStatus = VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgImage)
        guard cgStatus == noErr, let image = cgImage else {
            return nil
        }

        return encodeJPEG(image: image, quality: quality)
    }

    // MARK: - CoreMedia / VideoToolbox Helpers

    private static func makeFormatDescription(sps: Data, pps: Data) -> CMFormatDescription? {
        var formatDesc: CMFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsBuf in
            pps.withUnsafeBytes { ppsBuf in
                guard let spsPtr = spsBuf.bindMemory(to: UInt8.self).baseAddress,
                      let ppsPtr = ppsBuf.bindMemory(to: UInt8.self).baseAddress
                else {
                    return kCMFormatDescriptionError_InvalidParameter
                }
                let pointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                let sizes: [Int] = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &formatDesc
                )
            }
        }
        return status == noErr ? formatDesc : nil
    }

    private static func makeSampleBuffer(
        avccData: Data,
        formatDescription: CMFormatDescription
    ) -> CMSampleBuffer? {
        var blockBuffer: CMBlockBuffer?
        let allocStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: avccData.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: avccData.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard allocStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        let copyStatus: OSStatus = avccData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: avccData.count
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var sampleSize = avccData.count
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        return sampleStatus == noErr ? sampleBuffer : nil
    }

    private final class DecodeBox: @unchecked Sendable {
        var pixelBuffer: CVPixelBuffer?
    }

    private static func decodeSingleFrame(
        sampleBuffer: CMSampleBuffer,
        formatDescription: CMFormatDescription
    ) -> CVPixelBuffer? {
        let destAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
        ]
        var session: VTDecompressionSession?
        let createStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: nil,
            imageBufferAttributes: destAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &session
        )
        guard createStatus == noErr, let session else { return nil }
        defer { VTDecompressionSessionInvalidate(session) }

        let box = DecodeBox()
        var infoFlags = VTDecodeInfoFlags()
        let decodeStatus = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [],
            infoFlagsOut: &infoFlags
        ) { status, _, imageBuffer, _, _ in
            if status == noErr, let imageBuffer {
                box.pixelBuffer = imageBuffer
            }
        }
        guard decodeStatus == noErr else { return nil }
        _ = VTDecompressionSessionWaitForAsynchronousFrames(session)
        return box.pixelBuffer
    }

    private static func encodeJPEG(image: CGImage, quality: Double) -> Data? {
        let destData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            destData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let props: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
        ]
        CGImageDestinationAddImage(destination, image, props as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return destData as Data
    }

    private static func unpackAVCC(_ payload: Data) -> [Data] {
        var result: [Data] = []
        var offset = payload.startIndex
        while offset + 4 <= payload.endIndex {
            let length =
                (Int(payload[offset]) << 24)
                | (Int(payload[offset + 1]) << 16)
                | (Int(payload[offset + 2]) << 8)
                | Int(payload[offset + 3])
            offset += 4
            guard length > 0, offset + length <= payload.endIndex else { break }
            result.append(Data(payload[offset..<(offset + length)]))
            offset += length
        }
        return result
    }
}
