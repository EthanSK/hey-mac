// What the running host has open right now. Core Audio can block the engine's queue for
// seconds while it opens an output, so a dip goes straight from here to the audio callback.
// Nothing here opens, mutes or replaces playback. — Claude Opus 5.6
import Foundation

/// What allowed apps need the host to keep ready.
public struct PlaybackDemand: Equatable {
    /// Keep one Spotify output open so a dip can start at once.
    public var dips = false
    /// Apps to measure. These taps never mute or replace playback.
    var levels = Set<AudioSource>()
    public init() {}
    var isEmpty: Bool { !dips && levels.isEmpty }
}

public final class PlaybackBoard: @unchecked Sendable {
    enum State: Equatable {
        case idle        // The app isn't playing.
        case connecting  // Its output is opening.
        case listening   // Playing, but no sound has reached this process yet.
        case ready
        case unavailable(String)
    }
    enum Outcome: Equatable { case started, full, waiting(State) }

    private final class Output {
        let buffer: PlaybackDelay
        var apps = [(id: String, until: UInt64)?](repeating: nil, count: PlaybackGain.appLimit)
        init(_ buffer: PlaybackDelay) { self.buffer = buffer }
    }
    private let lock = NSLock()
    private var outputs = [AudioSource: Output]()
    private var meters = [AudioSource: Bands]()
    private var states = [AudioSource: State]()
    private var earlier = 0
    private var observer: (() -> Void)?

    public init() {}

    private func locked<Value>(_ body: () -> Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// Called off the audio thread, without the lock, after a state changes.
    func observe(_ change: (() -> Void)?) { locked { observer = change } }

    // The engine reports what it opened and closed.
    func attach(_ source: AudioSource, output: PlaybackDelay?, levels: Bands) {
        locked {
            drop(source)
            outputs[source] = output.map(Output.init)
            meters[source] = levels
        }
        if output != nil { set(source, .ready) }
    }
    func detach(_ source: AudioSource) {
        locked {
            drop(source)
            meters[source] = nil
        }
    }
    private func drop(_ source: AudioSource) {
        earlier += outputs.removeValue(forKey: source)?.buffer.gain.appDips ?? 0
    }
    func set(_ source: AudioSource, _ state: State) {
        let notify: (() -> Void)? = locked {
            guard states[source] != state else { return nil }
            states[source] = state
            return observer
        }
        notify?()
    }
    func reset() {
        locked {
            for source in Array(outputs.keys) { drop(source) }
            meters = [:]
            states = [:]
        }
    }

    func state(_ source: AudioSource) -> State {
        locked {
            // A closing output can no longer play a dip, even if the engine hasn't said so yet.
            // Nor can a tap that only measures.
            if let output = outputs[source] { return output.buffer.failed ? .connecting : .ready }
            let state = states[source] ?? .idle
            return state == .ready ? .connecting : state
        }
    }

    // One layer for each app. A repeated request continues that app's own dip.
    func dip(_ source: AudioSource, _ dip: PlaybackDip, app: String,
             now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Outcome {
        let started: Outcome? = locked {
            guard let output = outputs[source], !output.buffer.failed else { return nil }
            guard let layer = output.apps.firstIndex(where: { $0?.id == app }) ??
                    output.apps.firstIndex(where: { $0 == nil || $0!.until <= now }) else { return .full }
            // A little over the length, for output buffers.
            output.apps[layer] = (app, now + dip.length + 100_000_000)
            output.buffer.gain.dip(dip, layer: layer, now: now)
            return .started
        }
        return started ?? .waiting(state(source))
    }
    func endDip(_ source: AudioSource, app: String, releaseMs: Int) {
        locked {
            guard let output = outputs[source], let layer = output.apps.firstIndex(where: { $0?.id == app }) else { return }
            output.buffer.gain.endDip(layer: layer, releaseMs: releaseMs)
        }
    }
    // Both come from the audio callback, never from the request.
    func reduction(_ source: AudioSource) -> Int {
        locked { outputs[source]?.buffer.gain.appReduction ?? 0 }
    }
    var dips: Int { locked { outputs.values.reduce(earlier) { $0 + $1.buffer.gain.appDips } } }

    func levels(_ source: AudioSource) -> [Double]? { locked { meters[source] }?.take() }
}
