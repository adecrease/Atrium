import AudioToolbox
import Foundation

/// Converts decrypted Apple Home return-audio RTP packets (`Opus` or `AAC-ELD`) into
/// UniFi Protect talkback RTP packets (`rtp://<camera-ip>:7004`, `PT=97`, Opus 24 kHz mono).
///
/// Uses a zero-transcode pass-through path whenever Apple Home sends Opus and Protect
/// requests Opus; falls back to native macOS `AudioToolbox` (`AudioConverter`) when
/// transcoding `AAC-ELD -> Opus` or resampling is needed.
public final class TalkbackAudioTranscoder: @unchecked Sendable {
    public enum TargetCodec: String, Sendable, Equatable {
        case opus
        case aac
    }

    public enum TalkbackError: Error, Sendable, Equatable {
        case converterCreationFailed(OSStatus)
    }

    public let inputCodec: LiveAudioOutputCodec
    public let inputSampleRate: Double
    public let targetCodec: TargetCodec
    public let targetSampleRate: Double
    public let targetPayloadType: UInt8

    private let isZeroCopyOpusPassThrough: Bool
    private var decoder: AudioConverterRef?
    private var encoder: AudioConverterRef?
    private var pcmRing: [Int16] = []
    private let targetFrameSamples: UInt32

    private var sequenceNumber: UInt16 = UInt16.random(in: 1...60_000)
    private var rtpTimestamp: UInt32 = UInt32.random(in: 1...UInt32.max)
    private let ssrc: UInt32 = UInt32.random(in: 1...UInt32.max)

    public init(
        inputCodec: LiveAudioOutputCodec,
        inputSampleRate: Double,
        targetCodec: TargetCodec = .opus,
        targetSampleRate: Double = 24_000,
        targetPayloadType: UInt8 = 97
    ) throws {
        self.inputCodec = inputCodec
        self.inputSampleRate = inputSampleRate
        self.targetCodec = targetCodec
        self.targetSampleRate = targetSampleRate
        self.targetPayloadType = targetPayloadType

        // Opus is self-describing and internally wideband/super-wideband — when both sides speak Opus,
        // forwarding raw Opus packets directly into PT=97 RTP achieves <1ms latency and 0% CPU!
        self.isZeroCopyOpusPassThrough = (inputCodec == .opus && targetCodec == .opus)
        self.targetFrameSamples = (targetCodec == .opus)
            ? UInt32(max(160, Int(targetSampleRate / 50.0))) // 20ms (480 @ 24kHz)
            : 1024

        guard !isZeroCopyOpusPassThrough else { return }

        // Transcode path (e.g., Apple Home AAC-ELD -> Protect Opus 24kHz)
        let inFormatID: AudioFormatID = (inputCodec == .opus) ? kAudioFormatOpus : kAudioFormatMPEG4AAC_ELD
        let inFramesPerPacket: UInt32 = (inputCodec == .opus)
            ? UInt32(max(160, Int(inputSampleRate / 50.0)))
            : 480

        var inDesc = AudioStreamBasicDescription(
            mSampleRate: inputSampleRate,
            mFormatID: inFormatID,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: inFramesPerPacket,
            mBytesPerFrame: 0,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var pcmDesc = AudioStreamBasicDescription(
            mSampleRate: targetSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        var decRef: AudioConverterRef?
        let decStatus = AudioConverterNew(&inDesc, &pcmDesc, &decRef)
        guard decStatus == noErr, let decRef else {
            throw TalkbackError.converterCreationFailed(decStatus)
        }
        self.decoder = decRef

        let outFormatID: AudioFormatID = (targetCodec == .opus) ? kAudioFormatOpus : kAudioFormatMPEG4AAC
        var outDesc = AudioStreamBasicDescription(
            mSampleRate: targetSampleRate,
            mFormatID: outFormatID,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: targetFrameSamples,
            mBytesPerFrame: 0,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var encRef: AudioConverterRef?
        let encStatus = AudioConverterNew(&pcmDesc, &outDesc, &encRef)
        guard encStatus == noErr, let encRef else {
            AudioConverterDispose(decRef)
            self.decoder = nil
            throw TalkbackError.converterCreationFailed(encStatus)
        }
        self.encoder = encRef

        var bitrate: UInt32 = 32_000
        _ = AudioConverterSetProperty(
            encRef,
            kAudioConverterEncodeBitRate,
            UInt32(MemoryLayout<UInt32>.size),
            &bitrate
        )
    }

    deinit {
        if let decoder { AudioConverterDispose(decoder) }
        if let encoder { AudioConverterDispose(encoder) }
    }

    /// Accepts a decrypted inbound Apple Home RTP audio packet and produces one or more
    /// outbound UniFi Protect talkback RTP packets ready to send to `udp://<camera-ip>:7004`.
    public func processInboundRTP(_ rtpPacket: RTPPacket) -> [Data] {
        guard !rtpPacket.payload.isEmpty else { return [] }

        if isZeroCopyOpusPassThrough {
            return [wrapRTP(payload: rtpPacket.payload, timestampIncrement: 960)]
        }

        // Extract raw compressed audio frame(s) from the inbound RTP payload
        let inputFrames: [Data]
        switch inputCodec {
        case .opus:
            inputFrames = [rtpPacket.payload]
        case .aacELD:
            inputFrames = Self.extractRFC3640Frames(from: rtpPacket.payload)
        }

        var outboundPackets: [Data] = []
        for frame in inputFrames {
            let encoded = transcodeFrame(frame)
            for outFrame in encoded {
                let tsInc: UInt32 = (targetCodec == .opus) ? 960 : targetFrameSamples
                outboundPackets.append(wrapRTP(payload: outFrame, timestampIncrement: tsInc))
            }
        }
        return outboundPackets
    }

    private func transcodeFrame(_ inputFrame: Data) -> [Data] {
        guard !inputFrame.isEmpty, let decoder, let encoder else { return [] }

        let maxOutFrames: UInt32 = 2048
        var pcmScratch = [Int16](repeating: 0, count: Int(maxOutFrames))

        final class InCtx {
            let buffer: UnsafeMutableBufferPointer<UInt8>
            var consumed = false
            var desc: AudioStreamPacketDescription
            init(data: Data) {
                let b = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: data.count)
                _ = data.copyBytes(to: b)
                self.buffer = b
                self.desc = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(data.count))
            }
            deinit { buffer.deallocate() }
        }

        let decCtx = InCtx(data: inputFrame)
        let decodedCount: Int = pcmScratch.withUnsafeMutableBytes { outBytes in
            var outFrames = maxOutFrames
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(outBytes.count), mData: outBytes.baseAddress)
            )
            let status = withExtendedLifetime(decCtx) {
                let ptr = Unmanaged.passUnretained(decCtx).toOpaque()
                return AudioConverterFillComplexBuffer(
                    decoder,
                    { _, ioPackets, ioData, outDesc, userData in
                        guard let userData else { return -50 }
                        let ctx = Unmanaged<InCtx>.fromOpaque(userData).takeUnretainedValue()
                        if ctx.consumed {
                            ioPackets.pointee = 0
                            return noErr
                        }
                        ctx.consumed = true
                        ioPackets.pointee = 1
                        let bl = UnsafeMutableAudioBufferListPointer(ioData)
                        bl[0].mData = UnsafeMutableRawPointer(ctx.buffer.baseAddress)
                        bl[0].mDataByteSize = UInt32(ctx.buffer.count)
                        bl[0].mNumberChannels = 1
                        if let outDesc {
                            outDesc.pointee = withUnsafeMutablePointer(to: &ctx.desc) { $0 }
                        }
                        return noErr
                    },
                    ptr,
                    &outFrames,
                    &list,
                    nil
                )
            }
            return (status == noErr || outFrames > 0) ? Int(outFrames) : 0
        }

        if decodedCount > 0 {
            pcmRing.append(contentsOf: pcmScratch.prefix(decodedCount))
        }

        var results: [Data] = []
        let needed = Int(targetFrameSamples)
        while pcmRing.count >= needed {
            let chunk = Array(pcmRing.prefix(needed))
            pcmRing.removeFirst(needed)

            var outBuf = Data(count: 1024)
            var outDesc = AudioStreamPacketDescription()
            var outPackets: UInt32 = 1

            final class EncCtx {
                let buffer: UnsafeMutableBufferPointer<Int16>
                var consumed = false
                init(samples: [Int16]) {
                    let b = UnsafeMutableBufferPointer<Int16>.allocate(capacity: samples.count)
                    _ = b.initialize(from: samples)
                    self.buffer = b
                }
                deinit { buffer.deallocate() }
            }
            let encCtx = EncCtx(samples: chunk)

            let st: OSStatus = outBuf.withUnsafeMutableBytes { outPtr in
                var list = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(outPtr.count), mData: outPtr.baseAddress)
                )
                return withExtendedLifetime(encCtx) {
                    let ptr = Unmanaged.passUnretained(encCtx).toOpaque()
                    return AudioConverterFillComplexBuffer(
                        encoder,
                        { _, ioPackets, ioData, _, userData in
                            guard let userData else { return -50 }
                            let ctx = Unmanaged<EncCtx>.fromOpaque(userData).takeUnretainedValue()
                            if ctx.consumed {
                                ioPackets.pointee = 0
                                return noErr
                            }
                            ctx.consumed = true
                            ioPackets.pointee = UInt32(ctx.buffer.count)
                            let bl = UnsafeMutableAudioBufferListPointer(ioData)
                            bl[0].mData = UnsafeMutableRawPointer(ctx.buffer.baseAddress)
                            bl[0].mDataByteSize = UInt32(ctx.buffer.count * MemoryLayout<Int16>.size)
                            bl[0].mNumberChannels = 1
                            return noErr
                        },
                        ptr,
                        &outPackets,
                        &list,
                        &outDesc
                    )
                }
            }

            if st == noErr, outPackets == 1, outDesc.mDataByteSize > 0 {
                results.append(Data(outBuf.prefix(Int(outDesc.mDataByteSize))))
            }
        }
        return results
    }

    private func wrapRTP(payload: Data, timestampIncrement: UInt32) -> Data {
        let seq = sequenceNumber
        sequenceNumber &+= 1
        let ts = rtpTimestamp
        rtpTimestamp &+= timestampIncrement

        var pkt = Data(capacity: 12 + payload.count)
        pkt.append(0x80) // V=2
        pkt.append(targetPayloadType & 0x7F)
        pkt.append(UInt8((seq >> 8) & 0xFF))
        pkt.append(UInt8(seq & 0xFF))
        pkt.append(UInt8((ts >> 24) & 0xFF))
        pkt.append(UInt8((ts >> 16) & 0xFF))
        pkt.append(UInt8((ts >> 8) & 0xFF))
        pkt.append(UInt8(ts & 0xFF))
        pkt.append(UInt8((ssrc >> 24) & 0xFF))
        pkt.append(UInt8((ssrc >> 16) & 0xFF))
        pkt.append(UInt8((ssrc >> 8) & 0xFF))
        pkt.append(UInt8(ssrc & 0xFF))
        pkt.append(payload)
        return pkt
    }

    /// Parses RFC 3640 AAC-hbr/AAC-ELD payload (`[AU-headers-length:16b][AU-headers...][frames...]`).
    internal static func extractRFC3640Frames(from payload: Data) -> [Data] {
        guard payload.count >= 4 else { return [] }
        let s = payload.startIndex
        let auHeadersBits = (Int(payload[s]) << 8) | Int(payload[s + 1])
        let auHeadersBytes = (auHeadersBits + 7) / 8
        guard payload.count >= 2 + auHeadersBytes else { return [] }

        let count = auHeadersBits / 16
        var sizes: [Int] = []
        sizes.reserveCapacity(count)
        for i in 0..<count {
            let offset = s + 2 + i * 2
            guard offset + 2 <= payload.endIndex else { break }
            let word = (Int(payload[offset]) << 8) | Int(payload[offset + 1])
            sizes.append(word >> 3)
        }

        var frames: [Data] = []
        var cursor = s + 2 + auHeadersBytes
        for size in sizes {
            guard size > 0, cursor + size <= payload.endIndex else { break }
            frames.append(Data(payload[cursor..<(cursor + size)]))
            cursor += size
        }
        return frames
    }
}
