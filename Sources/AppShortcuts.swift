// Native Siri/Shortcuts actions. Vocal Shortcuts can map a personally trained
// phrase to these same actions without adding a recognizer to H Chat.
import AppIntents
import Foundation

enum HChatShortcutAction: String, CaseIterable {
    case start, end, muteMicrophone, unmuteMicrophone, silenceSpeakers, unsilenceSpeakers, ultrafast, status
}

enum TimerShortcutRequest: Equatable {
    case start(seconds: Int)
    case stop(name: String?)
}

enum HChatShortcutError: LocalizedError {
    case unavailable
    var errorDescription: String? { "Open Hey Mac, then try again." }
}

@MainActor enum HChatShortcutActions {
    // The App initializer connects this to its one live GateModel. Keeping the
    // intent declarations independent also lets packaging extract their metadata
    // from this actual file, and tests run every route without a microphone/key.
    static var handler: ((HChatShortcutAction) async throws -> String)?
    static var timerHandler: ((TimerShortcutRequest) async throws -> String)?
    static func performTimer(_ request: TimerShortcutRequest) async throws -> String {
        guard let timerHandler else { throw HChatShortcutError.unavailable }
        return try await timerHandler(request)
    }
    static func perform(_ action: HChatShortcutAction) async throws -> String {
        guard let handler else { throw HChatShortcutError.unavailable }
        return try await handler(action)
    }
}

struct StartChatIntent: AppIntent {
    static var title: LocalizedStringResource = "Start chat"
    static var description = IntentDescription("Open Codex Voice, or resume its current chat.")
    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
        .result(value: try await HChatShortcutActions.perform(.start))
    }
}

struct EndChatIntent: AppIntent {
    static var title: LocalizedStringResource = "End chat"
    static var description = IntentDescription("End Codex Voice, including a chat that is still opening.")
    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
        .result(value: try await HChatShortcutActions.perform(.end))
    }
}

struct MuteChatMicrophoneIntent: AppIntent {
    static var title: LocalizedStringResource = "Mute chat microphone"
    static var description = IntentDescription("Mute the microphone in an open Codex Voice chat.")
    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
        .result(value: try await HChatShortcutActions.perform(.muteMicrophone))
    }
}

struct UnmuteChatMicrophoneIntent: AppIntent {
    static var title: LocalizedStringResource = "Unmute chat microphone"
    static var description = IntentDescription("Unmute the microphone in an open Codex Voice chat.")
    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
        .result(value: try await HChatShortcutActions.perform(.unmuteMicrophone))
    }
}

struct SilenceChatSpeakersIntent: AppIntent {
    static var title: LocalizedStringResource = "Silence Voice"
    static var description = IntentDescription("Silence audio from an open Codex Voice chat.")
    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
        .result(value: try await HChatShortcutActions.perform(.silenceSpeakers))
    }
}

struct RestoreChatSpeakersIntent: AppIntent {
    static var title: LocalizedStringResource = "Unsilence Voice"
    static var description = IntentDescription("Restore audio from an open Codex Voice chat.")
    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
        .result(value: try await HChatShortcutActions.perform(.unsilenceSpeakers))
    }
}

struct SetVoiceUltrafastIntent: AppIntent {
    static var title: LocalizedStringResource = "Set Voice to Ultrafast"
    static var description = IntentDescription("Set the current Codex Voice chat to Ultrafast for its next turn.")
    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
        .result(value: try await HChatShortcutActions.perform(.ultrafast))
    }
}

struct ChatStatusIntent: AppIntent {
    static var title: LocalizedStringResource = "Get chat status"
    static var description = IntentDescription("Check Codex Voice without changing its microphone or speakers.")
    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
        .result(value: try await HChatShortcutActions.perform(.status))
    }
}

struct StartClockTimerIntent: AppIntent {
    static var title: LocalizedStringResource = "Start timer"
    static var description = IntentDescription("Start a timer in the Mac’s Clock app.")
    @Parameter(title: "Length in seconds", default: 300) var seconds: Int
    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
        .result(value: try await HChatShortcutActions.performTimer(.start(seconds: seconds)))
    }
}

struct StopClockTimerIntent: AppIntent {
    static var title: LocalizedStringResource = "Stop timer"
    static var description = IntentDescription("Stop a Clock timer. Give its name when several timers are running.")
    @Parameter(title: "Timer name") var name: String?
    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
        .result(value: try await HChatShortcutActions.performTimer(.stop(name: name)))
    }
}

struct HChatShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartChatIntent(), phrases: ["Start a chat with \(.applicationName)"],
                    shortTitle: "Start chat", systemImageName: "waveform")
        AppShortcut(intent: EndChatIntent(), phrases: ["End my chat with \(.applicationName)"],
                    shortTitle: "End chat", systemImageName: "stop.circle")
        AppShortcut(intent: MuteChatMicrophoneIntent(), phrases: ["Mute the chat microphone with \(.applicationName)"],
                    shortTitle: "Mute microphone", systemImageName: "mic.slash")
        AppShortcut(intent: UnmuteChatMicrophoneIntent(), phrases: ["Unmute the chat microphone with \(.applicationName)"],
                    shortTitle: "Unmute microphone", systemImageName: "mic")
        AppShortcut(intent: SilenceChatSpeakersIntent(), phrases: ["Silence chat speakers with \(.applicationName)"],
                    shortTitle: "Silence Voice", systemImageName: "speaker.slash")
        AppShortcut(intent: RestoreChatSpeakersIntent(), phrases: ["Restore chat speakers with \(.applicationName)"],
                    shortTitle: "Unsilence Voice", systemImageName: "speaker.wave.2")
        AppShortcut(intent: SetVoiceUltrafastIntent(), phrases: ["Set Voice to Ultrafast with \(.applicationName)"],
                    shortTitle: "Voice Ultrafast", systemImageName: "bolt.fill")
        AppShortcut(intent: ChatStatusIntent(), phrases: ["Get chat status with \(.applicationName)"],
                    shortTitle: "Chat status", systemImageName: "info.circle")
        AppShortcut(intent: StartClockTimerIntent(), phrases: ["Start a timer with \(.applicationName)"],
                    shortTitle: "Start timer", systemImageName: "timer")
        AppShortcut(intent: StopClockTimerIntent(), phrases: ["Stop a timer with \(.applicationName)"],
                    shortTitle: "Stop timer", systemImageName: "stop.circle")
    }
}
