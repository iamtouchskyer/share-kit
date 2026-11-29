import Foundation
import Testing
@testable import MobileCore

@Suite("VoiceKeyDecoder")
struct VoiceKeyDecoderTests {
    @Test func decodesTheSharedMask() {
        let key = "sk-test-key"
        let mask: [UInt8] = [0x5A, 0x13, 0xC7, 0x9E]
        let encoded = Data(key.utf8).enumerated().map { index, byte in
            byte ^ mask[index % mask.count]
        }
        let blob = Data(encoded).base64EncodedString()
        #expect(VoiceKeyDecoder.decode(blob) == key)
    }

    @Test func rejectsMissingOrEmptyInput() {
        #expect(VoiceKeyDecoder.decode(nil) == nil)
        #expect(VoiceKeyDecoder.decode("") == nil)
    }
}
