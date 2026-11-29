import Foundation

/// P0 (docs/P0-VOICE-KEY.md): the embedded DashScope key is stored as
/// XOR+base64 with one shared mask. Both apps must decode it identically.
public enum VoiceKeyDecoder {
    private static let mask: [UInt8] = [0x5A, 0x13, 0xC7, 0x9E]

    public static func decode(_ encoded: String?) -> String? {
        guard let encoded, let data = Data(base64Encoded: encoded) else { return nil }
        let decoded = data.enumerated().map { index, byte in
            byte ^ mask[index % mask.count]
        }
        let key = String(decoding: decoded, as: UTF8.self)
        return key.isEmpty ? nil : key
    }
}
