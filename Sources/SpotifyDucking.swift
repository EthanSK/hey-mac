// "Only while Codex is speaking." The running audio host owns the shared preference and output.
import Foundation
import Combine
import ReplyPlayback

@MainActor final class SpotifyDucking: ObservableObject {
    private weak var model: GateModel?
    @Published private(set) var changing = false
    @Published private(set) var problem: String?
    @Published private(set) var changingApps = false
    @Published private(set) var appsProblem: String?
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

    private var builtin: StandaloneReplyPlayback?

    func startBuiltin(_ supplied: StandaloneReplyPlayback? = nil) {
        if builtin == nil {
            let controller = supplied ?? StandaloneReplyPlayback()
            controller.preparePlayback = { [weak self] in
                guard let self, let model = self.model, !model.quitting else { return false }
                self.suspendLimit()
                return await model.spotifyVolume.readyForDucking()
            }
            builtin = controller
            controller.changed = { [weak self, weak controller] in
                guard let self, let controller else { return }
                if self.model?.lumaBeat.instance == nil, controller.settings.enabled {
                    self.suspendLimit()
                }
                self.objectWillChange.send()
            }
        }
        builtin?.start()
        if builtin?.settings.enabled == true { suspendLimit() }
    }

    private func suspendLimit() {
        guard !limitSuspended else { return }
        limitSuspended = true
        if model?.lowerSpotifyDuringChat == true { model?.spotifyVolume.setEnabled(false) }
    }

    func shutdown() { stop(); builtin?.stop() }

    var enabled: Bool { model?.lumaBeat.instance == nil ? builtin?.settings.enabled == true : model?.lumaBeat.currentReport?.spotifyDucking == true }
    var amount: Int { model?.lumaBeat.instance == nil ? builtin?.settings.amount ?? 12 : model?.lumaBeat.currentReport?.spotifyDuckingDb ?? 12 }
    var canEdit: Bool {
        guard !changing, !changingApps else { return false }
        if model?.lumaBeat.instance != nil { return model?.lumaBeat.currentReport?.supportsDucking == true }
        return builtinReady
    }
    private var builtinReady: Bool {
        builtin != nil && builtin?.reason != "older" && builtin?.reason != "storage" && builtin?.reason != "handoff"
    }

    private var currentState: String {
        if model?.lumaBeat.instance != nil { return model?.lumaBeat.currentReport?.spotifyDuckingState ?? "unavailable" }
        return builtin?.state ?? "unavailable"
    }
    private var currentReason: String {
        if model?.lumaBeat.instance != nil { return model?.lumaBeat.currentReport?.spotifyDuckingReason ?? "" }
        return builtin?.reason ?? ""
    }
    var explanation: String {
        if changing { return "Updating Spotify playback…" }
        if let problem { return problem }
        switch currentReason {
        case "older": return "Update your older Lights Action app to let Hey Mac safely take over when it closes."
        case "limit": return "Check the previous Spotify volume limit before lowering replies."
        case "handoff": return "Waiting for the other app to release Spotify."
        case "accessibility": return "Allow Accessibility so Hey Mac can check for an active Codex Voice call."
        case "route": return "Play Spotify and Codex on the same Mac output."
        case "access": return "Check system audio recording access in Privacy & Security."
        default: break
        }
        switch currentState {
        case "ducking":
            let db = model?.lumaBeat.instance == nil ? builtin?.reduction : model?.lumaBeat.currentReport?.spotifyDuckingReductionDb
            return "Lowering Spotify by \(Int((db ?? 0).rounded())) dB for a Codex reply."
        case "off": return "Keep your usual volume between replies. Turning this on switches off the call limit."
        case "ready": return currentReason == "call" ? "Ready for a Codex Voice call." : "Listening for a Codex reply."
        case "waiting": return "Checking Spotify playback…"
        default: return "Spotify lowering is unavailable. Check the audio output and permissions."
        }
    }

    func status(before deadline: Double) async -> HControlOutcome {
        if let bridge = model?.lumaBeat, bridge.instance != nil {
            let read = await bridge.statusForSpeech(before: deadline)
            guard read.state == .confirmed, bridge.currentReport?.supportsDucking == true else {
                return .init(.unavailable, message: "Couldn’t verify the running audio controller.")
            }
        } else { builtin?.refresh() }
        guard builtin != nil || model?.lumaBeat.currentReport?.supportsDucking == true else {
            return .init(.unavailable, message: "Spotify playback isn’t ready.")
        }
        let reduction = model?.lumaBeat.instance == nil ? builtin?.reduction : model?.lumaBeat.currentReport?.spotifyDuckingReductionDb
        return .init(.confirmed, ["enabled": enabled, "amountDb": amount, "state": currentState,
                                  "reason": currentReason, "reductionDb": reduction ?? 0, "otherApps": appsSummary])
    }

    // MARK: Other apps

    // "You set it up once, and then different apps integrate with it." One shared switch, whichever
    // app is running the service. It never touches the reply dip or the call limit. — Claude Opus 5.6
    private var companionReport: LumaBeatReport? { model?.lumaBeat.currentReport }
    private var companion: Bool { model?.lumaBeat.instance != nil }
    var appsEnabled: Bool { companion ? companionReport?.appDucking == true : builtin?.settings.apps == true }
    var canEditApps: Bool {
        guard !changing, !changingApps else { return false }
        return companion ? companionReport?.appDucking != nil : builtinReady
    }
    /// Each app is allowed in the app running the service. Lights Action shows its own list.
    var appRows: [PlaybackApp] { companion ? [] : builtin?.apps.apps ?? [] }
    var appsExplanation: String {
        if changingApps { return "Updating Spotify playback…" }
        if let appsProblem { return appsProblem }
        if companion {
            guard let report = companionReport else { return "Checking Lights Action…" }
            guard let on = report.appDucking else { return "Update Lights Action to use this." }
            let text = PlaybackService.Report.explanation(
                state: report.appDuckingState ?? (on ? "unavailable" : "off"), reason: report.appDuckingReason ?? "",
                reductionDb: report.appDuckingReductionDb ?? 0, app: report.appDuckingApp ?? "An app", host: "Lights Action")
            return on ? text + " Choose which apps in Lights Action." : text
        }
        guard builtinReady, let builtin else { return explanation }
        guard builtin.settings.apps == builtin.apps.enabled else { return "Checking Spotify playback…" }
        let report = builtin.apps
        return PlaybackService.Report.explanation(state: report.state, reason: report.reason,
                                                  reductionDb: report.reductionDb, app: report.app, host: "Hey Mac")
    }
    private var appsSummary: [String: Any] {
        guard companion else {
            let report = builtin?.apps ?? .init()
            return ["enabled": appsEnabled, "state": report.state, "reason": report.reason, "reductionDb": report.reductionDb,
                    "app": report.app, "dips": report.dips, "apps": report.apps.map(\.summary), "host": "Hey Mac"]
        }
        guard let report = companionReport, let on = report.appDucking else {
            return ["enabled": false, "state": "unavailable", "reason": "older", "host": "Lights Action"]
        }
        let apps = (report.appDuckingApps ?? []).map { app in
            ["id": app.id, "name": app.name, "lowerSpotify": app.lowerSpotify, "soundLevels": app.soundLevels].compactMapValues { $0 }
        }
        return ["enabled": on, "state": report.appDuckingState ?? "unavailable", "reason": report.appDuckingReason ?? "",
                "reductionDb": report.appDuckingReductionDb ?? 0, "app": report.appDuckingApp ?? "",
                "dips": report.appDuckingDips ?? 0, "apps": apps, "host": "Lights Action"]
    }
    func choose(_ app: PlaybackApp, _ permission: PlaybackPermission, _ allowed: Bool) { builtin?.choose(app, permission, allowed) }
    func forget(_ app: PlaybackApp) { builtin?.forget(app) }

    @discardableResult
    func setApps(_ on: Bool, before deadline: Double = Date().timeIntervalSince1970 + 8) async -> HControlOutcome {
        guard let model, !model.quitting, !changing, !changingApps else { return .init(.conflict, message: "Spotify settings are changing.") }
        changingApps = true
        appsProblem = nil
        defer { changingApps = false }
        func failed(_ outcome: HControlOutcome) -> HControlOutcome {
            appsProblem = outcome.message ?? "Couldn’t change this setting."
            return outcome
        }
        let bridge = model.lumaBeat
        guard let pid = bridge.instance else {
            guard let builtin, builtinReady else { return .init(.unavailable, message: "Spotify playback isn’t ready.") }
            do { try builtin.save(apps: on) }
            catch { return failed(.init(.unavailable, message: "Couldn’t save this setting. Try again.")) }
            return await status(before: deadline)
        }
        let read = await bridge.statusForSpeech(before: deadline)
        guard read.state == .confirmed, bridge.instance == pid else { return failed(read) }
        guard let current = bridge.currentReport?.appDucking else {
            // Availability comes from the latest host report. Don't pin an
            // update warning after a newer Lights Action has taken over.
            return .init(.unavailable, message: "Update Lights Action to use this.")
        }
        if current != on {
            let result = await bridge.update(["appDucking": on], before: deadline)
            guard result.state == .confirmed, bridge.instance == pid else { return failed(result) }
        }
        return await status(before: deadline)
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
        guard let bridge = model?.lumaBeat, !changing, !limitSuspended, !enabled else { return false }
        return bridge.instance == nil || (bridge.currentReport != nil && bridge.currentReport?.spotifyDucking != true)
    }

    func configure() {
        guard let model else { return }
        stop()
        if enabled { limitSuspended = true }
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
            if state.presence == .inactive, limitSuspended, (model.lumaBeat.currentReport?.spotifyDucking == false || (model.lumaBeat.instance == nil && builtin?.state == "off")) {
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
    func set(_ requested: Bool?, amount requestedAmount: Int? = nil, before deadline: Double = Date().timeIntervalSince1970 + 8) async -> HControlOutcome {
        guard let model, !model.quitting, !changing, !changingApps else { return .init(.conflict, message: "Spotify settings are changing.") }
        let bridge = model.lumaBeat
        guard requested != nil || requestedAmount != nil,
              requestedAmount.map(ReplyPlaybackChoice.amounts.contains) != false else {
            return .init(.invalid, message: "Choose a reduction from 3 to 24 dB.")
        }
        let enabled = requested ?? self.enabled
        guard let pid = bridge.instance else {
            guard let builtin else { return .init(.unavailable, message: "Spotify playback isn’t ready.") }
            changing = true
            defer { changing = false }
            problem = nil
            if enabled {
                if model.lowerSpotifyDuringChat { model.lowerSpotifyDuringChat = false }
                guard await model.spotifyVolume.readyForDucking() else { return .init(.unavailable, message: "Check the previous Spotify volume limit.") }
            }
            guard bridge.instance == nil, !Task.isCancelled, !model.quitting, Date().timeIntervalSince1970 < deadline else {
                return .init(.conflict, message: "Spotify settings changed before the update finished.")
            }
            do {
                try builtin.save(enabled: requested, amount: requestedAmount)
                if builtin.settings.enabled { suspendLimit() }
                else if active == nil { limitSuspended = false }
                return await status(before: deadline)
            } catch {
                problem = "Couldn’t save Spotify playback settings."
                return .init(.unavailable, message: explanation)
            }
        }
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
        var fields = [String: Any]()
        if let requested, requested != current { fields["spotifyDucking"] = requested }
        if let requestedAmount, requestedAmount != bridge.currentReport?.spotifyDuckingDb { fields["spotifyDuckingDb"] = requestedAmount }
        if fields.isEmpty { return read }
        let result = await bridge.update(fields, before: deadline)
        guard result.state == .confirmed, bridge.instance == pid, bridge.currentReport?.spotifyDucking == (requested ?? current),
              requestedAmount == nil || requestedAmount == bridge.currentReport?.spotifyDuckingDb else {
            return failed(result.state == .confirmed ? .init(.unknown, message: "Check Spotify volume in Lights Action.") : result)
        }
        return result
    }
}
