import AVFoundation
import XCTest
@testable import HelloChat

@MainActor final class CodexCommandEchoTests: XCTestCase {
    // Two independent repeatable sources. Delayed copies model a speaker,
    // reflections, then the separate microphone in the same room.
    static func samples(_ seed: UInt32, count: Int) -> [Float] {
        var state = seed, filtered: Float = 0
        return (0..<count).map { _ in
            state = 1664525 &* state &+ 1013904223
            filtered = 0.7 * filtered + Float(Int32(bitPattern: state)) * 1e-10
            return filtered
        }
    }

    static func feed(_ echo: CodexCommandEcho, end: Double, delay: Int = 720,
                     user: Float = 0, gap: Bool = false) throws {
        let count = 32000
        let speech = samples(342, count: count), noise = samples(121, count: count)
        var band = VideoSpeechBand()
        let playback = speech.compactMap { band.append($0, rate: 8000) }
        echo.reference(VideoReplyFrame(left: [Float](repeating: 0, count: count),
                                       right: playback, gap: gap, end: end))
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
        buffer.frameLength = buffer.frameCapacity
        let mic = try XCTUnwrap(buffer.floatChannelData?[0])
        for i in 0..<count {
            let j = i - delay
            let direct = j >= 0 ? speech[j] : 0
            let reflection = j >= 105 ? speech[j-105] : 0
            mic[i] = 0.24 * direct + 0.09 * reflection + (0.008 + user) * noise[i]
        }
        echo.microphone(buffer, end: end, gap: gap)
    }

    func testRoomPlaybackAtPhysicalWordTimeAndLateRecognition() async throws {
        for delay in [0, 560, 3100, 12640, 20400] {
            let echo = CodexCommandEcho()
            echo.follow("active")
            try Self.feed(echo, end: 105, delay: delay)
            XCTAssertTrue(echo.matches(104.1...104.6), "delay \(delay)")
            echo.unavailable()
            XCTAssertTrue(echo.matches(104.1...104.6))
            XCTAssertFalse(echo.matches(105.3...105.55))
            XCTAssertFalse(echo.matches(nil))
            echo.follow("other")
            XCTAssertFalse(echo.matches(104.1...104.6))
        }
    }

    func testOverlapHeadphonesGapsAndStaleFramesLetUserThrough() async throws {
        let echo = CodexCommandEcho()
        try Self.feed(echo, end: 104)
        XCTAssertFalse(echo.matches(103...103.9))
        echo.follow("active")
        for (index, gain) in [Float(0.21), 1, 0].enumerated() {
            let time = 108 + 4 * Double(index)
            try Self.feed(echo, end: time, user: gain)
            XCTAssertEqual(echo.matches((time-1)...(time-0.1)), gain == 0)
        }
        XCTAssertFalse(echo.matches(110...110.8))
        try Self.feed(echo, end: 120, gap: true)
        XCTAssertFalse(echo.matches(115.1...115.9))
        XCTAssertFalse(CodexCommandEcho.explained(Self.samples(33, count: 3200),
            by: [Float](repeating: 0, count: 16000), alignedAt: 4300))
        XCTAssertFalse(CodexCommandEcho.explained(Self.samples(33, count: 3200),
            by: Self.samples(75, count: 16000), alignedAt: 4300))
    }
}
