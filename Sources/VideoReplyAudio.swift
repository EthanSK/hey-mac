import SoundpostClient
import Combine
import CoreAudio
import Foundation
import os

// Ethan's “while Codex speaks” follows speech in Codex's own output during
// a confirmed call. Never take a reply signal from the Mac mix. — GPT-6.3 Astra
protocol VideoReplyReading: Sendable {
    func sample(quietMilliseconds: Int, detectSpeech: Bool, needReference: Bool) async -> (VideoReplyObservation, VideoReplyFrame?)
}

struct VideoReplyFrame: Sendable {
    let left: [Float], right: [Float]
    let gap: Bool
    let end: Double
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

// The activity feed cannot compare waveforms. Only the optional local
// echo matcher needs the reference samples, which stay inside Hey Mac.
actor VideoReplyAudio: VideoReplyReading {
    typealias Subscribe = @Sendable (@escaping @Sendable ([String: Any]) -> Void) -> AnyCancellable
    private let subscribe: Subscribe
    private let findHelper: @Sendable () -> AudioObjectID?

    // Only “Pause video while Codex speaks” needs speaking status. A new
    // subscription owns fresh state so late frames from the previous one
    // cannot bring back a pause after the switch is turned on again. — GPT-6.3 Astra
    private struct Activity {
        let signal = OSAllocatedUnfairLock(initialState: ReplySignal())
        let subscription: AnyCancellable

        init(_ subscribe: Subscribe) {
            subscription = subscribe { [signal] frame in
                signal.withLock { $0.accept(frame) }
            }
        }
    }

    private var activity: Activity?
    private var tap: VideoSpeechTap?
    private var helper: AudioObjectID?
    private var nextCheck = 0.0
    private var lastFrame = 0.0
    private var detector = VideoReplyDetector()

    init(findHelper: @escaping @Sendable () -> AudioObjectID? = { VideoReplyAudio.audioHelper() },
         subscribe: @escaping Subscribe = { receive in
             let feed = PlaybackFeed(operation: "activity", options: [:], receive: receive)
             return AnyCancellable { feed.cancel() }
         }) {
        self.findHelper = findHelper
        self.subscribe = subscribe
    }

    static func audioHelper() -> AudioObjectID? {
        guard let app = VoiceBridge.currentApplication(), let path = app.bundleURL?.path else { return nil }
        let pid = app.processIdentifier
        let matches = VoiceClarityDiscovery.voiceHelpers(codexPID: pid, codexBundlePath: path,
            processes: VoiceClarityHAL.processes(codexPID: pid, spotifyPID: nil))
        guard matches.count == 1, let process = matches.first, process.object != kAudioObjectUnknown else { return nil }
        return process.object
    }

    func sample(quietMilliseconds: Int, detectSpeech: Bool, needReference: Bool) -> (VideoReplyObservation, VideoReplyFrame?) {
        guard !Task.isCancelled else { return (.unavailable, nil) }
        if detectSpeech {
            if activity == nil { activity = Activity(subscribe) }
        } else {
            activity = nil
        }
        let shared = activity?.signal.withLock {
            $0.value(at: ProcessInfo.processInfo.systemUptime, quietMilliseconds: quietMilliseconds)
        } ?? .unavailable
        guard needReference else {
            if tap != nil { tap=nil; helper=nil; detector.interrupt(); nextCheck=0 }
            return (detectSpeech ? shared : .collecting,nil)
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now >= nextCheck {
            let current = findHelper()
            if current != helper {
                tap = nil
                helper = current
                detector.interrupt()
            }
            if let current, tap == nil, !Task.isCancelled {
                let input = VideoSpeechTap()
                if input.start(.codex(current)) {
                    tap = input
                    lastFrame = now
                }
            }
            nextCheck = now + (tap == nil ? 2 : 1)
        }
        guard let tap else { return (detectSpeech ? shared : .unavailable, nil) }
        if let frame = tap.reference.takeReply() {
            lastFrame = now
            guard detectSpeech else { detector.interrupt(); return (.collecting, frame) }
            if shared != .unavailable { detector.interrupt(); return (shared,frame) }
            let value = detector.consume((frame.left, frame.right, frame.gap), quietMilliseconds: quietMilliseconds)
            return (value, frame)
        }
        guard now - lastFrame > 0.3 else { return (.collecting, nil) }
        self.tap = nil
        detector.interrupt()
        return (.unavailable, nil)
    }
}
