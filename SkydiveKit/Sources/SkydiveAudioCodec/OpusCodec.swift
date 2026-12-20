@preconcurrency import AVFoundation
import SkydiveCore

/// Hands one buffer to AVAudioConverter's synchronous input block, then reports no data.
private final class OneShotInput: @unchecked Sendable {
    private var buffer: AVAudioBuffer?
    init(_ buffer: AVAudioBuffer) { self.buffer = buffer }
    func take() -> AVAudioBuffer? {
        defer { buffer = nil }
        return buffer
    }
}

private func convertOnce(_ converter: AVAudioConverter, to output: AVAudioBuffer, from input: AVAudioBuffer) -> (AVAudioConverterOutputStatus, NSError?) {
    let shot = OneShotInput(input)
    var error: NSError?
    let status = converter.convert(to: output, error: &error) { _, outStatus in
        if let next = shot.take() {
            outStatus.pointee = .haveData
            return next
        }
        outStatus.pointee = .noDataNow
        return nil
    }
    return (status, error)
}

/// Opus at 48 kHz mono, 20 ms frames, through Apple's built-in codec
/// (`kAudioFormatOpus` in AudioToolbox), so no libopus binary is shipped.
/// Not thread-safe: use each instance from one audio queue.
public enum OpusFormat {
    public static let sampleRate: Double = MicPacket.sampleRate
    public static let frameSamples = MicPacket.frameSamples
    public static let defaultBitRate = 24_000

    public static var pcm: AVAudioFormat {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
    }

    public static var opus: AVAudioFormat {
        var description = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(frameSamples), mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        return AVAudioFormat(streamDescription: &description)!
    }
}

public enum OpusCodecError: Error, Equatable, Sendable {
    case codecUnavailable
    case wrongFrameSize(Int)
    case conversionFailed(String)
}

public final class OpusFrameEncoder {
    private let converter: AVAudioConverter
    private let input: AVAudioPCMBuffer
    private let output: AVAudioCompressedBuffer

    public init(bitRate: Int = OpusFormat.defaultBitRate) throws {
        guard let converter = AVAudioConverter(from: OpusFormat.pcm, to: OpusFormat.opus) else { throw OpusCodecError.codecUnavailable }
        converter.bitRate = bitRate
        self.converter = converter
        input = AVAudioPCMBuffer(pcmFormat: OpusFormat.pcm, frameCapacity: AVAudioFrameCount(OpusFormat.frameSamples))!
        output = AVAudioCompressedBuffer(format: OpusFormat.opus, packetCapacity: 2, maximumPacketSize: max(converter.maximumOutputPacketSize, 1500))
    }

    /// Encodes exactly one 20 ms frame. Returns nil if the codec needs more input first.
    public func encode(_ samples: [Float]) throws -> Data? {
        guard samples.count == OpusFormat.frameSamples else { throw OpusCodecError.wrongFrameSize(samples.count) }
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            input.floatChannelData![0].update(from: source.baseAddress!, count: source.count)
        }
        output.packetCount = 0
        output.byteLength = 0
        let (status, error) = convertOnce(converter, to: output, from: input)
        if status == .error { throw OpusCodecError.conversionFailed(error?.localizedDescription ?? "encode failed") }
        guard output.packetCount > 0, output.byteLength > 0 else { return nil }
        return Data(bytes: output.data, count: Int(output.byteLength))
    }
}

public final class OpusFrameDecoder {
    private let converter: AVAudioConverter
    private let output: AVAudioPCMBuffer
    private let input: AVAudioCompressedBuffer

    public init() throws {
        guard let converter = AVAudioConverter(from: OpusFormat.opus, to: OpusFormat.pcm) else { throw OpusCodecError.codecUnavailable }
        self.converter = converter
        output = AVAudioPCMBuffer(pcmFormat: OpusFormat.pcm, frameCapacity: AVAudioFrameCount(OpusFormat.frameSamples * 2))!
        input = AVAudioCompressedBuffer(format: OpusFormat.opus, packetCapacity: 1, maximumPacketSize: MicPacket.maxPayload)
    }

    /// Decodes one packet to mono 48 kHz samples (the first packet of a
    /// stream is shorter by the codec's pre-skip).
    public func decode(_ packet: Data) throws -> [Float] {
        guard !packet.isEmpty, packet.count <= MicPacket.maxPayload else { return [] }
        packet.withUnsafeBytes { raw in
            input.data.copyMemory(from: raw.baseAddress!, byteCount: raw.count)
        }
        input.byteLength = UInt32(packet.count)
        input.packetCount = 1
        input.packetDescriptions![0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
        output.frameLength = 0
        let (status, error) = convertOnce(converter, to: output, from: input)
        if status == .error { throw OpusCodecError.conversionFailed(error?.localizedDescription ?? "decode failed") }
        let count = Int(output.frameLength)
        return Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: count))
    }

    /// A missing frame: silence. (AVAudioConverter exposes no packet-loss concealment.)
    public func conceal() -> [Float] {
        [Float](repeating: 0, count: OpusFormat.frameSamples)
    }

    /// Start of a new generation: drop codec state.
    public func reset() {
        converter.reset()
    }
}

/// Converts whatever the capture engine delivers (often 16 or 24 kHz mono
/// over Bluetooth HFP, 48 kHz elsewhere) into exact 20 ms frames of 48 kHz
/// mono Float32.
public final class FrameAccumulator {
    private var converter: AVAudioConverter?
    private var converterInput: AVAudioFormat?
    private var pending: [Float] = []

    public init() {}

    public func reset() {
        pending.removeAll(keepingCapacity: true)
        converter?.reset()
    }

    /// The samples left over that don't fill a frame, padded with silence to one frame
    /// (nil when nothing is left). Clears them.
    public func flush() -> [Float]? {
        guard !pending.isEmpty else { return nil }
        var frame = pending
        pending.removeAll(keepingCapacity: true)
        frame.append(contentsOf: repeatElement(Float(0), count: max(0, OpusFormat.frameSamples - frame.count)))
        return Array(frame.prefix(OpusFormat.frameSamples))
    }

    /// Appends a captured buffer and returns any complete frames.
    public func append(_ buffer: AVAudioPCMBuffer) throws -> [[Float]] {
        let mono = try toMono48k(buffer)
        pending.append(contentsOf: mono)
        var frames: [[Float]] = []
        while pending.count >= OpusFormat.frameSamples {
            frames.append(Array(pending.prefix(OpusFormat.frameSamples)))
            pending.removeFirst(OpusFormat.frameSamples)
        }
        return frames
    }

    private func toMono48k(_ buffer: AVAudioPCMBuffer) throws -> [Float] {
        let format = buffer.format
        if format.sampleRate == OpusFormat.sampleRate, format.channelCount == 1, format.commonFormat == .pcmFormatFloat32,
           let data = buffer.floatChannelData {
            return Array(UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength)))
        }
        if converter == nil || converterInput != format {
            converter = AVAudioConverter(from: format, to: OpusFormat.pcm)
            converterInput = format
        }
        guard let converter else { throw OpusCodecError.codecUnavailable }
        let ratio = OpusFormat.sampleRate / format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: OpusFormat.pcm, frameCapacity: capacity) else { return [] }
        let (status, error) = convertOnce(converter, to: out, from: buffer)
        if status == .error { throw OpusCodecError.conversionFailed(error?.localizedDescription ?? "resample failed") }
        return Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
    }
}

/// Peak level of a frame, for the live meters on both devices.
public func peakLevel(_ samples: [Float]) -> Float {
    samples.reduce(0) { max($0, abs($1)) }
}
