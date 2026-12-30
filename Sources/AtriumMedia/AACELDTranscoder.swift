import AudioToolbox
import Foundation

/// Output codec supported for outbound Apple Home Live View audio (Camera -> Home app).
public enum LiveAudioOutputCodec: Sendable, Equatable {
    case aacELD
    case opus
}

/// Pure-Apple `AudioToolbox` transcoder converting UniFi Protect's `AAC-LC` frames
/// (16 kHz / 48 kHz mono) into Apple HomeKit Live View `Opus` or `AAC-ELD` RTP packets.
public final class AACELDTranscoder: @unchecked Sendable {
    public enum TranscoderError: Error, Sendable, Equatable {
        case converterCreationFailed(OSStatus)
        case conversionFailed(OSStatus)
    }

    public let outputCodec: LiveAudioOutputCodec
    public let inputSampleRate: Double
    public let inputChannels: UInt32
    public let outputSampleRate: Double
    public let outputBitrate: UInt32
    /// Samples per encoded frame (AAC-ELD = 480; Opus 20ms @ 24kHz = 480, @ 16kHz = 320).
    public let outputFrameSamples: UInt32

    private var decoder: AudioConverterRef?
    private var encoder: AudioConverterRef?
    private var pcmRing: [Int16] = []

    // Outbound RTP state
    public let payloadType: UInt8
    public let ssrc: UInt32
    public private(set) var sequenceNumber: UInt16
    public private(set) var rtpTimestamp: UInt32
    public private(set) var packetsSent: UInt32 = 0
    public private(set) var octetsSent: UInt32 = 0

    public init(
        outputCodec: LiveAudioOutputCodec = .aacELD,
        inputSampleRate: Double,
        inputChannels: UInt32 = 1,
        outputSampleRate: Double = 16_000,
        outputBitrate: UInt32 = 24_000,
        payloadType: UInt8 = 110,
        ssrc: UInt32 = UInt32.random(in: 1...UInt32.max),
        initialSequenceNumber: UInt16 = UInt16.random(in: 1...60_000),
        initialTimestamp: UInt32 = UInt32.random(in: 1...UInt32.max)
    ) throws {
        self.outputCodec = outputCodec
        self.inputSampleRate = inputSampleRate
        self.inputChannels = max(1, inputChannels)
        self.outputSampleRate = outputSampleRate
        self.outputBitrate = outputBitrate
        self.payloadType = payloadType
        self.ssrc = ssrc
        self.sequenceNumber = initialSequenceNumber
        self.rtpTimestamp = initialTimestamp

        switch outputCodec {
        case .aacELD:
            self.outputFrameSamples = 480
        case .opus:
            // 20 ms frame at outputSampleRate (480 @ 24kHz, 320 @ 16kHz, 960 @ 48kHz)
            self.outputFrameSamples = UInt32(max(160, Int(outputSampleRate / 50.0)))
        }

        // Stage 1: AAC-LC (inputSampleRate, inputChannels) -> Int16 Linear PCM (outputSampleRate, 1ch)
        var aacIn = AudioStreamBasicDescription(
            mSampleRate: inputSampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: max(1, inputChannels),
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var pcmMid = AudioStreamBasicDescription(
            mSampleRate: outputSampleRate,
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
        let decStatus = AudioConverterNew(&aacIn, &pcmMid, &decRef)
        guard decStatus == noErr, let decRef else {
            throw TranscoderError.converterCreationFailed(decStatus)
        }
        self.decoder = decRef

        // Stage 2: Int16 Linear PCM -> AAC-ELD or Opus (native macOS AudioToolbox)
        let formatID: AudioFormatID = (outputCodec == .opus) ? kAudioFormatOpus : kAudioFormatMPEG4AAC_ELD
        var encOut = AudioStreamBasicDescription(
            mSampleRate: outputSampleRate,
            mFormatID: formatID,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: outputFrameSamples,
            mBytesPerFrame: 0,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var encRef: AudioConverterRef?
        let encStatus = AudioConverterNew(&pcmMid, &encOut, &encRef)
        guard encStatus == noErr, let encRef else {
            AudioConverterDispose(decRef)
            self.decoder = nil
            throw TranscoderError.converterCreationFailed(encStatus)
        }
        self.encoder = encRef

        var bitrate = outputBitrate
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

    /// Feeds one raw `AAC-LC` access unit and returns zero or more HomeKit Live View RTP packets.
    public func transcodeToRTPPackets(aacLCFrame: Data) throws -> [Data] {
        let frames = try transcodeToEncodedFrames(aacLCFrame: aacLCFrame)
        return frames.map { makeRTPPacket(encodedFrame: $0) }
    }

    /// Feeds one raw `AAC-LC` access unit and returns zero or more encoded (`AAC-ELD` or `Opus`) frames.
    public func transcodeToEncodedFrames(aacLCFrame: Data) throws -> [Data] {
        guard !aacLCFrame.isEmpty, let decoder, let encoder else { return [] }

        let maxOutFrames = UInt32(ceil(1024.0 * (outputSampleRate / inputSampleRate))) + 128
        var pcmScratch = [Int16](repeating: 0, count: Int(maxOutFrames))

        final class DecodeContext {
            let buffer: UnsafeMutableBufferPointer<UInt8>
            var consumed = false
            var packetDesc: AudioStreamPacketDescription

            init(data: Data) {
                let buf = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: data.count)
                _ = data.copyBytes(to: buf)
                self.buffer = buf
                self.packetDesc = AudioStreamPacketDescription(
                    mStartOffset: 0,
                    mVariableFramesInPacket: 0,
                    mDataByteSize: UInt32(data.count)
                )
            }

            deinit {
                buffer.deallocate()
            }
        }

        let decCtx = DecodeContext(data: aacLCFrame)
        let decodedFrames: Int = try pcmScratch.withUnsafeMutableBytes { outBytes in
            var outFrames = maxOutFrames
            var outBufferList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(outBytes.count),
                    mData: outBytes.baseAddress
                )
            )

            let status = withExtendedLifetime(decCtx) {
                let ctxPtr = Unmanaged.passUnretained(decCtx).toOpaque()
                return AudioConverterFillComplexBuffer(
                    decoder,
                    { _, ioNumberDataPackets, ioData, outDataPacketDescription, inUserData in
                        guard let inUserData else { return -50 }
                        let ctx = Unmanaged<DecodeContext>.fromOpaque(inUserData).takeUnretainedValue()
                        if ctx.consumed {
                            ioNumberDataPackets.pointee = 0
                            return noErr
                        }
                        ctx.consumed = true
                        ioNumberDataPackets.pointee = 1
                        let bufList = UnsafeMutableAudioBufferListPointer(ioData)
                        bufList[0].mData = UnsafeMutableRawPointer(ctx.buffer.baseAddress)
                        bufList[0].mDataByteSize = UInt32(ctx.buffer.count)
                        bufList[0].mNumberChannels = 1
                        if let outDesc = outDataPacketDescription {
                            outDesc.pointee = withUnsafeMutablePointer(to: &ctx.packetDesc) { $0 }
                        }
                        return noErr
                    },
                    ctxPtr,
                    &outFrames,
                    &outBufferList,
                    nil
                )
            }

            guard status == noErr || outFrames > 0 else {
                throw TranscoderError.conversionFailed(status)
            }
            return Int(outFrames)
        }

        if decodedFrames > 0 {
            pcmRing.append(contentsOf: pcmScratch.prefix(decodedFrames))
        }

        var encodedFrames: [Data] = []
        let needed = Int(outputFrameSamples)

        while pcmRing.count >= needed {
            let chunk = Array(pcmRing.prefix(needed))
            pcmRing.removeFirst(needed)

            var outData = Data(count: 1024)
            var outPacketDesc = AudioStreamPacketDescription()
            var outPackets: UInt32 = 1

            final class EncodeContext {
                let buffer: UnsafeMutableBufferPointer<Int16>
                var consumed = false

                init(samples: [Int16]) {
                    let buf = UnsafeMutableBufferPointer<Int16>.allocate(capacity: samples.count)
                    _ = buf.initialize(from: samples)
                    self.buffer = buf
                }

                deinit {
                    buffer.deallocate()
                }
            }
            let encCtx = EncodeContext(samples: chunk)

            let encStatus: OSStatus = outData.withUnsafeMutableBytes { outPtr in
                var outBufferList = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 1,
                        mDataByteSize: UInt32(outPtr.count),
                        mData: outPtr.baseAddress
                    )
                )

                return withExtendedLifetime(encCtx) {
                    let ctxPtr = Unmanaged.passUnretained(encCtx).toOpaque()
                    return AudioConverterFillComplexBuffer(
                        encoder,
                        { _, ioNumberDataPackets, ioData, _, inUserData in
                            guard let inUserData else { return -50 }
                            let ctx = Unmanaged<EncodeContext>.fromOpaque(inUserData).takeUnretainedValue()
                            if ctx.consumed {
                                ioNumberDataPackets.pointee = 0
                                return noErr
                            }
                            ctx.consumed = true
                            ioNumberDataPackets.pointee = UInt32(ctx.buffer.count)
                            let bufList = UnsafeMutableAudioBufferListPointer(ioData)
                            bufList[0].mData = UnsafeMutableRawPointer(ctx.buffer.baseAddress)
                            bufList[0].mDataByteSize = UInt32(ctx.buffer.count * MemoryLayout<Int16>.size)
                            bufList[0].mNumberChannels = 1
                            return noErr
                        },
                        ctxPtr,
                        &outPackets,
                        &outBufferList,
                        &outPacketDesc
                    )
                }
            }

            if encStatus == noErr, outPackets == 1, outPacketDesc.mDataByteSize > 0 {
                let size = Int(outPacketDesc.mDataByteSize)
                encodedFrames.append(Data(outData.prefix(size)))
            }
        }

        return encodedFrames
    }

    private func makeRTPPacket(encodedFrame: Data) -> Data {
        let seq = sequenceNumber
        sequenceNumber &+= 1
        let ts = rtpTimestamp
        // Note: HomeKit RTP timestamps for Opus increment at the negotiated sample rate (e.g. 24kHz -> 480 per 20ms)
        rtpTimestamp &+= outputFrameSamples

        let payload: Data
        switch outputCodec {
        case .opus:
            // RFC 7587: raw Opus packet directly as RTP payload
            payload = encodedFrame
        case .aacELD:
            // RFC 3640: [AU-headers-length: 16 bits][AU-header: (size << 3)][frame]
            let auSize = UInt16(encodedFrame.count) << 3
            var p = Data(capacity: 4 + encodedFrame.count)
            p.append(0x00)
            p.append(0x10)
            p.append(UInt8((auSize >> 8) & 0xFF))
            p.append(UInt8(auSize & 0xFF))
            p.append(encodedFrame)
            payload = p
        }

        packetsSent &+= 1
        octetsSent &+= UInt32(payload.count)

        var packet = Data(capacity: 12 + payload.count)
        packet.append(0x80) // V=2
        packet.append(0x80 | (payloadType & 0x7F)) // Marker = 1
        packet.append(UInt8((seq >> 8) & 0xFF))
        packet.append(UInt8(seq & 0xFF))
        packet.append(UInt8((ts >> 24) & 0xFF))
        packet.append(UInt8((ts >> 16) & 0xFF))
        packet.append(UInt8((ts >> 8) & 0xFF))
        packet.append(UInt8(ts & 0xFF))
        packet.append(UInt8((ssrc >> 24) & 0xFF))
        packet.append(UInt8((ssrc >> 16) & 0xFF))
        packet.append(UInt8((ssrc >> 8) & 0xFF))
        packet.append(UInt8(ssrc & 0xFF))
        packet.append(payload)
        return packet
    }
}
