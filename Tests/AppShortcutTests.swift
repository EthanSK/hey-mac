// Invoke every real AppIntent with an injected handler. No native Voice call,
// microphone, shortcut key, listening preference or audio output is touched.
import AppIntents
import Foundation

@main enum AppShortcutTests {
    enum Failure: Error { case expected }
    @MainActor static func main() async throws {
        var received: [HChatShortcutAction] = []
        HChatShortcutActions.handler = { action in
            received.append(action)
            return action.rawValue
        }
        let values = [try await StartChatIntent().perform().value,
                      try await EndChatIntent().perform().value,
                      try await MuteChatMicrophoneIntent().perform().value,
                      try await UnmuteChatMicrophoneIntent().perform().value,
                      try await SilenceChatSpeakersIntent().perform().value,
                      try await RestoreChatSpeakersIntent().perform().value,
                      try await SetVoiceUltrafastIntent().perform().value,
                      try await ChatStatusIntent().perform().value]
        precondition(["callDot", "hangUpDot"].allSatisfy { HChatShortcutAction(rawValue: $0) == nil })
        precondition(received == HChatShortcutAction.allCases)
        precondition(values == received.map(\.rawValue))
        HChatShortcutActions.handler = { _ in throw Failure.expected }
        do {
            _ = try await MuteChatMicrophoneIntent().perform()
            preconditionFailure("A failed operation must not report success")
        } catch Failure.expected {}
        HChatShortcutActions.handler = nil
        do {
            _ = try await StartChatIntent().perform()
            preconditionFailure("An uninitialized app must not report success")
        } catch HChatShortcutError.unavailable {}
        var timers: [TimerShortcutRequest] = []
        HChatShortcutActions.timerHandler = { request in timers.append(request); return "Timer confirmed" }
        let start = StartClockTimerIntent()
        start.seconds = 90
        let stop = StopClockTimerIntent()
        let started = try await start.perform().value
        let stopped = try await stop.perform().value
        stop.name = "Pasta"
        let named = try await stop.perform().value
        precondition([started, stopped, named].allSatisfy { $0 == "Timer confirmed" })
        precondition(timers == [.start(seconds: 90), .stop(name: nil), .stop(name: "Pasta")])
        HChatShortcutActions.timerHandler = { _ in throw Failure.expected }
        do { _ = try await stop.perform(); preconditionFailure("Timer refusal must reach Shortcuts") }
        catch Failure.expected {}
        HChatShortcutActions.timerHandler = nil
        print("App Shortcuts: ten real intent routes, timer parameters, result values and failure propagation passed; no live controls.")
    }
}
