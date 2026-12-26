// "5 dB, 20 ms in, hold 400 ms, 1.5 s back." A short dip for another app's sound. It sits
// beside the reply dip in PlaybackGain. The deeper one is heard, never the sum. — Claude Opus 5.6
import Foundation
import Synchronization

public struct PlaybackDip: Equatable, Sendable {
    // Enough to clear space for a sound. An app can never use this to mute the music.
    public static let depths = 1...12
    public static let attacks = 5...250
    public static let holds = 0...3000
    public static let releases = 50...3000
    public var db, attackMs, holdMs, releaseMs: Int

    /// Give approved clients the host's real defaults and limits. A client only
    /// needs to send fields its user has changed. — GPT-6.3 Astra
    static var controls: [String: [String: Int]] {
        let profile = PlaybackDip()
        func field(_ value: Int, _ range: ClosedRange<Int>) -> [String: Int] {
            ["default": value, "min": range.lowerBound, "max": range.upperBound]
        }
        return ["db": field(profile.db, depths), "attackMs": field(profile.attackMs, attacks),
                "holdMs": field(profile.holdMs, holds), "releaseMs": field(profile.releaseMs, releases)]
    }

    public init(db: Int = 5, attackMs: Int = 20, holdMs: Int = 400, releaseMs: Int = 1500) {
        self.db = db
        self.attackMs = attackMs
        self.holdMs = holdMs
        self.releaseMs = releaseMs
    }

    var isValid: Bool {
        Self.depths.contains(db) && Self.attacks.contains(attackMs) &&
            Self.holds.contains(holdMs) && Self.releases.contains(releaseMs)
    }
    var length: UInt64 { UInt64(attackMs + holdMs + releaseMs) * 1_000_000 }
}

// One app's envelope. The control side publishes a whole shape in a single word, so the audio
// callback never waits or sees half an update. Only the callback moves the level. A repeated
// request continues from the level already playing and cannot click. — Claude Opus 5.6
final class DipLayer: @unchecked Sendable {
    // The sound has already started by now. Never lower the music late.
    static let patience: UInt64 = 250_000_000
    private static let ending: UInt64 = 1 << 40
    private let request = Atomic<UInt64>(0)
    private let issued = Atomic<UInt64>(0)
    private let begun = Atomic<Int>(0)
    private let rate: Double
    private let writers = NSLock()
    private var serial: UInt64 = 0

    private enum Phase { case idle, attack, hold, release }
    private var phase = Phase.idle
    private var seen: UInt64 = 0
    private var expires: UInt64 = 0
    private var level: Float = 1, from: Float = 1, target: Float = 1
    private var position = 0, attack = 1, hold = 0, release = 1

    init(rate: Double) { self.rate = rate }
    /// Dips the audio callback has started. A request on its own proves nothing.
    var applied: Int { begun.load(ordering: .acquiring) }

    // Both the service and a retiring engine can publish. Only those control
    // queues synchronize. The audio callback never waits. — GPT-6.3 Astra
    func start(_ dip: PlaybackDip, now: UInt64) {
        publish(UInt64(dip.db) | UInt64(dip.attackMs) << 8 | UInt64(dip.holdMs) << 16 | UInt64(dip.releaseMs) << 28, now)
    }
    func end(releaseMs: Int) { publish(UInt64(releaseMs) << 28 | Self.ending, 0) }
    private func publish(_ shape: UInt64, _ now: UInt64) {
        writers.lock()
        defer { writers.unlock() }
        serial = (serial + 1) & 0x7F_FFFF
        request.store(0, ordering: .releasing)
        issued.store(now, ordering: .releasing)
        request.store(shape | serial << 41, ordering: .releasing)
    }

    // Everything below runs in the audio callback. No locks or allocation.
    func begin(_ now: UInt64) -> Bool {
        // A sleeping or disconnected output may have consumed no frames for
        // seconds. Discard the old dip before playing the first buffer back.
        let expired = phase != .idle && now > expires
        if expired {
            level = 1
            phase = .idle
        }
        let next = request.load(ordering: .acquiring)
        if next != 0 && next != seen {
            let sent = issued.load(ordering: .acquiring)
            guard next == request.load(ordering: .acquiring) else { return expired || phase != .idle }
            seen = next
            let recovery = max(1, frames(next >> 28 & 0xFFF))
            if next & Self.ending != 0 {
                // Never slow down a release that is already nearly over.
                if phase == .attack || phase == .hold || (phase == .release && release - position > recovery) {
                    from = level
                    position = 0
                    release = recovery
                    phase = .release
                    // A cancel can ask for a longer release than the dip had left.
                    expires = now &+ (next >> 28 & 0xFFF) * 1_000_000 &+ Self.patience
                }
            } else if now <= sent &+ Self.patience {
                let duration = (next >> 8 & 0xFF) + (next >> 16 & 0xFFF) + (next >> 28 & 0xFFF)
                expires = now &+ duration * 1_000_000 &+ Self.patience
                from = level
                target = Float(pow(10, -Double(next & 0xFF) / 20))
                attack = max(1, frames(next >> 8 & 0xFF))
                hold = frames(next >> 16 & 0xFFF)
                release = recovery
                position = 0
                phase = .attack
                begun.wrappingAdd(1, ordering: .releasing)
            }
        }
        return expired || phase != .idle
    }

    func advance() -> Float {
        switch phase {
        case .idle:
            return 1
        case .attack:
            position += 1
            if position < attack {
                level = from + (target - from) * Self.ease(position, attack)
            } else {
                level = target
                from = target
                position = 0
                phase = hold > 0 ? .hold : .release
            }
        case .hold:
            position += 1
            if position >= hold {
                position = 0
                phase = .release
            }
        case .release:
            position += 1
            if position < release {
                level = from + (1 - from) * Self.ease(position, release)
            } else {
                level = 1
                phase = .idle
            }
        }
        return level
    }

    private func frames(_ milliseconds: UInt64) -> Int { Int(Double(milliseconds) * rate / 1000) }
    // A straight ramp has a corner at each end, which can tick on a 20 ms attack.
    private static func ease(_ position: Int, _ total: Int) -> Float {
        let x = Float(position) / Float(total)
        return x * x * (3 - 2 * x)
    }
}
