import Foundation

/// One 20 ms Opus frame from the phone's microphone, framed for the
/// paired, encrypted session (the session supplies confidentiality and
/// integrity; this only orders and bounds).
///
/// Layout, big-endian, 20-byte header:
///   0      u8   version (1)
///   1      u8   flags (bit 0: end of stream)
///   2..5   u32  stream generation (new on every explicit activation)
///   6..9   u32  sequence (per generation, from 0)
///   10..17 u64  timestamp in samples at 48 kHz since the generation began
///   18..19 u16  payload length
///   20...       Opus payload
public struct MicPacket: Equatable, Sendable {
    public static let version: UInt8 = 1
    public static let headerSize = 20
    public static let maxPayload = 1275 // largest legal Opus frame
    public static let sampleRate: Double = 48_000
    public static let frameSamples = 960 // 20 ms

    public var endOfStream: Bool
    public var generation: UInt32
    public var sequence: UInt32
    public var timestamp: UInt64
    public var payload: Data

    public init(endOfStream: Bool = false, generation: UInt32, sequence: UInt32, timestamp: UInt64, payload: Data) {
        self.endOfStream = endOfStream
        self.generation = generation
        self.sequence = sequence
        self.timestamp = timestamp
        self.payload = payload
    }

    public enum DecodeError: Error, Equatable, Sendable {
        case tooShort
        case unsupportedVersion(UInt8)
        case lengthMismatch
        case payloadTooLarge
    }

    public func encoded() throws -> Data {
        guard payload.count <= Self.maxPayload else { throw DecodeError.payloadTooLarge }
        var data = Data(capacity: Self.headerSize + payload.count)
        data.append(Self.version)
        data.append(endOfStream ? 1 : 0)
        data.appendBE(generation)
        data.appendBE(sequence)
        data.appendBE(timestamp)
        data.appendBE(UInt16(payload.count))
        data.append(payload)
        return data
    }

    public static func decode(_ data: Data) throws(DecodeError) -> MicPacket {
        let bytes = [UInt8](data)
        guard bytes.count >= headerSize else { throw .tooShort }
        guard bytes[0] == version else { throw .unsupportedVersion(bytes[0]) }
        let length = Int(UInt16(bytes[18]) << 8 | UInt16(bytes[19]))
        guard length <= maxPayload else { throw .payloadTooLarge }
        guard bytes.count == headerSize + length else { throw .lengthMismatch }
        return MicPacket(
            endOfStream: bytes[1] & 1 == 1,
            generation: bytes.be32(at: 2),
            sequence: bytes.be32(at: 6),
            timestamp: bytes.be64(at: 10),
            payload: Data(bytes[headerSize...])
        )
    }
}

extension Data {
    mutating func appendBE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}

extension Array where Element == UInt8 {
    func be32(at i: Int) -> UInt32 {
        (UInt32(self[i]) << 24) | (UInt32(self[i + 1]) << 16) | (UInt32(self[i + 2]) << 8) | UInt32(self[i + 3])
    }

    func be64(at i: Int) -> UInt64 {
        (UInt64(be32(at: i)) << 32) | UInt64(be32(at: i + 4))
    }
}
