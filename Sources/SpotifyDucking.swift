// “Only while Codex is speaking” is a Soundpost setting. Hey Mac is a client.
// Keep the separate whole-call volume limit local and restore it before switching.
import Foundation
import Combine
import SoundpostClient

@MainActor final class SpotifyDucking: ObservableObject {
    private weak var model: GateModel?
    @Published private(set) var changing = false
    @Published private(set) var problem: String?
    @Published private(set) var limitSuspended = false
    @Published private(set) var enabled = false
    @Published private(set) var amount = 12
    @Published private var ready = false
    @Published private var reduction = 0.0
    private var active: VoiceCallObservation?
    private var watch: Task<Void, Never>?
    private var generation = 0
    var exchange: ([String:Any],Double) async -> [String:Any] = { fields, timeout in
        await Task.detached {
            (try? PlaybackClient(timeout: timeout).exchange("settings", fields)) ?? [:]
        }.value
    }
    init(_ model: GateModel) { self.model = model }
    var canEdit: Bool { ready && !changing }
    var canEnableLimit: Bool { !changing && !limitSuspended && !enabled }
    var explanation: String {
        if changing { return "Updating Spotify playback…" }
        if let problem { return problem }
        if !ready { return "Open Soundpost to check Spotify playback." }
        if reduction > 0 { return "Soundpost is lowering Spotify by \(Int(reduction.rounded())) dB." }
        return enabled ? "Soundpost listens for Codex replies during Voice." : "Turning this on switches off the call limit."
    }
    func configure() {
        guard let model else { return }
        if !model.lowerSpotifyDuringChat { stop() }
        limitSuspended = enabled && model.lowerSpotifyDuringChat
        model.spotifyVolume.setEnabled(model.lowerSpotifyDuringChat && !limitSuspended)
    }
    func stop() { watch?.cancel(); watch = nil; active = nil }
    func shutdown() { stop(); generation += 1 }
    func observe(_ state: VoiceCallObservation) {
        guard let model, model.lowerSpotifyDuringChat else { return }
        if state.presence != .active {
            stop()
            model.spotifyVolume.observe(state)
            return
        }
        active = state
        guard watch == nil else { return }
        watch = Task { [weak self] in
            while !Task.isCancelled {
                guard self?.active != nil else { return }
                _ = await self?.status(before: Date().timeIntervalSince1970 + 1)
                guard !Task.isCancelled else { return }
                if let self, !self.limitSuspended, let current = self.active {
                    self.model?.spotifyVolume.observe(current)
                }
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
    }
    private func request(_ fields: [String:Any], before deadline: Double) async -> HControlOutcome {
        let remaining = deadline - Date().timeIntervalSince1970
        guard !Task.isCancelled, remaining > 0 else { return .init(.conflict) }
        let token = generation
        let response = await exchange(fields, min(0.4, remaining))
        guard token == generation, !Task.isCancelled else { return .init(.conflict) }
        guard response["ok"] as? Bool == true, let on = response["enabled"] as? Bool,
              let db = response["db"] as? Int, (3...24).contains(db) else {
            ready = false
            switch response["state"] as? String {
            case "approval", "denied": problem = "Allow Hey Mac to change Spotify reply settings in Soundpost."
            case "off": problem = "Turn on Allow app connections in Soundpost."
            default: problem = "Open Soundpost to use this setting."
            }
            return .init(.unavailable, message: problem)
        }
        amount = db
        enabled = on
        problem = nil
        ready = true
        reduction = response["reductionDb"] as? Double ?? 0
        if model?.lowerSpotifyDuringChat == true && limitSuspended != on { configure() }
        return .init(.confirmed, ["enabled": on, "amountDb": db, "state": on ? (reduction > 0 ? "ducking" : "ready") : "off",
                                  "reason": "", "reductionDb": reduction, "host": "Soundpost"])
    }
    func status(before deadline: Double) async -> HControlOutcome {
        guard !changing else { return .init(.conflict) }
        return await request([:], before: deadline)
    }
    func setApps(_ on: Bool, before deadline: Double = Date().timeIntervalSince1970 + 8) async -> HControlOutcome {
        .init(.unavailable, message: "Manage app connections in Soundpost.")
    }
    @discardableResult
    func set(_ requested: Bool?, amount requestedAmount: Int? = nil, before deadline: Double = Date().timeIntervalSince1970 + 8) async -> HControlOutcome {
        guard let model, !model.quitting, !changing else { return .init(.conflict) }
        guard requested != nil || requestedAmount != nil, requestedAmount.map((3...24).contains) != false else { return .init(.invalid) }
        changing = true
        generation += 1
        defer { changing = false }
        let check = await request([:], before: deadline)
        guard check.state == .confirmed else { return check }
        if requested == true {
            if model.lowerSpotifyDuringChat { model.lowerSpotifyDuringChat = false }
            guard await model.spotifyVolume.readyForDucking() else {
                return .init(.unavailable, message: "Check the previous Spotify volume limit.")
            }
        }
        guard !model.quitting else { return .init(.conflict) }
        var fields: [String:Any] = [:]
        if let requested { fields["enabled"] = requested }
        if let requestedAmount { fields["db"] = requestedAmount }
        return await request(fields, before: deadline)
    }
}
