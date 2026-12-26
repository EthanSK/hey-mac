import AVFoundation
import Observation

/// Ethan's “ignore commands” means words from Codex coming back through the room.
/// Compare only a recognised phrase, never gate the mic on call presence or level.
/// Reuse the private Voice reference. Public app meters exclude Codex and don't
/// carry the waveform needed to separate two people speaking at once. — GPT-6.3 Astra
@MainActor @Observable final class CodexCommandEcho {
    static let preference = "ignoreCodexCommands"
    private(set) var call: String?
    private(set) var receiving = false
    @ObservationIgnored private var mic = History()
    @ObservationIgnored private var codex = History()
    @ObservationIgnored private var band = VideoSpeechBand()
    @ObservationIgnored private var inputRate = 0.0

    func follow(_ identifier: String?) {
        guard call != identifier else { return }
        call = identifier
        receiving = false
        codex = History()
        resetMicrophone()
    }

    private func resetMicrophone() {
        mic = History()
        band = VideoSpeechBand()
    }

    func reference(_ frame: VideoReplyFrame) {
        guard call != nil else { return }
        if frame.gap { codex = History() }
        guard !frame.left.isEmpty, frame.left.count == frame.right.count, frame.end.isFinite else {
            unavailable()
            return
        }
        let range = frame.left.indices
        let samples = PlaybackProjection.energy(frame.left, range) >= PlaybackProjection.energy(frame.right, range)
            ? frame.left : frame.right
        codex.append(samples, end: frame.end)
        if !receiving { receiving = true }
    }

    func unavailable() {
        // Preserve evidence for words already captured as the output went quiet.
        // A later stream starts a new history on the first tap discontinuity.
        if receiving { receiving = false }
    }

    func microphone(_ buffer: AVAudioPCMBuffer, end: Double, gap: Bool) {
        guard call != nil, let data = buffer.floatChannelData?[0] else { return }
        let rate = buffer.format.sampleRate
        guard rate.isFinite, rate >= Double(VideoSpeechDetector.rate) else { resetMicrophone(); return }
        if gap || inputRate != rate { resetMicrophone(); inputRate = rate }
        var samples = [Float]()
        samples.reserveCapacity(Int(Double(buffer.frameLength) * Self.rate / rate) + 1)
        for i in 0..<Int(buffer.frameLength) {
            if let value = band.append(data[i], rate: rate) { samples.append(value) }
        }
        mic.append(samples, end: end)
    }

    /// Use the physical word clock even when recognition finishes well after
    /// playback. Missing or unrelated evidence leaves normal commands alone. — GPT-6.3 Astra
    func matches(_ words: ClosedRange<Double>?) -> Bool {
        guard call != nil, let words, words.lowerBound.isFinite, words.upperBound.isFinite,
              words.upperBound - words.lowerBound <= 6,
              let end = mic.end, let replyEnd = codex.end,
              end >= words.upperBound - 0.12, replyEnd >= words.lowerBound - 3,
              end - words.upperBound <= 4 else { return false }
        let first = max(mic.start, words.lowerBound - 0.06)
        let last = min(end, max(words.upperBound + 0.04, words.lowerBound + 0.15))
        guard last - first >= 0.12, first <= words.lowerBound + 0.08 else { return false }
        let input = mic.slice(first, last)
        let earliest = max(codex.start, first - 3)
        let playback = codex.slice(earliest, last + 0.08)
        return Self.explained(input, by: playback, alignedAt: Int(((first - earliest) * Self.rate).rounded()))
    }

    nonisolated private static let rate = Double(VideoSpeechDetector.rate)

    /// Anchor the search on the strongest syllable. Other parts need to agree
    /// at the same delay. Any substantial independent voice keeps the command.
    /// Bound the work even for long custom phrases and AirPlay delays. — GPT-6.3 Astra
    nonisolated static func explained(_ input: [Float], by playback: [Float], alignedAt: Int) -> Bool {
        let n = VideoSpeechDetector.window
        guard input.count >= n + n / 2, playback.count >= n else { return false }
        let step = max(n / 2, (input.count - n) / 12)
        let windows = stride(from: 0, through: input.count - n, by: step).map { index in
            (offset: index, power: PlaybackProjection.energy(input, index..<(index + n)))
        }.sorted { $0.power > $1.power }
        guard let peak = windows.first, peak.power > Float(n) * 0.000001 else { return false }
        var path: Int?
        var matched = 0
        var energy: Float = 0, residual: Float = 0
        for part in windows where part.power >= peak.power * 0.04 {
            let expected = (path ?? alignedAt) + part.offset
            let low = max(0, expected - (path == nil ? 3 * VideoSpeechDetector.rate : 160))
            let high = min(playback.count - n, expected + (path == nil ? n : 160))
            guard low <= high else { return false }
            let sample = Array(input[part.offset..<(part.offset + n)])
            let fit = PlaybackProjection.fit(sample, playback, second: nil, train: n,
                search: low...high, back: 320, ahead: 320, paths: 5, minimum: 0.12, floor: 0.065)
            let remaining = fit.map { PlaybackProjection.energy($0.rest, $0.rest.indices) } ?? part.power
            if remaining > max(peak.power * 0.018, part.power * 0.26) { return false }
            if let fit, remaining < part.power * 0.48 {
                if path == nil { path = fit.index - part.offset }
                matched += 1
            }
            energy += part.power
            residual += remaining
        }
        return matched >= 2 && residual <= energy * 0.125
    }

    /// Short in-memory histories on one clock. Never join across missing audio.
    /// Trim in chunks so capturing a buffer doesn't shift the history. — GPT-6.3 Astra
    private struct History {
        var samples = [Float]()
        var end: Double?
        var start: Double { (end ?? 0) - Double(samples.count) / rate }
        mutating func append(_ values: [Float], end time: Double) {
            guard time.isFinite, !values.isEmpty else { return }
            if let end, time <= end || abs(time - end - Double(values.count) / rate) > 0.12 {
                samples.removeAll(keepingCapacity: true)
            }
            samples += values
            end = time
            if samples.count > VideoSpeechDetector.rate * 14 {
                samples.removeFirst(samples.count - VideoSpeechDetector.rate * 13)
            }
        }
        func slice(_ from: Double, _ to: Double) -> [Float] {
            guard from < to, let end, from < end, to > start else { return [] }
            let low = Int(((max(start, from) - start) * rate).rounded())
            let high = min(samples.count, Int(((min(to, end) - start) * rate).rounded()))
            return low < high ? Array(samples[low..<high]) : []
        }
    }
}
