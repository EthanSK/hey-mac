import AppKit
import ApplicationServices

// “Set timer five minutes” and “Stop timer” control the Mac's own Clock, so timers made in either
// place are the same timers. Apple gives other apps no way to start or stop them: Clock's Shortcuts
// actions need a shortcut the person made, and its links and database are private. This uses the
// buttons a person would, through Accessibility, with the labels Apple ships in Clock's own files.
//
// The rules here matter more than speed. Every check happens before the one press of Start, Cancel
// or Stop. A press is never repeated, even if its result can't be read. An alert is only stopped if
// it offers both Stop and Repeat, which is how Clock's timers differ from its alarms.

// One element as it was read. Controls keep a private handle, so a press goes to that same element.
final class ClockNode: @unchecked Sendable {
    let role: String
    let labels: [String]
    let value: String?
    let identifier: String
    let axDescription: String?
    let selected: Bool
    let settable: Bool
    let actions: [String]
    let children: [ClockNode]
    let handle: AnyObject?
    private(set) weak var parent: ClockNode?

    init(role: String, labels: [String] = [], value: String? = nil, identifier: String = "", selected: Bool = false,
         settable: Bool = false, actions: [String] = [], handle: AnyObject? = nil, children: [ClockNode] = [], axDescription: String? = nil) {
        self.role = role; self.labels = labels.filter { !$0.isEmpty }; self.value = value; self.identifier = identifier
        self.axDescription = axDescription
        self.selected = selected; self.settable = settable; self.actions = actions; self.handle = handle; self.children = children
        children.forEach { $0.parent = self }
    }
    var all: [ClockNode] { [self] + children.flatMap(\.all) }
    // Notification actions are listed as “Name:Stop” followed by private detail on later lines.
    static func title(ofAction action: String) -> String? {
        guard action.hasPrefix("Name:") else { return nil }
        return action.dropFirst(5).split(whereSeparator: \.isNewline).first.map(String.init)
    }
}

// Apple's own words, in the language Clock is using, with English as well.
struct ClockLabels {
    var start = ["Start"], cancel = ["Cancel"], pause = ["Pause"], resume = ["Resume"]
    var hours = ["Hours"], minutes = ["Minutes"], seconds = ["Seconds"], timers = ["Timers"], add = ["Add"]
    var stop = ["Stop"], repeats = ["Repeat"], snooze = ["Snooze"], clock = ["Clock"], timer = ["Timer", "Timer Done"]

    static func same(_ text: String, _ labels: [String]) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return labels.contains { $0.compare(text, options: [.caseInsensitive, .widthInsensitive]) == .orderedSame }
    }

    // Reads three label files that ship with macOS. A missing one leaves the English words.
    static func installed(languages: [String] = Locale.preferredLanguages) -> Self {
        func table(_ path: String) -> [String: String] {
            guard let all = NSDictionary(contentsOfFile: path) as? [String: Any],
                  let language = Bundle.preferredLocalizations(from: all.keys.filter { all[$0] is [String: Any] && $0 != "LocProvenance" },
                                                               forPreferences: languages).first else { return [:] }
            return (all[language] as? [String: Any])?.compactMapValues { $0 as? String } ?? [:]
        }
        let spoken = table("/System/iOSSupport/System/Library/AccessibilityBundles/Clock.axbundle/Contents/Resources/Accessibility.loctable")
        let alerts = table("/System/Library/PrivateFrameworks/MobileTimer.framework/Versions/A/Resources/Localizable.loctable")
        let app = table("/System/Applications/Clock.app/Contents/Resources/Localizable.loctable")
        var result = Self()
        func add(_ value: String?, to path: WritableKeyPath<Self, [String]>) {
            guard let value, !value.isEmpty, !same(value, result[keyPath: path]) else { return }
            result[keyPath: path].append(value)
        }
        for (key, path) in [("timer.start", \Self.start), ("timer.cancel", \.cancel), ("timer.pause", \.pause), ("timer.resume", \.resume),
                            ("timer.hours", \.hours), ("timer.minutes", \.minutes), ("timer.seconds", \.seconds), ("timer.tab", \.timers),
                            ("app.name", \.clock), ("timer.label", \.timer)] { add(spoken[key], to: path) }
        for (key, path) in [("TIMER_STOP_ACTION", \Self.stop), ("TIMER_REPEAT_ACTION", \.repeats), ("ALARM_STOP_ACTION", \.stop),
                            ("ALARM_SNOOZE_ACTION", \.snooze), ("TIMER_DEFAULT_TITLE", \.timer)] { add(alerts[key], to: path) }
        add(app["ADD_CLOCK"], to: \.add)
        add(app["COUNT_DOWN_TIME_REACHED"], to: \.timer)
        return result
    }
}

struct ClockTimer: Equatable {
    enum State: String { case ringing, running, paused }
    let name: String?
    let state: State
}

@MainActor final class ClockTimers {
    struct Result: Equatable {
        let confirmed: Bool
        // The one press may have reached Clock. False means no timer was started or stopped.
        let attempted: Bool
        let message: String
        static func refused(_ reason: String) -> Self { .init(confirmed: false, attempted: false, message: reason) }
        static func done(_ message: String) -> Self { .init(confirmed: true, attempted: true, message: message) }
        static func unsure(_ message: String) -> Self { .init(confirmed: false, attempted: true, message: message) }
    }
    struct Target: Equatable { let pid: Int32; let launchedAt: Date }
    enum Press { case sent, refused, unknown }
    enum Alerts { case none, tree(ClockNode), unreadable }

    // Everything that touches the Mac. Tests replace all of it.
    struct Port {
        var allowed: () -> Bool
        var target: () -> Target?
        // Opens Clock behind the other apps. Also gives an open Clock its window back.
        var open: () async -> Void
        var clock: (Target) async -> ClockNode?
        var alerts: () async -> Alerts
        var press: (ClockNode, String) async -> Press
        var set: (ClockNode, String) async -> Bool
        var now: () -> Double = { ProcessInfo.processInfo.systemUptime }
        var wait: (Double) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }
    }

    private struct Row {
        let state: ClockTimer.State
        let name: String?
        let remaining: Int
        var cancel: ClockNode?
        let select: ClockNode?
        var texts: [String] { name.map { [$0] } ?? [] }
    }
    private struct Alert { let texts: [String]; let node: ClockNode; let action: String }
    private struct Picker { let hours: ClockNode, minutes: ClockNode, seconds: ClockNode, start: ClockNode }

    private let port: Port
    private let labels: () -> ClockLabels
    private lazy var words = labels()
    private var busy = false

    init(port: Port = .live, labels: @escaping () -> ClockLabels = { .installed() }) { self.port = port; self.labels = labels }

    static let needsAccess = "Allow Accessibility for Hey Mac, then try again."
    static let occupied = "Clock is still finishing the last timer. Try again."
    static let unreadable = "Couldn’t read the timers in Clock. Nothing was changed."
    static let notOpened = "Couldn’t open Clock. Nothing was changed."
    static let cancelled = "This request was replaced or cancelled. Nothing was changed."
    static let unclearAlert = "An alert has a Stop button, but it may not be a timer. Press Stop on it yourself."

    // MARK: Start

    // `valid` is read again just before Start is pressed, so a corrected or cancelled request can't
    // start a timer.
    func start(_ length: TimerLength, permission: SpokenDispatchPermission? = nil, valid: () -> Bool = { true }) async -> Result {
        guard length.seconds > 0 else { return .refused("Say a length longer than zero.") }
        guard length.isAllowed else { return .refused("Choose a length under 24 hours. Nothing was started.") }
        guard port.allowed() else { return .refused(Self.needsAccess) }
        guard !busy else { return .refused(Self.occupied) }
        busy = true; defer { busy = false }
        // The speech deadline covers starting this work. Opening Clock can take longer.
        do { try permission?.claimDispatch() } catch { return .refused(Self.cancelled) }
        func current() -> Bool { valid() && permission?.permits() != false }

        guard let (target, before) = await timersPage() else { return .refused(port.target() == nil ? Self.notOpened : Self.unreadable) }
        guard let page = await formPage(target, from: before), let form = picker(in: page) else {
            return .refused("Couldn’t find where to set a new timer in Clock. Nothing was started.")
        }
        guard current() else { return .refused(Self.cancelled) }
        let wanted = length.parts
        for (part, value) in [(\Picker.hours, wanted.hours), (\.minutes, wanted.minutes), (\.seconds, wanted.seconds)] {
            guard current(), await setPart(part, to: value, target: target, in: form, valid: current) else {
                return .refused(current() ? "Couldn’t set \(length.text) in Clock. Nothing was started." : Self.cancelled)
            }
        }
        // Read all three together again, with the Start button that belongs to them.
        guard let settled = await read(target), onTimers(settled), let ready = picker(in: settled), let rows = rows(in: settled),
              Self.number(ready.hours) == wanted.hours, Self.number(ready.minutes) == wanted.minutes,
              Self.number(ready.seconds) == wanted.seconds else {
            return .refused("Couldn’t check \(length.text) in Clock. Nothing was started.")
        }
        guard current(), port.target() == target else { return .refused(Self.cancelled) }
        switch await port.press(ready.start, kAXPressAction) {
        case .refused: return .refused("Clock didn’t accept Start. Nothing was started.")
        case .sent, .unknown: break
        }
        let unsure = "Pressed Start for \(length.text), but couldn’t confirm it. Check Clock before trying again."
        // A row can appear a moment after the press. Reading again is safe. Pressing again isn't.
        func matches(_ row: Row) -> Bool {
            row.state == .running && (length.seconds - 15...length.seconds).contains(row.remaining)
        }
        let had = rows.filter(matches).count
        let confirmed = await poll(4) {
            guard self.port.target() == target, let root = await self.read(target), self.onTimers(root), let now = self.rows(in: root) else { return false }
            return now.count == rows.count + 1 && now.filter(matches).count > had
        }
        return confirmed ? .done("Timer started for \(length.text).") : .unsure(unsure)
    }

    // MARK: Stop

    func stop(_ name: TimerName? = nil, permission: SpokenDispatchPermission? = nil, valid: () -> Bool = { true }) async -> Result {
        guard port.allowed() else { return .refused(Self.needsAccess) }
        guard !busy else { return .refused(Self.occupied) }
        busy = true; defer { busy = false }
        do { try permission?.claimDispatch() } catch { return .refused(Self.cancelled) }
        func current() -> Bool { valid() && permission?.permits() != false }

        // A ringing timer can already be gone from Clock's window, so look at its alert first.
        guard let (ringing, unclear) = await alerts() else {
            return .refused("Couldn’t check for a ringing timer. Nothing was stopped.")
        }
        let chosen = name.map { name in Self.matching(name, ringing, texts: \.texts) } ?? ringing
        if chosen.count > 1 {
            return .refused("\(chosen.count) timers are ringing\(Self.list(chosen.map { Self.name(in: $0.texts) })). \(Self.howToName)")
        }
        if let alert = chosen.first {
            guard current() else { return .refused(Self.cancelled) }
            let title = Self.title(Self.name(in: alert.texts))
            switch await port.press(alert.node, alert.action) {
            case .refused: return .refused("The alert for \(title) didn’t accept Stop. Press Stop on it yourself.")
            case .sent, .unknown: break
            }
            let gone = await poll(3) {
                guard let (now, _) = await self.alerts() else { return false }
                // An alert's own text can change, such as “now” to “1 min ago”. Its name doesn't.
                let name = Self.name(in: alert.texts)
                return now.count < ringing.count && now.filter { Self.name(in: $0.texts) == name }.count
                    < ringing.filter { Self.name(in: $0.texts) == name }.count
            }
            return gone ? .done("Stopped \(title).")
                : .unsure("Pressed Stop for \(title), but couldn’t confirm it. Check whether it’s still ringing.")
        }
        // Don't cancel a quiet timer when the noisy one is right there but can't be identified.
        guard !unclear else { return .refused(Self.unclearAlert) }

        guard let (target, page) = await timersPage(), let rows = rows(in: page) else {
            return .refused(port.target() == nil ? Self.notOpened : Self.unreadable)
        }
        guard !rows.isEmpty else { return .refused("There are no timers to stop.") }
        let candidates: [Row]
        if let name {
            candidates = Self.matching(name, rows, texts: \.texts)
            guard !candidates.isEmpty else {
                return .refused("No timer matches “\(name.text)”. Nothing was stopped. Clock has\(Self.list(rows.map(\.name), lead: " ")).")
            }
        } else {
            let running = rows.filter { $0.state == .running }
            candidates = running.isEmpty ? rows : running
        }
        guard candidates.count == 1, let row = candidates.first else {
            return .refused("\(candidates.count) timers could match\(Self.list(candidates.map(\.name))). Nothing was stopped. \(Self.howToName)")
        }
        guard current(), port.target() == target else { return .refused(Self.cancelled) }
        let title = Self.title(row.name)
        var cancel = row.cancel
        if cancel == nil, let select = row.select {
            // Open the matched active row's details. A recent template has no Pause or
            // Resume control, so it cannot supply a selection action here.
            guard await port.press(select, kAXPressAction) == .sent else {
                return .refused("Select " + title + " in Clock, then try again.")
            }
            _ = await poll(2) {
                guard current(), let root = await self.read(target), self.onTimers(root),
                      let fresh = self.rows(in: root), fresh.count == rows.count else { return false }
                let matches = fresh.filter { $0.name == row.name && $0.state == row.state }
                guard matches.count == 1 else { return false }
                cancel = matches[0].cancel
                return cancel != nil
            }
        }
        guard let cancel, current(), port.target() == target else {
            return .refused("Select " + title + " in Clock, then try again. Nothing was stopped.")
        }
        switch await port.press(cancel, kAXPressAction) {
        case .refused: return .refused("Clock didn’t accept Cancel for \(title). Nothing was stopped.")
        case .sent, .unknown: break
        }
        let gone = await poll(4) {
            guard self.port.target() == target, let root = await self.read(target), self.onTimers(root),
                  let now = self.rows(in: root) else { return false }
            return now.count == rows.count - 1
                && now.filter { $0.name == row.name }.count == rows.filter { $0.name == row.name }.count - 1
        }
        guard gone else { return .unsure("Pressed Cancel for \(title), but couldn’t confirm it. Check Clock before trying again.") }
        return .done(row.state == .paused ? "Stopped \(title), which was paused." : "Stopped \(title).")
    }

    // Reads only. It never opens Clock or changes its tab.
    func status() async -> (timers: [ClockTimer]?, message: String?) {
        guard port.allowed() else { return (nil, Self.needsAccess) }
        guard let (ringing, unclear) = await alerts() else { return (nil, Self.unreadable) }
        let found = ringing.map { ClockTimer(name: Self.name(in: $0.texts), state: .ringing) }
        guard let target = port.target(), let root = await read(target), onTimers(root), let rows = rows(in: root) else {
            return (found.isEmpty ? nil : found, "Open Timers in Clock to read the others.")
        }
        return (found + rows.map { ClockTimer(name: $0.name, state: $0.state) }, unclear ? Self.unclearAlert : nil)
    }

    // MARK: Reading Clock

    private func read(_ target: Target) async -> ClockNode? {
        guard port.target() == target else { return nil }
        return await port.clock(target)
    }
    private func poll(_ seconds: Double, until done: () async -> Bool) async -> Bool {
        let limit = port.now() + seconds
        while true {
            if await done() { return true }
            guard port.now() < limit else { return false }
            await port.wait(0.2)
        }
    }
    private func named(_ node: ClockNode, _ labels: [String]) -> Bool { node.labels.contains { ClockLabels.same($0, labels) } }
    private func buttons(in root: ClockNode, _ labels: [String]) -> [ClockNode] {
        root.all.filter { $0.actions.contains(kAXPressAction) && named($0, labels) }
    }
    private func tab(in root: ClockNode) -> ClockNode? {
        let found = buttons(in: root, words.timers)
        return found.count == 1 ? found[0] : nil
    }
    private func onTimers(_ root: ClockNode) -> Bool {
        tab(in: root)?.selected == true
    }

    // Clock open, with its Timers page showing.
    private func timersPage() async -> (Target, ClockNode)? {
        if let target = port.target(), let root = await read(target), onTimers(root) { return (target, root) }
        if let target = port.target(), let root = await read(target), tab(in: root) != nil {} else { await port.open() }
        var page: (Target, ClockNode)?
        var pressed: Target?
        _ = await poll(6) {
            guard let target = self.port.target(), let root = await self.read(target) else { return false }
            if self.onTimers(root) { page = (target, root); return true }
            // Changing tab is harmless, but once is still enough for one open Clock.
            if pressed != target, let tab = self.tab(in: root) {
                pressed = target
                _ = await self.port.press(tab, kAXPressAction)
            }
            return false
        }
        return page
    }

    // With no timers, the length is on the page itself. With some, Add shows it.
    private func formPage(_ target: Target, from page: ClockNode) async -> ClockNode? {
        if picker(in: page) != nil { return page }
        let add = buttons(in: page, words.add)
        guard add.count == 1, await port.press(add[0], kAXPressAction) != .refused else { return nil }
        var result: ClockNode?
        _ = await poll(3) {
            guard let root = await self.read(target), self.picker(in: root) != nil else { return false }
            result = root; return true
        }
        return result
    }

    // Clock can show the same timer twice: a countdown and Pause in its list, then
    // the selected timer's editable name, countdown, Cancel and Pause in its details.
    // Match that Cancel back to exactly one listed timer. Recents never have Pause.
    private func rows(in root: ClockNode) -> [Row]? {
        var summaries: [Row] = [], details: [Row] = []
        let toggles = words.pause + words.resume
        for toggle in buttons(in: root, toggles) {
            guard let row = timerRow(for: toggle, toggles: toggles) else { return nil }
            if row.cancel == nil { summaries.append(row) } else { details.append(row) }
        }
        if summaries.isEmpty { return details }
        for detail in details {
            let matches = summaries.indices.filter { index in
                let row = summaries[index]
                return row.state == detail.state && row.name == detail.name
                    && abs(row.remaining - detail.remaining) <= 2
            }
            guard !matches.isEmpty else { return nil }
            // Identical timers cannot be distinguished by a guessed list index.
            if matches.count == 1 { summaries[matches[0]].cancel = detail.cancel }
        }
        return summaries
    }

    private func timerRow(for toggle: ClockNode, toggles: [String]) -> Row? {
        var ancestor = toggle.parent
        while let group = ancestor {
            guard buttons(in: group, toggles).count == 1 else { return nil }
            let items = group.all
            let staticText = items.filter { $0.role == kAXStaticTextRole }
            let readings = staticText.flatMap { node in
                (node.labels + [node.value].compactMap { $0 }).compactMap { text -> (ClockNode, Int, String?)? in
                    let pieces = text.split(separator: ",", maxSplits: 1)
                    guard let clock = pieces.first, let seconds = Self.countdown(String(clock)) else { return nil }
                    let name = pieces.dropFirst().first.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    return (node, seconds, name)
                }
            }
            if let (label, remaining, summaryName) = readings.first {
                let cancels = buttons(in: group, words.cancel)
                guard cancels.count <= 1, readings.allSatisfy({ $0.1 == remaining }) else { return nil }
                let field = items.first { $0.role == kAXTextFieldRole }?.value
                let textName = staticText.filter { $0 !== label }.compactMap { $0.value ?? $0.labels.first }.first
                let name = (field ?? summaryName ?? textName)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let select = [group, label].first { $0.actions.contains(kAXPressAction) }
                return Row(state: named(toggle, words.pause) ? .running : .paused,
                           name: name.flatMap { $0.isEmpty ? nil : $0 }, remaining: remaining,
                           cancel: cancels.first, select: select)
            }
            ancestor = group.parent
        }
        return nil
    }

    private func picker(in root: ClockNode) -> Picker? {
        func wheel(_ labels: [String], unit: NSCalendar.Unit, singular: String) -> ClockNode? {
            let found = root.all.filter { node in
                guard node.settable || node.actions.contains(kAXIncrementAction),
                      let number = Self.number(node) else { return false }
                if named(node, labels) { return true }
                // Clock on macOS 27 gives its three wheels blank titles and descriptions.
                // Their AXValues say “0 hours”, “1 minute”, etc. Confirm both the owning
                // TimePicker and the unit; the child's position alone cannot identify it.
                guard node.role == kAXSliderRole, node.parent?.identifier == "TimePicker",
                      let value = node.value else { return false }
                let suffix = value.trimmingCharacters(in: .decimalDigits.union(.whitespacesAndNewlines))
                if ClockLabels.same(suffix, labels + [singular]) { return true }
                let formatter = DateComponentsFormatter()
                formatter.allowedUnits = unit
                formatter.unitsStyle = .full
                formatter.zeroFormattingBehavior = .pad
                var date = DateComponents()
                switch unit {
                case .hour: date.hour = number
                case .minute: date.minute = number
                case .second: date.second = number
                default: return false
                }
                return formatter.string(from: date).map { ClockLabels.same(value, [$0]) } ?? false
            }
            return found.count == 1 ? found[0] : nil
        }
        guard let hours = wheel(words.hours, unit: .hour, singular: "hour"),
              let minutes = wheel(words.minutes, unit: .minute, singular: "minute"),
              let seconds = wheel(words.seconds, unit: .second, singular: "second") else { return nil }
        // Recent timers have their own Start buttons. Use the one nearest this length.
        var group = hours.parent
        while let node = group {
            let inside = node.all
            if inside.contains(where: { $0 === minutes }), inside.contains(where: { $0 === seconds }) {
                let starts = buttons(in: node, words.start)
                if starts.count == 1 { return Picker(hours: hours, minutes: minutes, seconds: seconds, start: starts[0]) }
                if starts.count > 1 { return nil }
            }
            group = node.parent
        }
        return nil
    }

    private func setPart(_ part: KeyPath<Picker, ClockNode>, to value: Int, target: Target, in form: Picker, valid: () -> Bool) async -> Bool {
        var node = form[keyPath: part]
        if Self.number(node) == value { return true }
        func again() async -> ClockNode? { await self.read(target).flatMap(self.picker(in:))?[keyPath: part] }
        if node.settable, await port.set(node, String(value)), await poll(1, until: {
            guard let next = await again() else { return false }
            node = next
            return Self.number(next) == value
        }) { return true }
        // One step at a time, reading each one. Sixty steps covers a whole wheel.
        for _ in 0..<60 {
            guard valid(), let now = Self.number(node) else { return false }
            if now == value { return true }
            let action = now < value ? kAXIncrementAction : kAXDecrementAction
            guard node.actions.contains(action), await port.press(node, action) != .refused,
                  await poll(0.6, until: {
                      guard let next = await again(), Self.number(next) != now else { return false }
                      node = next; return true
                  }) else { return false }
        }
        return Self.number(node) == value
    }

    // MARK: Ringing alerts

    // The timers that are provably ringing, and whether some other alert has an unexplained Stop.
    private func alerts() async -> (ringing: [Alert], unclear: Bool)? {
        let root: ClockNode
        switch await port.alerts() {
        case .none: return ([], false)
        case .unreadable: return nil
        case .tree(let node): root = node
        }
        func controls(_ node: ClockNode, _ labels: [String]) -> [(node: ClockNode, action: String)] {
            node.all.flatMap { item in
                let named = item.actions.filter { action in ClockNode.title(ofAction: action).map { ClockLabels.same($0, labels) } == true }
                if !named.isEmpty { return named.map { (item, $0) } }
                return item.actions.contains(kAXPressAction) && self.named(item, labels) ? [(item, kAXPressAction as String)] : []
            }
        }
        var ringing: [Alert] = [], unclear = false
        for stop in controls(root, words.stop) {
            var group: ClockNode? = stop.node, found: ClockNode?, alarm = false
            // The nearest Snooze or Repeat belongs to this Stop. Further out is another alert.
            while let node = group, controls(node, words.stop).count == 1 {
                if !controls(node, words.snooze).isEmpty { alarm = true; break }
                if !controls(node, words.repeats).isEmpty { found = node; break }
                group = node.parent
            }
            // Never an alarm, even one that repeats.
            if alarm { continue }
            guard let found else { unclear = true; continue }
            // Bind both actions to one Clock notification. Text supplied by another app,
            // a neighbouring alert or a descendant that happens to say “Timer” cannot
            // identify this notification's sender.
            var sourceGroup: ClockNode? = found
            while let node = sourceGroup, clockAlertLabel(node) == nil {
                guard node.role != kAXWindowRole, let parent = node.parent,
                      controls(parent, words.stop).count == 1 else { sourceGroup = nil; break }
                sourceGroup = parent
            }
            guard let sourceGroup, let label = clockAlertLabel(sourceGroup) else { unclear = true; continue }
            let texts = label.isEmpty ? [] : [label]
            ringing.append(Alert(texts: texts, node: stop.node, action: stop.action))
        }
        return (ringing, unclear)
    }
    private func clockAlertLabel(_ node: ClockNode) -> String? {
        guard node.role == kAXGroupRole, let description = node.axDescription else { return nil }
        let fields = description.split(separator: ",", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard fields.count == 2, ClockLabels.same(fields[0], words.clock) else { return nil }
        return fields[1]
    }

    // MARK: Names and numbers

    private static let howToName = "Say “\(PhraseSlot.stopNamedTimerPhrase.defaultText)” and its name."
    private static func title(_ name: String?) -> String { name.map { "“\($0)”" } ?? "the timer" }
    private static func list(_ names: [String?], lead: String = ": ") -> String {
        let shown = names.map { $0.map { "“\($0)”" } ?? "an unnamed timer" }
        return shown.isEmpty ? "" : lead + shown.prefix(4).joined(separator: ", ") + (shown.count > 4 ? " and \(shown.count - 4) more" : "")
    }
    nonisolated static func number(_ node: ClockNode) -> Int? {
        guard let value = node.value else { return nil }
        let runs = value.split { !$0.isNumber }
        return runs.count == 1 ? Int(runs[0]) : nil
    }
    // “4:59” or “1:04:59”, and nothing else in the text.
    nonisolated static func countdown(_ text: String) -> Int? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard (2...3).contains(parts.count), parts.allSatisfy({ $0 != nil }) else { return nil }
        let values = parts.compactMap { $0 }
        guard values.allSatisfy({ $0 >= 0 }), values[0] <= 1_439,
              values.dropFirst().allSatisfy({ $0 < 60 }) else { return nil }
        return values.reduce(0) { $0 * 60 + $1 }
    }
    nonisolated static func name(in texts: [String]) -> String? {
        texts.first { text in countdown(text) == nil && text.contains(where: \.isLetter) }
            .map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60)) }
    }
    // An exact name wins, so “pasta” isn't confused with “pasta sauce”. Otherwise the words must
    // appear together. Joined words also match, because speech can split or join a name.
    nonisolated static func matching<Item>(_ name: TimerName, _ items: [Item], texts: (Item) -> [String]) -> [Item] {
        let wanted = name.words, joined = wanted.joined()
        func label(_ text: String) -> [String] { PhraseMatcher.words(text.components(separatedBy: " (").first ?? text) }
        let exact = items.filter { texts($0).contains { label($0).joined() == joined } }
        if !exact.isEmpty { return exact }
        return items.filter { item in
            texts(item).contains { text in
                let all = PhraseMatcher.words(text)
                return all.count >= wanted.count && (0...(all.count - wanted.count)).contains { Array(all[$0..<($0 + wanted.count)]) == wanted }
            }
        }
    }
}

// MARK: The real Mac

extension ClockTimers.Port {
    static let bundleID = "com.apple.clock"
    static var live: Self {
        let reader = ClockReader()
        return Self(
            allowed: { AXIsProcessTrusted() },
            target: {
                let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter { !$0.isTerminated }
                guard running.count == 1, let app = running.first, let started = app.launchDate,
                      app.bundleURL?.path.hasPrefix("/System/") == true else { return nil }
                return .init(pid: app.processIdentifier, launchedAt: started)
            },
            open: {
                guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID), url.path.hasPrefix("/System/") else { return }
                let options = NSWorkspace.OpenConfiguration()
                options.activates = false
                options.addsToRecentItems = false
                _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: options)
            },
            clock: { await reader.read(pid: $0.pid) },
            alerts: {
                guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui").first else {
                    return .none
                }
                return await reader.alerts(pid: app.processIdentifier)
            },
            press: { await reader.press($0, $1) },
            set: { await reader.set($0, $1) })
    }
}

// Accessibility calls block, so they stay off the main thread and each read has a limit.
private final class ClockReader: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.ethansk.hellochat.clock-timers", qos: .userInitiated)
    private static let nodeLimit = 1_500
    private static let depthLimit = 40

    private func run<Value>(_ work: @escaping () -> Value) async -> Value {
        await withCheckedContinuation { continuation in queue.async { continuation.resume(returning: work()) } }
    }
    func read(pid: Int32) async -> ClockNode? {
        await run { if case .tree(let node) = Self.windows(pid: pid) { return node }; return nil }
    }
    func alerts(pid: Int32) async -> ClockTimers.Alerts { await run { Self.windows(pid: pid) } }

    private static func windows(pid: Int32) -> ClockTimers.Alerts {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.6)
        var raw: CFTypeRef?
        switch AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw) {
        case .success: break
        case .noValue: return .none
        default: return .unreadable
        }
        guard let windows = raw as? [AXUIElement] else { return .unreadable }
        guard !windows.isEmpty else { return .none }
        var budget = nodeLimit, complete = true
        let limit = ProcessInfo.processInfo.systemUptime + 3
        let children = windows.map { node($0, depth: 0, budget: &budget, limit: limit, complete: &complete) }
        // Part of a window could hide the very thing a check is looking for.
        return complete ? .tree(ClockNode(role: "AXApplication", children: children)) : .unreadable
    }
    private static func node(_ element: AXUIElement, depth: Int, budget: inout Int, limit: Double, complete: inout Bool) -> ClockNode {
        budget -= 1
        guard budget > 0, depth < depthLimit, ProcessInfo.processInfo.systemUptime < limit else {
            complete = false
            return ClockNode(role: "")
        }
        AXUIElementSetMessagingTimeout(element, 0.6)
        let keys = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXIdentifierAttribute,
                    kAXSelectedAttribute, kAXChildrenAttribute, "AXStackingIdentifier"]
        var raw: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, keys as CFArray, [], &raw) == .success,
              let values = raw as? [AnyObject], values.count == keys.count else {
            complete = false
            return ClockNode(role: "")
        }
        // An attribute an element doesn't have comes back as an error value, not a string.
        func text(_ index: Int) -> String? { values[index] as? String }
        let role = text(0) ?? ""
        let value = text(3) ?? (values[3] as? NSNumber).map(\.stringValue)
        let on = (values[5] as? NSNumber)?.boolValue == true || ([kAXRadioButtonRole, kAXCheckBoxRole].contains(role) && value == "1")
        var names: CFArray?
        let actions = AXUIElementCopyActionNames(element, &names) == .success ? names as? [String] ?? [] : []
        var settable = DarwinBoolean(false)
        if actions.contains(kAXIncrementAction) || [kAXTextFieldRole, kAXSliderRole, kAXIncrementorRole, kAXPopUpButtonRole].contains(role) {
            AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable)
        }
        let children = (values[6] as? [AXUIElement] ?? []).map {
            node($0, depth: depth + 1, budget: &budget, limit: limit, complete: &complete)
        }
        return ClockNode(role: role, labels: [text(1), text(2)].compactMap { $0 }, value: value,
                         identifier: [text(4), text(7)].compactMap { $0 }.joined(separator: " "),
                         selected: on, settable: settable.boolValue, actions: actions, handle: element, children: children, axDescription: text(2))
    }

    func press(_ node: ClockNode, _ action: String) async -> ClockTimers.Press {
        await run {
            guard let element = Self.element(node) else { return .refused }
            AXUIElementSetMessagingTimeout(element, 2)
            switch AXUIElementPerformAction(element, action as CFString) {
            case .success: return .sent
            // These are answers from before any action ran.
            case .invalidUIElement, .actionUnsupported, .illegalArgument, .apiDisabled, .notImplemented: return .refused
            // A timeout can still have worked.
            default: return .unknown
            }
        }
    }
    func set(_ node: ClockNode, _ value: String) async -> Bool {
        await run {
            guard let element = Self.element(node) else { return false }
            AXUIElementSetMessagingTimeout(element, 1)
            return AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, value as CFString) == .success
        }
    }
    private static func element(_ node: ClockNode) -> AXUIElement? {
        guard let handle = node.handle, CFGetTypeID(handle) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(handle, to: AXUIElement.self)
    }
}
