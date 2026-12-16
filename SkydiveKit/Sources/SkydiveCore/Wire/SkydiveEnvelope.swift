import Foundation

/// How Skydive messages ride inside MeowDisplay's JSON control channel.
///
/// Two upstream message types are added, both ignored by an unmodified peer
/// (it logs an unknown type once and drops it):
///
///   {"type":"skydive","m":{…SkydiveControl…}}     control, either direction
///   {"type":"skydiveMic","p":"<base64 MicPacket>"} phone → Mac, 50 per second while talking
///
/// The Mac accepts both only from an admitted (paired and accepted) session,
/// through the same gate as every other input message.
public enum SkydiveEnvelope {
    public static let controlType = "skydive"
    public static let micType = "skydiveMic"
    /// Largest base64 mic field accepted: header plus the largest legal Opus frame.
    public static let maxMicField = ((MicPacket.headerSize + MicPacket.maxPayload + 2) / 3) * 4

    public static func wrap(_ control: SkydiveControl) -> [String: Any]? {
        guard let data = try? control.encoded(),
              let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return ["type": controlType, "m": object]
    }

    public static func unwrap(_ message: [String: Any]) -> SkydiveControl? {
        guard message["type"] as? String == controlType, let body = message["m"],
              JSONSerialization.isValidJSONObject(body),
              let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        return try? SkydiveControl.decode(data)
    }

    public static func micMessage(_ packet: MicPacket) -> [String: Any]? {
        guard let data = try? packet.encoded() else { return nil }
        return ["type": micType, "p": data.base64EncodedString()]
    }

    /// For a packet already encoded by the capture path.
    public static func micMessage(encoded data: Data) -> [String: Any] {
        ["type": micType, "p": data.base64EncodedString()]
    }

    public static func micPacket(_ message: [String: Any]) -> MicPacket? {
        guard message["type"] as? String == micType, let field = message["p"] as? String,
              field.utf8.count <= maxMicField, let data = Data(base64Encoded: field) else { return nil }
        return try? MicPacket.decode(data)
    }
}
