// “Only while Codex is speaking.” Lights Action owns the switch, detection,
// attenuation and recovery. Hey Mac only arbitrates its old Spotify ceiling. — GPT-6.3 Astra
import Foundation
import Combine

@MainActor final class SpotifyDucking: ObservableObject {
    private weak var model: GateModel?
    @Published private(set) var changing = false
    @Published private(set) var problem: String?
    private var checkedOwner: pid_t?
    private var watch: Task<Void, Never>?
    private var active: VoiceCallObservation?
    // A missing or replaced companion cannot prove a previous handoff ended.
    // This interlock is transient and never supplies the switch's displayed value.
    @Published private(set) var limitSuspended = false

    init(_ model: GateModel) {
        self.model = model
        bind()
    }

    func bind() {
        model?.lumaBeat.onSpotifyDucking = { [weak self] enabled in
            guard let self, let model = self.model, !model.quitting else { return }
            if !self.changing { self.problem = nil }
            if enabled && !self.limitSuspended {
                self.limitSuspended = true
                if model.lowerSpotifyDuringChat { model.spotifyVolume.setEnabled(false) }
            } else if !enabled && self.active == nil && self.limitSuspended {
                self.limitSuspended = false
                if model.lowerSpotifyDuringChat { model.spotifyVolume.setEnabled(true) }
            } else if !enabled, let active = self.active, self.watch == nil, !self.limitSuspended {
                // Lights Action launched part-way through a capped call.
                self.observe(active)
            }
        }
    }

    var canEnableLimit: Bool {
        guard let bridge = model?.lumaBeat, !changing, !limitSuspended else { return false }
        return bridge.instance == nil || (bridge.currentReport != nil && bridge.currentReport?.spotifyDucking != true)
    }

    func configure() {
        guard let model else { return }
        stop()
        if model.lumaBeat.currentReport?.spotifyDucking == true { limitSuspended = true }
        model.spotifyVolume.setEnabled(model.lowerSpotifyDuringChat && !limitSuspended)
    }

    func stop() {
        watch?.cancel()
        watch = nil
        checkedOwner = nil
        active = nil
    }

    // Check ownership before the first automatic cap, even if the Settings
    // window has never opened. Only legacy users in a call need further checks
    // for changes made directly in Lights Action.
    func observe(_ state: VoiceCallObservation) {
        guard let model, model.lowerSpotifyDuringChat else { return }
        guard state.presence == .active else {
            stop()
            model.spotifyVolume.observe(state)
            if state.presence == .inactive, limitSuspended, model.lumaBeat.currentReport?.spotifyDucking == false {
                limitSuspended = false
                model.spotifyVolume.setEnabled(true)
            }
            return
        }
        let same = active != nil && state.callIdentifier == active?.callIdentifier
        active = state
        guard model.lumaBeat.instance != nil else {
            watch?.cancel()
            watch = nil
            if !limitSuspended { model.spotifyVolume.observe(state) }
            return
        }
        if same && watch != nil {
            if checkedOwner == model.lumaBeat.instance && !limitSuspended { model.spotifyVolume.observe(state) }
            return
        }
        checkedOwner = nil
        watch?.cancel()
        watch = Task { @MainActor [weak self, weak model] in
            while !Task.isCancelled {
                guard let bridge = model?.lumaBeat, let pid = bridge.instance, self?.active != nil else {
                    self?.watch = nil
                    return
                }
                let result = await bridge.statusForSpeech(before: Date().timeIntervalSince1970 + 3)
                guard !Task.isCancelled, let state = self?.active, model?.quitting == false,
                      self?.limitSuspended == false else { return }
                if result.state == .confirmed, let report = bridge.currentReport, report.spotifyDucking != true {
                    if self?.checkedOwner != pid {
                        self?.checkedOwner = pid
                        model?.spotifyVolume.observe(state)
                    }
                    // Older releases cannot enable ducking in this process.
                    if report.spotifyDucking == nil { self?.watch = nil; return }
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    @discardableResult
    func set(_ enabled: Bool, before deadline: Double = Date().timeIntervalSince1970 + 8) async -> HControlOutcome {
        guard let model, !model.quitting, !changing else { return .init(.conflict, message: "Spotify settings are changing.") }
        let bridge = model.lumaBeat
        guard let pid = bridge.instance else { return .init(.unavailable, message: "Open Lights Action to change this setting.") }
        changing = true
        problem = nil
        defer { changing = false }
        func failed(_ outcome: HControlOutcome) -> HControlOutcome {
            problem = outcome.message ?? "Check Spotify volume in Lights Action."
            return outcome
        }
        // A supported switch may have been visible just before a connection
        // failed. Once selected, even a failed refresh must leave the cap off.
        if enabled, bridge.currentReport?.supportsDucking == true, model.lowerSpotifyDuringChat,
           deadline > Date().timeIntervalSince1970, !Task.isCancelled {
            model.lowerSpotifyDuringChat = false
        }
        let read = await bridge.statusForSpeech(before: deadline)
        guard read.state == .confirmed else { return failed(read) }
        guard bridge.currentReport?.supportsDucking == true, let current = bridge.currentReport?.spotifyDucking else {
            return failed(.init(.unavailable, message: "Update Lights Action to use this setting."))
        }
        func valid() -> Bool {
            !Task.isCancelled && !model.quitting && bridge.instance == pid &&
                bridge.currentReport?.spotifyDucking == current && Date().timeIntervalSince1970 < deadline
        }
        let conflict = HControlOutcome(.conflict, message: "Settings changed. Check Lights Action.")
        guard valid() else { return failed(conflict) }
        if enabled {
            // Retire the competing mode first. An uncertain write, disconnection
            // or later restart must never reinstate it. Keep the saved maximum.
            if model.lowerSpotifyDuringChat { model.lowerSpotifyDuringChat = false }
            guard await model.spotifyVolume.readyForDucking() else {
                return failed(.init(.unavailable, message: "Check Spotify volume. The previous limit may still apply."))
            }
        }
        guard valid(), !enabled || !model.lowerSpotifyDuringChat else { return failed(conflict) }
        if current == enabled { return read }
        let result = await bridge.update(["spotifyDucking": enabled], before: deadline)
        guard result.state == .confirmed, bridge.instance == pid, bridge.currentReport?.spotifyDucking == enabled else {
            return failed(result.state == .confirmed ? .init(.unknown, message: "Check Spotify volume in Lights Action.") : result)
        }
        return result
    }
}
