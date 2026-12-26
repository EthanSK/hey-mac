import SoundpostClient
import Foundation

// Ethan's “while Codex speaks” follows speech in Codex's own output during
// a confirmed call. Never take a reply signal from the Mac mix. — GPT-6.3 Astra
protocol VideoReplyReading: Sendable {
    func read(quietMilliseconds: Int) async -> VideoReplyObservation
}

enum VideoReplyObservation: Sendable, Equatable {
    case unavailable, collecting, speaking, quiet
}

struct VideoReplyDetector {
    private var detector = VideoSpeechDetector()
    private var left = [Float]()
    private var right = [Float]()

    mutating func interrupt() {
        left.removeAll(keepingCapacity: true)
        right.removeAll(keepingCapacity: true)
        detector.discontinuity()
    }

    mutating func consume(_ audio: (left: [Float], right: [Float], gap: Bool),
                          quietMilliseconds: Int) -> VideoReplyObservation {
        if audio.gap { interrupt() }
        guard audio.left.count == audio.right.count else { interrupt(); return .unavailable }
        detector.quietMilliseconds = quietMilliseconds
        left += audio.left
        right += audio.right
        var result = VideoReplyObservation.collecting
        while left.count >= VideoSpeechDetector.window {
            let range = 0..<VideoSpeechDetector.window
            let louder = PlaybackProjection.energy(left, range) >= PlaybackProjection.energy(right, range) ? left : right
            let active = detector.observe(Array(louder[range]), left: [], right: [])
            result = active ? .speaking : .quiet
            left.removeFirst(VideoSpeechDetector.hop)
            right.removeFirst(VideoSpeechDetector.hop)
        }
        return result
    }
}

// A missing hook is not quiet. Never create another Codex tap for a video.
struct ReplySignal {
    private var at: Double?
    private var lastSpoken: Double?
    private var speaking = false
    mutating func accept(_ frame: [String:Any]) {
        guard frame["event"] as? String == "activity", frame["call"] as? Bool == true,
              frame["available"] as? Bool == true, let stamp = frame["at"] as? Double,
              let active = frame["speaking"] as? Bool else { self = Self(); return }
        at = stamp
        if active || speaking { lastSpoken = stamp }
        speaking = active
    }
    func value(at now: Double, quietMilliseconds: Int) -> VideoReplyObservation {
        guard let at, (0...1.2).contains(now - at) else { return .unavailable }
        if speaking || lastSpoken.map({ now - $0 < Double(quietMilliseconds)/1000 }) == true { return .speaking }
        return .quiet
    }
}

actor VideoReplyAudio: VideoReplyReading {
    private var feed: PlaybackFeed?
    private var signal = ReplySignal()
    private func update(_ frame: [String:Any]) {
        signal.accept(frame)
    }
    func read(quietMilliseconds: Int) -> VideoReplyObservation {
        guard !Task.isCancelled else { return .unavailable }
        if feed == nil {
            feed = PlaybackFeed(operation: "activity", options: [:]) { [weak self] frame in
                Task { await self?.update(frame) }
            }
        }
        return signal.value(at: ProcessInfo.processInfo.systemUptime, quietMilliseconds: quietMilliseconds)
    }
}
