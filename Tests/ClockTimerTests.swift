import ApplicationServices
import Foundation

// The spoken grammar and the Clock owner, against a simulated Clock. Nothing here opens Clock,
// reads the screen or presses anything. The fake's layout follows Apple's shipped labels; the real
// window and alert still need a live check.
@MainActor private final class FakeClock {
    final class Control { let run: (String) -> ClockTimers.Press; init(_ run: @escaping (String) -> ClockTimers.Press) { self.run = run } }
    struct Timer { var name: String; var left: Int; var running = true }
    struct Alert { var texts: [String]; var actions: [String] }

    var open = true, onTimers = true, trusted = true
    var timers: [Timer] = [], alerts: [Alert] = []
    var wheels = [0, 5, 0]
    var selectedTimer = 0
    var sheet = false
    var wheelsAreSettable = true, wheelsWork = true, startWorks = true, stopWorks = true, alertsReadable = true
    var reply = ClockTimers.Press.sent
    var launches = 0, starts = 0, cancels = 0, stops: [String] = [], other: [String] = []
    var pid: Int32 = 100
    var beforeStart: () -> Void = {}
    private var time = 0.0

    private func button(_ label: String, selected: Bool = false, _ run: @escaping () -> Void) -> ClockNode {
        ClockNode(role: "AXButton", labels: [label], selected: selected, actions: [kAXPressAction],
                  handle: Control { [unowned self] _ in run(); return reply })
    }
    private func form() -> ClockNode {
        let names = ["Hours", "Minutes", "Seconds"], top = [23, 59, 59]
        let parts = (0..<3).map { index in
            ClockNode(role: "AXSlider", value: "\(wheels[index]) \(names[index].lowercased())", settable: wheelsAreSettable,
                      actions: [kAXIncrementAction, kAXDecrementAction], handle: Control { [unowned self] action in
                if action.hasPrefix("set:") {
                    if wheelsWork { wheels[index] = Int(action.dropFirst(4))! }
                } else if wheelsWork { wheels[index] = min(top[index], max(0, wheels[index] + (action == kAXIncrementAction ? 1 : -1))) }
                return .sent
            })
        }
        return ClockNode(role: "AXGroup", children: [ClockNode(role: "AXGroup", identifier: "TimePicker", children: parts), button("Start") { [unowned self] in
            starts += 1
            if startWorks { timers.append(.init(name: "", left: wheels[0] * 3600 + wheels[1] * 60 + wheels[2])); sheet = false }
        }])
    }
    private func window() -> ClockNode {
        var content: [ClockNode] = [button("Alarms") { [unowned self] in other.append("Alarms") },
                                    button("Timers", selected: onTimers) { [unowned self] in onTimers = true }]
        if onTimers {
            for (index, timer) in timers.enumerated() {
                let clock = String(format: "%d:%02d", timer.left / 60, timer.left % 60)
                // The compact timer card and the selected timer's details have separate
                // Pause controls. Only the selected details offer Cancel.
                let control = timer.running ? "Pause" : "Resume"
                let summary = timer.name.isEmpty ? clock : clock + ", " + timer.name
                content.append(ClockNode(role: "AXGroup", actions: [kAXPressAction],
                    handle: Control { [unowned self] _ in selectedTimer = index; return .sent },
                    children: [ClockNode(role: "AXStaticText", value: summary),
                        button(control) { [unowned self] in other.append("Pause") }]))
                if index == min(selectedTimer, timers.count - 1) {
                    content.append(ClockNode(role: "AXGroup", children: [
                        ClockNode(role: "AXGenericElement", labels: ["Alarm 18:30"]),
                        ClockNode(role: "AXStaticText", value: clock),
                        ClockNode(role: "AXTextField", value: timer.name),
                        button("Cancel") { [unowned self] in cancels += 1; if stopWorks { timers.remove(at: index) } },
                        button(control) { [unowned self] in other.append("Pause") }]))
                }
            }
            // A recent timer has its own Start. It must never be used.
            content.append(ClockNode(role: "AXGroup", children: [ClockNode(role: "AXStaticText", value: "Recent 3 min"),
                                                                 button("Start") { [unowned self] in other.append("Recent") }]))
            if timers.isEmpty || sheet { content.append(form()) } else { content.append(button("Add") { [unowned self] in sheet = true }) }
        }
        return ClockNode(role: "AXApplication", children: [ClockNode(role: "AXWindow", children: content)])
    }
    private func notifications() -> ClockTimers.Alerts {
        guard alertsReadable else { return .unreadable }
        guard !alerts.isEmpty else { return .none }
        return .tree(ClockNode(role: "AXApplication", children: [ClockNode(role: "AXWindow", children: alerts.enumerated().map { index, alert in
            ClockNode(role: "AXGroup", actions: alert.actions.map { "Name:\($0)\nTarget:0x0\nSelector:(null)" },
                      handle: Control { [unowned self] action in
                          stops.append(alert.texts.joined(separator: "|") + ">" + (ClockNode.title(ofAction: action) ?? action))
                          if stopWorks { alerts.remove(at: index) }
                          return reply
                      }, children: alert.texts.map { ClockNode(role: "AXStaticText", value: $0) },
                      axDescription: alert.texts.prefix(2).joined(separator: ", "))
        })]))
    }
    var port: ClockTimers.Port {
        .init(allowed: { self.trusted },
              target: { self.open ? .init(pid: self.pid, launchedAt: Date(timeIntervalSince1970: 1)) : nil },
              open: { self.launches += 1; self.open = true },
              clock: { _ in self.window() },
              alerts: { self.notifications() },
              press: { node, action in
                  if action == kAXPressAction, node.labels == ["Start"] { self.beforeStart() }
                  return (node.handle as! Control).run(action)
              },
              set: { node, value in _ = (node.handle as! Control).run("set:" + value); return true },
              now: { self.time }, wait: { self.time += $0 })
    }
    var owner: ClockTimers { ClockTimers(port: port, labels: { ClockLabels() }) }
    var untouched: Bool { starts == 0 && cancels == 0 && stops.isEmpty && other.isEmpty }
}

@main struct ClockTimerTests {
    @MainActor static func main() async {
        var checks = 0
        func check(_ condition: Bool, _ message: String) { precondition(condition, message); checks += 1 }

        // MARK: Lengths
        func length(_ speech: String) -> Int? {
            let words = PhraseMatcher.words(speech)
            return TimerLength.parse(speech, words, 2, 0)?.value.seconds
        }
        for (speech, seconds) in [
            ("set timer 5", 300), ("set timer five", 300), ("set timer for ten", 600), ("set timer to ten minutes", 600),
            ("set timer two minutes", 120), ("set timer two hours", 7200), ("set timer twenty-five", 1500),
            ("set timer thirty seconds", 30), ("set timer 90 seconds", 90), ("set timer 5-minute", 300), ("set timer a minute", 60),
            ("set timer an hour", 3600), ("set timer half an hour", 1800), ("set timer for half a minute", 30),
            ("set timer an hour and a half", 5400), ("set timer one and a half hours", 5400), ("set timer five and a half minutes", 330),
            ("set timer one hour thirty minutes", 5400), ("set timer 1 hour and 30 minutes and 10 seconds", 5410),
            ("set timer five minutes thirty seconds", 330), ("set timer one hundred and twenty minutes", 7200),
            ("set timer 10min", 600), ("set timer 1h 5m", 3900), ("set timer 30s", 30),
            ("set timer five minutes and open Safari", 300), ("set timer five please", 300), ("set timer zero", 0),
            ("set timer 24 hours", 86_400), ("set timer 23 hours 59 minutes 59 seconds", 86_399), ("set timer 99999999 hours", 3_600_000_000)
        ] { check(length(speech) == seconds, "\(speech): \(String(describing: length(speech)))") }
        for speech in ["set timer", "set timer please", "set timer minutes", "set timer -5", "set timer minus five", "set timer +5", "set timer 1.5 hours",
                       "set timer 5:30", "set timer 5th", "set timer 5pm", "set timer 5 pm", "set timer five percent", "set timer five times",
                       "set timer five minutes two times", "set timer five to ten minutes", "set timer five minutes ten", "set timer five ten",
                       "set timer ten minutes two hours", "set timer five minutes five minutes", "set timer two days", "set timer five and thirty seconds",
                       "set timer five and a half seconds", "set timer 99999999999999999999999 minutes", "set timer tomorrow"] {
            check(length(speech) == nil, "\(speech): \(String(describing: length(speech)))")
        }
        check(TimerLength(seconds: 5430).text == "1 hour 30 minutes 30 seconds" && TimerLength(seconds: 60).text == "1 minute", "Plain length text")
        check(!TimerLength(seconds: 0).isAllowed && !TimerLength(seconds: 86_400).isAllowed && TimerLength(seconds: 86_399).isAllowed, "Clock's own limits")
        func closed(_ speech: String) -> Bool {
            let words = PhraseMatcher.words(speech), found = TimerLength.parse(speech, words, 2, 0)!
            return TimerLength.isClosed(words, found.start..<found.end)
        }
        for speech in ["set timer five", "set timer twenty", "set timer five h", "set timer one hour", "set timer five minutes and", "set timer five minutes and a",
                       "set timer five minutes th", "set timer 10mins"] { check(!closed(speech), "Still growing: " + speech) }
        for speech in ["set timer ten seconds", "set timer 30s", "set timer five minutes show", "set timer five now", "set timer five minutes and open"] {
            check(closed(speech), "Finished: " + speech)
        }

        // MARK: One spoken timer from many partial transcripts
        func hear(_ frames: [String], ended: Bool) -> [Int] {
            var phrase = TimerLengthPhrase(), result: [Int] = []
            let prefixes = [PhrasePattern(slot: .startTimerPhrase, text: "Set timer", similar: false, dictionaries: .init())]
            for (index, frame) in frames.enumerated() {
                let last = ended && index == frames.count - 1
                phrase.audio(level: 0.2, seconds: 0.1, at: Double(index))
                for _ in 0..<2 { // An unchanged frame must never send again.
                    let sequence = DirectCommandSequence(text: frame, patterns: prefixes + [
                        PhrasePattern(text: "Open Safari", similar: false)
                    ])
                    phrase.update(frame, at: Double(index), timings: nil, commandSequence: sequence)
                    result += phrase.poll(at: Double(index), prefixes: prefixes, utteranceEnded: last)
                        .filter { !$0.revised && !$0.invalid }.map(\.value.seconds)
                }
            }
            return result
        }
        check(hear(["set", "set timer", "set timer five", "set timer five hours"], ended: false).isEmpty, "Hold a length that can still grow")
        check(hear(["set timer five", "set timer five hours", "set timer five hours"], ended: true) == [18_000], "Send only the finished length")
        check(hear(["set timer twenty", "set timer twenty five", "set timer twenty five minutes"], ended: true) == [1500], "Revised words send once")
        check(hear(["set timer ten", "set timer ten seconds"], ended: false) == [10], "Seconds finish straight away")
        check(hear(["set timer", "set timer"], ended: true).isEmpty, "A missing length does nothing")
        check(hear(["set timer five minutes", "set timer five minutes open safari"], ended: false) == [300], "The next command closes the length")

        check(hear(["set timer five", "set timer five miles"], ended: true).isEmpty, "An unsupported unit cannot become minutes")

        // MARK: Names
        func name(_ speech: String) -> String? { TimerName.parse(speech, PhraseMatcher.words(speech), 3, 0)?.value.text }
        check(name("stop named timer pasta") == "pasta" && name("stop named timer pasta and open Safari") == "pasta", "A name ends at the next request")
        check(name("stop named timer") == nil && name("stop named timer please") == nil, "A missing name does nothing")

        func timer(_ words: String) -> TimerName { TimerName(words: PhraseMatcher.words(words)) }
        let five = TimerLength(seconds: 300)

        // MARK: Start
        do {
            let clock = FakeClock()
            let result = await clock.owner.start(TimerLength(seconds: 5430))
            check(result == .done("Timer started for 1 hour 30 minutes 30 seconds."), result.message)
            check(clock.starts == 1 && clock.timers.map(\.left) == [5430] && clock.other.isEmpty, "Start one timer of that length")
        }
        do {
            let clock = FakeClock(); clock.open = false; clock.onTimers = false
            let result = await clock.owner.start(five)
            check(result.confirmed && clock.launches == 1 && clock.starts == 1, "Open Clock and its Timers page first")
        }
        do {
            let clock = FakeClock(); clock.timers = [.init(name: "Tea", left: 200)]; clock.wheelsAreSettable = false
            let result = await clock.owner.start(TimerLength(seconds: 62))
            check(result.confirmed && clock.timers.count == 2 && clock.timers[1].left == 62, "Add a second timer, one wheel step at a time")
        }
        do {
            let clock = FakeClock(); clock.startWorks = false
            let result = await clock.owner.start(five)
            check(!result.confirmed && result.attempted && clock.starts == 1, "Never press Start twice when it can't be confirmed")
        }
        do {
            let clock = FakeClock(); clock.reply = .unknown
            let result = await clock.owner.start(five)
            check(result.confirmed && clock.starts == 1, "A timed-out press that worked is confirmed by reading")
        }
        do {
            let clock = FakeClock(); clock.reply = .refused; clock.startWorks = false
            let result = await clock.owner.start(five)
            check(!result.attempted && clock.timers.isEmpty, "A refused press started nothing")
        }
        do {
            let clock = FakeClock(); clock.wheelsWork = false
            let result = await clock.owner.start(TimerLength(seconds: 600))
            check(!result.attempted && clock.starts == 0, "Don't start a length Clock isn't showing")
        }
        for seconds in [0, 86_400] {
            let clock = FakeClock()
            let result = await clock.owner.start(TimerLength(seconds: seconds))
            check(!result.attempted && clock.untouched && clock.launches == 0, "Refuse zero and too long before touching Clock")
        }
        do {
            let clock = FakeClock(); clock.trusted = false
            let started = await clock.owner.start(five), stopped = await clock.owner.stop()
            check(started.message == ClockTimers.needsAccess && stopped.message == ClockTimers.needsAccess && clock.untouched, "Ask for Accessibility")
        }
        do {
            // Corrected words withdraw the request while Clock is being prepared.
            let clock = FakeClock(), permission = SpokenDispatchPermission(expires: 5, clock: { 0 })
            var reads = 0
            let result = await clock.owner.start(five, permission: permission, valid: { reads += 1; if reads == 3 { permission.invalidate() }; return true })
            check(!result.attempted && clock.starts == 0, "A withdrawn request never presses Start")
            let late = SpokenDispatchPermission(expires: 5, clock: { 6 })
            let expired = await clock.owner.start(five, permission: late)
            check(!expired.attempted && clock.starts == 0, "An expired request never presses Start")
        }
        do {
            let clock = FakeClock(); clock.beforeStart = { [unowned clock] in clock.pid += 1 }
            let result = await clock.owner.start(five)
            check(!result.confirmed && result.attempted && clock.starts == 1, "A replaced Clock can't confirm the old press")
        }

        // MARK: Stop
        let ringing = FakeClock.Alert(texts: ["Clock", "Tea break", "Timer Done"], actions: ["Stop", "Repeat"])
        do {
            let clock = FakeClock(); clock.alerts = [ringing]; clock.timers = [.init(name: "Tea", left: 200)]
            let result = await clock.owner.stop()
            check(result == .done("Stopped “Tea break”.") && clock.stops == ["Clock|Tea break|Timer Done>Stop"], result.message)
            check(clock.cancels == 0 && clock.timers.count == 1, "A ringing timer comes first and the running one stays")
        }
        do {
            let clock = FakeClock(); clock.open = false; clock.alerts = [ringing]
            let result = await clock.owner.stop()
            check(result.confirmed && clock.launches == 0, "Stopping a ringing timer doesn't need Clock's window")
        }
        do {
            let clock = FakeClock(); clock.alerts = [ringing]; clock.stopWorks = false
            let result = await clock.owner.stop()
            check(!result.confirmed && result.attempted && clock.stops.count == 1, "Never press Stop twice")
        }
        do {
            let clock = FakeClock()
            clock.alerts = [.init(texts: ["Clock", "Wake up"], actions: ["Stop", "Snooze"])]
            clock.timers = [.init(name: "Tea", left: 200)]
            let result = await clock.owner.stop()
            check(result == .done("Stopped “Tea”.") && clock.stops.isEmpty && clock.alerts.count == 1, "Leave a ringing alarm alone")
        }
        for alert in [FakeClock.Alert(texts: ["Clock", "Wake up"], actions: ["Stop"]), .init(texts: ["Recorder", "Meeting"], actions: ["Stop", "Repeat"]),
                      .init(texts: ["Recorder", "Clock"], actions: ["Stop", "Repeat"]),
                      .init(texts: ["Recorder", "Timer"], actions: ["Stop", "Repeat"])] {
            let clock = FakeClock(); clock.alerts = [alert]; clock.timers = [.init(name: "Tea", left: 200)]
            let result = await clock.owner.stop()
            check(result.message == ClockTimers.unclearAlert && clock.untouched, "Don't guess about an unproven alert")
        }
        do {
            let clock = FakeClock(); clock.alertsReadable = false; clock.timers = [.init(name: "Tea", left: 200)]
            let result = await clock.owner.stop()
            check(!result.attempted && clock.untouched, "Don't stop a quiet timer when a ringing one could be hidden")
        }
        do {
            let clock = FakeClock(); clock.alerts = [ringing, .init(texts: ["Clock", "Eggs", "Timer Done"], actions: ["Stop", "Repeat"])]
            let unclear = await clock.owner.stop()
            check(!unclear.attempted && unclear.message.contains("Eggs") && clock.stops.isEmpty, "Ask which ringing timer")
            let named = await clock.owner.stop(timer("eggs"))
            check(named == .done("Stopped “Eggs”.") && clock.alerts.count == 1, "A name chooses one ringing timer")
        }
        do {
            let clock = FakeClock(); clock.timers = [.init(name: "Tea", left: 200), .init(name: "Pasta", left: 400), .init(name: "Pasta sauce", left: 500)]
            let unclear = await clock.owner.stop()
            check(!unclear.attempted && unclear.message.contains("“Tea”") && unclear.message.contains("Stop named timer") && clock.untouched, unclear.message)
            let missing = await clock.owner.stop(timer("rice"))
            check(!missing.attempted && clock.untouched, "An unknown name stops nothing")
            let exact = await clock.owner.stop(timer("pasta"))
            check(exact.confirmed && clock.timers.map(\.name) == ["Tea", "Pasta sauce"], "An exact name wins over a longer one")
            let part = await clock.owner.stop(timer("sauce"))
            check(part.confirmed && clock.timers.map(\.name) == ["Tea"], "Part of a name works when only one has it")
        }
        do {
            let clock = FakeClock(); clock.timers = [.init(name: "Tea", left: 200, running: false), .init(name: "Pasta", left: 400)]
            let running = await clock.owner.stop()
            check(running == .done("Stopped “Pasta”.") && clock.timers.map(\.name) == ["Tea"], "The only running timer, not the paused one")
            let paused = await clock.owner.stop()
            check(paused.confirmed && paused.message.contains("paused") && clock.timers.isEmpty, "Then the only paused one, and say so")
            let none = await clock.owner.stop()
            check(none == .refused("There are no timers to stop."), none.message)
        }
        do {
            let clock = FakeClock(); clock.timers = [.init(name: "", left: 200)]; clock.stopWorks = false
            let result = await clock.owner.stop()
            check(!result.confirmed && result.attempted && clock.cancels == 1, "Never press Cancel twice")
        }

        // MARK: Status reads only
        do {
            let clock = FakeClock(); clock.alerts = [ringing]; clock.timers = [.init(name: "Tea", left: 200), .init(name: "", left: 90, running: false)]
            let status = await clock.owner.status()
            check(status.timers == [.init(name: "Tea break", state: .ringing), .init(name: "Tea", state: .running), .init(name: nil, state: .paused)], "Each timer once")
            clock.open = false; clock.alerts = []
            let closed = await clock.owner.status()
            check(closed.timers == nil && clock.launches == 0 && clock.untouched, "Status never opens Clock")
        }

        // MARK: Upgrades keep earlier choices
        do {
            let suite = "timer-defaults-" + UUID().uuidString, store = UserDefaults(suiteName: suite)!
            defer { store.removePersistentDomain(forName: suite) }
            func aliases() -> [PhraseSlot: [String]] { PhraseList.decode(store.object(forKey: PhraseList.defaultsKey)) }
            PhraseList.seedDefaults(in: store, customPhrases: nil)
            check(aliases()[.startTimerPhrase] == nil, "Wait for existing custom commands")
            PhraseList.seedDefaults(in: store, customPhrases: ["Cancel timer"])
            check(aliases()[.startTimerPhrase] == ["Set timer"] && aliases()[.stopTimerPhrase] == nil, "A custom command keeps its phrase")
            var edited = aliases(); edited[.startTimerPhrase] = []
            store.set(edited.reduce(into: [String: [String]]()) { $0[$1.key.rawValue] = $1.value }, forKey: PhraseList.defaultsKey)
            PhraseList.seedDefaults(in: store)
            check(aliases()[.startTimerPhrase] == nil, "A deleted phrase stays deleted")
        }
        check(HomeCommand.containing(.stopNamedTimerPhrase) == HomeCommand.containing(.stopTimerPhrase), "One Stop timer row owns both forms")
        print("Clock timer tests passed (\(checks) checks)")
    }
}
