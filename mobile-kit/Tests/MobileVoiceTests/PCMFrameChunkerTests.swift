import Foundation
import Testing
@testable import MobileVoice

@Suite("PCMFrameChunker")
struct PCMFrameChunkerTests {
    @Test func framesAreWholeAndTheTailIsDrained() {
        var chunker = PCMFrameChunker()
        let frames = chunker.append(Data(repeating: 1, count: 6_000))
        #expect(frames.count == 1)
        #expect(frames[0].count == 3_200)
        let tail = chunker.drain()
        #expect(tail?.count == 2_800, "the final syllable lives in the sub-frame tail")
        #expect(chunker.drain() == nil)
    }

    @Test func anExactMultipleHasNoTail() {
        var chunker = PCMFrameChunker()
        let frames = chunker.append(Data(repeating: 2, count: 6_400))
        #expect(frames.count == 2)
        #expect(chunker.drain() == nil)
    }
}
