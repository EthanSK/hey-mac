import SwiftUI

// Ethan wants to drag the window from “the animated part” too. A press that
// moves drags, like the title beside it. A press that stays put pours the lava.
// Decide from this view's own mouse events. There is no tracking loop, event
// monitor or captured pointer, so a missing release can't become a late click.
struct WaveformButton: NSViewRepresentable {
    let action: (NSView) -> Void
    final class Target: NSButton {
        static let slop: CGFloat = 3
        var onPress: ((NSView) -> Void)?
        private var press: NSEvent?
        @objc func activate() { onPress?(self) }
        override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }

        // The first press works on an inactive window. Keep AppKit's own
        // title-bar drag off this view, because it would swallow the click.
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }

        // The transparent button's default Accessibility press can dispatch
        // yet return false. Return the result of the one native action.
        override func accessibilityPerformPress() -> Bool {
            guard isEnabled, window != nil else { return false }
            return sendAction(action, to: target)
        }
        private func inside(_ event: NSEvent) -> Bool {
            window != nil && event.window === window && bounds.contains(convert(event.locationInWindow, from: nil))
        }
        override func mouseDown(with event: NSEvent) {
            press = isEnabled && inside(event) ? event : nil
        }
        override func mouseDragged(with event: NSEvent) {
            guard let start = press else { return }
            guard isEnabled, let window, start.window === window, event.window === window else {
                press = nil
                return
            }
            guard moved(event, from: start) else { return }
            // AppKit owns the pointer from here and may keep the release.
            press = nil
            window.performDrag(with: start)
        }
        override func mouseUp(with event: NSEvent) {
            guard let start = press else { return }
            press = nil
            guard isEnabled, inside(event), start.window === window, !moved(event, from: start) else { return }
            sendAction(action, to: target)
        }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            press = nil
        }
        private func moved(_ event: NSEvent, from start: NSEvent) -> Bool {
            let a = start.locationInWindow, b = event.locationInWindow
            return hypot(a.x - b.x, a.y - b.y) >= Self.slop
        }
    }
    func makeNSView(context: Context) -> Target {
        let button = Target(frame: .zero)
        button.title = ""
        button.isBordered = false
        button.isTransparent = true
        button.setButtonType(.momentaryChange)
        button.target = button
        button.action = #selector(Target.activate)
        // An Accessibility hit can land on the button or its cell.
        button.setAccessibilityIdentifier(HChatWindowDragArea.marker)
        button.setAccessibilityLabel("Pour blue lava")
        button.cell?.setAccessibilityIdentifier(HChatWindowDragArea.marker)
        button.cell?.setAccessibilityLabel("Pour blue lava")
        button.toolTip = "Click to pour slow blue lava. Drag to move this window."
        return button
    }
    func updateNSView(_ button: Target, context: Context) { button.onPress = action }
}

// Ethan wants the window buttons and the app name on the same centre line.
// A hidden native title bar alone puts the buttons 14 pt from the top of a
// 42 pt header. Let AppKit position and operate its own buttons in the compact
// title bar, then fit our artwork to their actual centre on this SDK and Mac.
struct WindowTitlebarAlignment: NSViewRepresentable {
    static let compactHeight: CGFloat = 38
    @Binding var height: CGFloat

    final class Attachment: NSView {
        var measured: ((CGFloat) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, window.styleMask.contains([.titled, .fullSizeContentView]) else { return }
            // SwiftUI finishes installing its window style after attaching the view.
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                if window.toolbar == nil {
                    window.toolbarStyle = .unifiedCompact
                    window.titlebarSeparatorStyle = .none
                    window.toolbar = NSToolbar(identifier: "HeyComputerWindowHeader")
                }
                guard !window.styleMask.contains(.fullScreen),
                      let close = window.standardWindowButton(.closeButton) else { return }
                window.contentView?.superview?.layoutSubtreeIfNeeded()
                let centre = window.frame.height - close.convert(close.bounds, to: nil).midY
                guard (16...26).contains(centre) else { return }
                self.measured?(centre * 2)
            }
        }
    }

    func makeNSView(context: Context) -> Attachment { Attachment() }
    func updateNSView(_ view: Attachment, context: Context) {
        view.measured = { if height != $0 { height = $0 } }
    }
}

// Ethan's waveform Easter egg. Only a click pours. The empty lamp has no
// layers, timer, display link, additional meter or running animation.
struct HChatHeaderBar: ViewModifier {
    let title: String
    var settings: (() -> Void)?
    @State private var tap = LavaLamp.Tap()
    @State private var headerHeight = WindowTitlebarAlignment.compactHeight
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                HChatWindowHeader(title: title, height: headerHeight, settings: settings, pourLava: { waveform in
                    tap.lamp?.pour(from: waveform)
                })
                .background(WindowTitlebarAlignment(height: $headerHeight).accessibilityHidden(true))
            }
            .overlay {
                LavaLamp(tap: tap, still: still || contrast == .increased, dark: scheme == .dark)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
    }
}

// Ethan's “full slow motion lava lamp liquid gel bubbles” that “float
// downwards from the thingy” and “interact with each other”. Each click works
// out one short, viscous flow and hands its finished poses to Core Animation.
// Gel already on its way is only read, so another click can cling to it
// without restarting it. x = 0 is the middle of the page throughout.
enum LavaFlow {
    // Every layer shares this clock. Straight steps between the same instants
    // keep a neck attached to both of its drops.
    static let step: CFTimeInterval = 0.1

    struct Pose {
        let centre: CGPoint
        let size: CGSize // Half the width and height.

        func radius(at angle: CGFloat) -> CGFloat {
            1 / hypot(cos(angle) / size.width, sin(angle) / size.height)
        }

        // A point on the surface and the direction the surface runs there.
        func edge(at angle: CGFloat, turning: CGFloat) -> (point: CGPoint, tangent: CGVector) {
            let r = radius(at: angle)
            let nx = cos(angle) / (size.width * size.width)
            let ny = sin(angle) / (size.height * size.height)
            let length = hypot(nx, ny)
            return (CGPoint(x: centre.x + r * cos(angle), y: centre.y + r * sin(angle)),
                    CGVector(dx: turning * ny / length, dy: -turning * nx / length))
        }
    }

    struct Drop {
        let radius: CGFloat
        let first: Int
        let poses: [Pose]
        var last: Int { first + poses.count - 1 }
        func pose(at tick: Int) -> Pose? {
            poses.indices.contains(tick - first) ? poses[tick - first] : nil
        }
    }

    struct Neck {
        let first: Int
        let paths: [CGPath]
    }

    // How two drops face each other. The seam is where their surfaces cross,
    // or the matching point in the gap. A neck thins until it passes its reach.
    struct Contact {
        let axis, distance, near, far, gap, reach, seam, waist: CGFloat

        init(_ a: Pose, _ b: Pose) {
            let dx = b.centre.x - a.centre.x, dy = b.centre.y - a.centre.y
            axis = atan2(dy, dx)
            distance = max(0.001, hypot(dx, dy))
            near = a.radius(at: axis)
            far = b.radius(at: axis)
            gap = distance - near - far
            reach = 0.7 * (near + far)
            let thick = 0.46 * min(near, far)
            if distance <= abs(near - far) {
                // One drop has swallowed the other.
                seam = near > far ? near : -near
                waist = 0
                return
            }
            seam = (distance * distance + near * near - far * far) / (2 * distance)
            if gap > 0 {
                let left = max(0, 1 - gap / reach)
                waist = max(min(0.8, thick), thick * pow(left, 1.4))
            } else {
                // Fill the crease without bulging past the two outlines.
                let slope = acos(LavaFlow.limit((near - far) / distance))
                let hull = max(0, near - seam * cos(slope)) / max(0.01, sin(slope))
                let chord = max(0, near * near - seam * seam)
                waist = min(0.94 * hull, sqrt(chord + thick * thick))
            }
        }
    }

    private struct Seed {
        let radius, bar, lane, delay, hang, phase: CGFloat
    }

    // The first drop leaves the tallest bar, with a smaller one hanging on to
    // it. They swing in opposite directions, so the strand stretches, splits
    // and gathers again lower down. `bar` is the place along the waveform.
    private static let seeds = [
        Seed(radius: 25, bar: 0.54, lane: -6, delay: 0, hang: 0, phase: -2.6),
        Seed(radius: 15, bar: 0.52, lane: 10, delay: 0.5, hang: 0.5, phase: 0.54),
        Seed(radius: 19, bar: 0.26, lane: -16, delay: 0.9, hang: 0.3, phase: -0.4),
        Seed(radius: 10, bar: 0.50, lane: 18, delay: 1.3, hang: 0.9, phase: 1.5),
        Seed(radius: 7, bar: 0.30, lane: 2, delay: 1.7, hang: 0.9, phase: 2.4)
    ]

    private struct Mover {
        let seed: Seed
        let start: CGPoint
        let radius, lane, floor, pace, phase: CGFloat
        let first, count: Int
        var centre: CGPoint
        var velocity = CGVector.zero
        var poses: [Pose] = []

        func lives(at tick: Int) -> Bool { tick >= first && tick < first + count }
        private func age(at tick: Int) -> CGFloat { CGFloat(tick - first) * CGFloat(LavaFlow.step) }
        private func swing(_ age: CGFloat, _ period: CGFloat) -> CGFloat {
            sin(2 * .pi * age / period + phase)
        }

        // Swell out of the waveform, then thin away in the middle of the page.
        mutating func record(at tick: Int) {
            let age = self.age(at: tick)
            let left = CGFloat(count - 1) * CGFloat(LavaFlow.step) - age
            let r = max(0.3, radius * LavaFlow.ease(age / 2.2) * LavaFlow.ease(left / 3.2))
            let pull = 0.10 * velocity.dy / pace + 0.05 * swing(age, 3.7)
            let stretch = sqrt(1 + pull)
            poses.append(Pose(centre: centre, size: CGSize(width: r / stretch, height: r * stretch)))
        }

        mutating func move(at tick: Int, push: CGVector) {
            let age = self.age(at: tick)
            let left = (floor - centre.y) / (floor - start.y)
            // Bigger gel sinks faster and slows down before it settles.
            let weight = 0.62 + 0.6 * seed.radius / 25
            let hang = LavaFlow.ease((age - seed.hang) / 2.4)
            let settle = min(1, max(0.1, left / 0.3))
            let sink = weight * (1 + 0.3 * swing(age, 5.3)) * hang * settle
            let way = LavaFlow.ease(1 - left)
            let sway = 7 * way * swing(age, 6.7)
            let aim = start.x + (lane - start.x) * way + sway
            let wanted = CGVector(dx: (aim - centre.x) * 1.2 + push.dx * pace, dy: (sink + push.dy) * pace)
            // Thick liquid takes about half a second to answer.
            velocity.dx += (wanted.dx - velocity.dx) * 0.16
            velocity.dy += (wanted.dy - velocity.dy) * 0.16
            velocity.dy = max(0, velocity.dy)
            centre.x += velocity.dx * CGFloat(LavaFlow.step)
            centre.y += velocity.dy * CGFloat(LavaFlow.step)
        }
    }

    static func ease(_ t: CGFloat) -> CGFloat {
        let x = min(1, max(0, t))
        return x * x * (3 - 2 * x)
    }
    static func limit(_ x: CGFloat) -> CGFloat { min(1, max(-1, x)) }

    // Cling at a distance, nestle when touching and give way when squashed.
    private static func crowd(_ own: Pose, _ other: Pose) -> CGVector {
        let contact = Contact(own, other)
        let small = min(contact.near, contact.far)
        let nestle = -0.35 * small
        var pull: CGFloat = 0
        if contact.gap < nestle {
            pull = -0.5 * min(1, (nestle - contact.gap) / small)
        } else if contact.gap < contact.reach {
            let x = (contact.gap - nestle) / (contact.reach - nestle)
            pull = 0.24 * x * (1 - x)
        }
        // Small gel follows big gel, rather than the other way round.
        pull *= 2 * contact.far / (contact.near + contact.far)
        return CGVector(dx: cos(contact.axis) * pull, dy: sin(contact.axis) * pull)
    }

    static func pour(_ turn: Int, from spout: CGRect, page: CGSize, at tick: Int,
                     among others: [Drop] = [], limit: Int = .max) -> [Drop] {
        let scale: CGFloat = min(1, max(0.6, min(page.width / 480, page.height / 600)))
        let depth: CGFloat = page.height - spout.maxY
        let variety: CGFloat = sin(CGFloat(turn) * 2.4)
        let mirror: CGFloat = turn.isMultiple(of: 2) ? 1 : -1
        var movers = [Mover]()
        for (index, seed) in seeds.prefix(limit).enumerated() {
            let phase: CGFloat = seed.phase + 0.5 * variety
            let start = CGPoint(x: spout.minX + spout.width * (seed.bar + 0.03 * variety), y: spout.maxY - 6)
            let rest: CGFloat = 0.60 + 0.05 * sin(phase) + 0.08 * variety
            let floor: CGFloat = spout.maxY + depth * rest
            // A very wide window has a long way to go. Never rush sideways.
            let travel: CGFloat = floor - start.y
            let aim: CGFloat = (seed.lane * mirror + 9 * variety) * scale
            let lane: CGFloat = start.x + min(travel, max(-travel, aim - start.x))
            let life: CGFloat = 14.6 + 0.5 * CGFloat(index % 3)
            movers.append(Mover(seed: seed, start: start, radius: seed.radius * scale, lane: lane, floor: floor,
                                pace: depth * 0.05, phase: phase,
                                first: tick + Int((seed.delay / CGFloat(step)).rounded()),
                                count: Int((life / CGFloat(step)).rounded()) + 1, centre: start))
        }
        let end = movers.map { $0.first + $0.count - 1 }.max() ?? tick
        for now in tick...end {
            let alive = movers.indices.filter { movers[$0].lives(at: now) }
            for i in alive { movers[i].record(at: now) }
            let around = others.compactMap { $0.pose(at: now) }
            for i in alive {
                guard let own = movers[i].poses.last else { continue }
                var push = CGVector.zero
                let company = around + alive.filter { $0 != i }.compactMap { movers[$0].poses.last }
                for other in company {
                    let nudge = crowd(own, other)
                    push.dx += nudge.dx
                    push.dy += nudge.dy
                }
                movers[i].move(at: now, push: push)
            }
        }
        return movers.map { Drop(radius: $0.radius, first: $0.first, poses: $0.poses) }
    }

    // One small shape under the waveform for Reduce Motion and Increase
    // Contrast. It stays in the page's top margin, above the first words.
    static func bead(under spout: CGRect, at tick: Int) -> (drops: [Drop], necks: [Neck]) {
        let parts: [(x: CGFloat, radius: CGFloat)] = [(-12, 5), (0, 7), (12, 4)]
        let poses = parts.map { part in
            Pose(centre: CGPoint(x: spout.minX + spout.width * 0.54 + part.x, y: spout.maxY + 6),
                 size: CGSize(width: part.radius, height: part.radius))
        }
        let drops = zip(parts, poses).map { Drop(radius: $0.radius, first: tick, poses: [$1]) }
        let necks = zip(poses, poses.dropFirst()).map { a, b in
            Neck(first: tick, paths: [neck(a, b, waist: Contact(a, b).waist, pull: 1)])
        }
        return (drops, necks)
    }

    // Join on touch, thicken slowly, thin as the drops part, then snap and
    // draw both ends back in. A pair can meet more than once.
    static func necks(_ a: Drop, _ b: Drop) -> [Neck] {
        let start = max(a.first, b.first), end = min(a.last, b.last)
        guard start < end else { return [] }
        var found = [Neck](), paths = [CGPath]()
        var joined = false
        var waist: CGFloat = 0, pull: CGFloat = 0
        for tick in start...end {
            let p = a.poses[tick - a.first], q = b.poses[tick - b.first]
            let contact = Contact(p, q)
            if !joined {
                joined = contact.gap < 1
                pull *= 0.7
            } else if contact.gap > contact.reach {
                joined = false
                waist = 0
            } else {
                waist += (contact.waist - waist) * (contact.waist > waist ? 0.3 : 0.8)
                pull += (1 - pull) * 0.5
            }
            if joined || pull > 0.03 {
                paths.append(neck(p, q, waist: waist, pull: pull))
            } else if !paths.isEmpty {
                pull = 0
                paths.append(neck(p, q, waist: 0, pull: 0))
                found.append(Neck(first: tick - paths.count + 1, paths: paths))
                paths = []
            }
        }
        if paths.count > 1 { found.append(Neck(first: end - paths.count + 1, paths: paths)) }
        return found
    }

    private struct Horn { let base, leave, arrive, tip: CGPoint }

    // Two horns meet at the waist. Each leaves its drop along the surface, so
    // the join has no corner. Both parts keep the same points whether joined
    // or apart, which lets Core Animation blend from any pose to the next.
    static func neck(_ a: Pose, _ b: Pose, waist: CGFloat, pull: CGFloat) -> CGPath {
        let c = Contact(a, b)
        let slope: CGFloat = acos(limit((c.near - c.far) / c.distance))
        let creaseA: CGFloat = acos(limit(c.seam / c.near))
        let creaseB: CGFloat = acos(limit((c.distance - c.seam) / c.far))
        let slack: CGFloat = min(1, max(0, c.gap / c.reach))
        let spread: CGFloat = 0.62 * pull * (1 - 0.45 * slack)
        let turnA: CGFloat = creaseA + (slope - creaseA) * spread
        let turnB: CGFloat = creaseB + (.pi - slope - creaseB) * spread
        // Overlap the tips slightly to avoid a hairline down the waist.
        let faceB: CGFloat = c.distance - c.far
        let tipA: CGFloat = c.near + (c.seam + 0.6 - c.near) * pull
        let tipB: CGFloat = faceB + (c.seam - 0.6 - faceB) * pull
        let along = CGVector(dx: cos(c.axis), dy: sin(c.axis))

        func side(_ s: CGFloat) -> (a: Horn, b: Horn) {
            let from = a.edge(at: c.axis + s * turnA, turning: s)
            let to = b.edge(at: c.axis + .pi - s * turnB, turning: -s)
            let dx = to.point.x - from.point.x, dy = to.point.y - from.point.y
            let span = max(0.001, hypot(dx, dy))
            let lx: CGFloat = along.dx * (1 - pull) + dx / span * pull
            let ly: CGFloat = along.dy * (1 - pull) + dy / span * pull
            let length = max(0.001, hypot(lx, ly))
            func horn(_ edge: (point: CGPoint, tangent: CGVector), _ x: CGFloat, _ way: CGFloat) -> Horn {
                let tip = CGPoint(x: a.centre.x + along.dx * x - along.dy * s * waist,
                                  y: a.centre.y + along.dy * x + along.dx * s * waist)
                let handle: CGFloat = 0.42 * hypot(tip.x - edge.point.x, tip.y - edge.point.y)
                return Horn(base: edge.point,
                            leave: CGPoint(x: edge.point.x + edge.tangent.dx * handle,
                                           y: edge.point.y + edge.tangent.dy * handle),
                            arrive: CGPoint(x: tip.x - lx / length * handle * way,
                                            y: tip.y - ly / length * handle * way),
                            tip: tip)
            }
            return (horn(from, tipA, 1), horn(to, tipB, -1))
        }

        let path = CGMutablePath()
        func add(_ first: Horn, _ second: Horn) {
            path.move(to: first.base)
            path.addCurve(to: first.tip, control1: first.leave, control2: first.arrive)
            path.addLine(to: second.tip)
            path.addCurve(to: second.base, control1: second.arrive, control2: second.leave)
            path.closeSubpath()
        }
        // Wind both parts the same way or their overlap would cancel out.
        let one = side(1), two = side(-1)
        add(one.a, two.a)
        add(two.b, one.b)
        return path
    }
}

// The drops and necks together mask one sheet of ink, so joined gel shares a
// single surface. The ink, its order down the page and the moving gleam come
// from the blades at the window's edges.
struct LavaLamp: NSViewRepresentable {
    // The waveform talks straight to its lamp. A click never rebuilds the page.
    final class Tap { weak var lamp: Host? }
    let tap: Tap
    let still, dark: Bool

    func makeNSView(context: Context) -> Host { Host() }
    func updateNSView(_ lamp: Host, context: Context) {
        tap.lamp = lamp
        lamp.style(still: still, dark: dark)
    }
    static func dismantleNSView(_ lamp: Host, coordinator: ()) { lamp.drain() }

    // Solid beside the waveform, then thin enough to read the page through.
    // Primary text keeps at least 4.5:1 through the brightest part of the gel.
    static func veil(dark: Bool) -> CGFloat { dark ? 0.32 : 0.40 }
    static func glow(dark: Bool) -> CGFloat { dark ? 0.35 : 0.60 }

    final class Host: NSView {
        // A full pour at first, then smaller additions as the lamp fills.
        // Keep the cost bounded even when the user clicks continuously.
        static let capacity = 30
        static let bridges = 90

        private struct Pour {
            let id, last, necks: Int
            let drops: [LavaFlow.Drop]
            let layers: [CALayer]
        }

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        let shapes = CALayer()
        let glows = CALayer()
        private let glass = CALayer()
        private let gel = CALayer()
        private let ink = CAGradientLayer()
        private let veil = CAGradientLayer()
        private var gleam: CALayer?
        private var pours: [Pour] = []
        private var turn = 0
        private var mouth: CGFloat = 0
        private(set) var still = false
        private(set) var dark = false
        var drops: [LavaFlow.Drop] { pours.flatMap(\.drops) }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.masksToBounds = true
            setAccessibilityElement(false)
            ink.locations = [0, 0.4, 0.8]
            gel.addSublayer(ink)
            gel.addSublayer(glows)
            gel.mask = shapes
            glass.addSublayer(gel)
            glass.mask = veil
            colour()
        }
        required init?(coder: NSCoder) { nil }

        func style(still: Bool, dark: Bool) {
            if self.still != still {
                self.still = still
                drain()
            }
            if self.dark != dark {
                self.dark = dark
                quietly { colour() }
            }
        }

        func pour(from waveform: NSView) {
            guard window != nil, waveform.window === window else { return }
            pour(from: convert(waveform.bounds, from: waveform))
        }

        func pour(from spout: CGRect, at now: CFTimeInterval = CACurrentMediaTime()) {
            let tick = Int((now / LavaFlow.step).rounded(.up))
            if still && !pours.isEmpty { return }
            for old in pours where old.last < tick { settle(old.id) }
            let older = drops
            let room = Self.capacity - older.count
            guard room > 0, bounds.width > 0, bounds.height > spout.maxY + 40 else { return }

            let place = spout.offsetBy(dx: -bounds.midX, dy: 0)
            let fresh: [LavaFlow.Drop]
            var necks: [LavaFlow.Neck] = []
            if still {
                let bead = LavaFlow.bead(under: place, at: tick)
                fresh = bead.drops
                necks = bead.necks
            } else {
                let amount = older.count < 10 ? room : (older.count < 16 ? 2 : 1)
                fresh = LavaFlow.pour(turn, from: place, page: bounds.size, at: tick, among: older, limit: min(room, amount))
                let spare = Self.bridges - pours.reduce(0) { $0 + $1.necks }
                if spare > 0 {
                    for (i, drop) in fresh.enumerated() {
                        for other in older + fresh[..<i] { necks += LavaFlow.necks(drop, other) }
                    }
                    if necks.count > spare {
                        necks = Array(necks.sorted { $0.paths.count > $1.paths.count }.prefix(spare))
                    }
                }
            }

            turn += 1
            mouth = spout.maxY
            quietly { if pours.isEmpty { fill() } else { arrange() } }
            let id = turn
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            // Core Animation says when this pour has gone. No timer waits for it.
            CATransaction.setCompletionBlock { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.settle(id)
                }
            }
            let layers: [CALayer] = fresh.flatMap { form($0) } + necks.map { bridge($0) }
            pours.append(Pour(id: id, last: fresh.map(\.last).max() ?? tick, necks: necks.count,
                              drops: fresh, layers: layers))
            if still {
                let fade = CAKeyframeAnimation(keyPath: "opacity")
                fade.values = [0, 1, 1, 0]
                fade.keyTimes = [0, 0.2, 0.7, 1]
                fade.duration = 1.6
                glass.opacity = 0
                glass.add(fade, forKey: "fade")
            }
            CATransaction.commit()
        }

        // Moving a round layer costs the compositor less than redrawing a path.
        private func form(_ drop: LavaFlow.Drop) -> [CALayer] {
            let side = 2 * drop.radius
            let body = CALayer()
            body.bounds.size = CGSize(width: side, height: side)
            body.cornerRadius = drop.radius
            body.backgroundColor = NSColor.black.cgColor
            // A pale heart, low in the drop like the pale tip of a blade. It
            // fades out inside its own square and never shows an edge in a neck.
            let glow = CAGradientLayer()
            glow.type = .radial
            glow.bounds.size = CGSize(width: side * 1.25, height: side * 1.25)
            glow.startPoint = CGPoint(x: 0.47, y: 0.55)
            glow.endPoint = CGPoint(x: 0.91, y: 0.99)
            glow.locations = [0, 0.5, 1]
            glow.colors = heart

            func scale(_ pose: LavaFlow.Pose) -> CATransform3D {
                CATransform3DMakeScale(pose.size.width / drop.radius, pose.size.height / drop.radius, 1)
            }
            let places = drop.poses.map { NSValue(point: $0.centre) }
            let sizes = drop.poses.map { NSValue(caTransform3D: scale($0)) }
            let pair: [CALayer] = [body, glow]
            for layer in pair {
                if let end = drop.poses.last {
                    layer.position = end.centre
                    // Out of sight before its turn and after it thins away.
                    layer.transform = still ? scale(end) : CATransform3DMakeScale(0.001, 0.001, 1)
                }
                run("position", places, from: drop.first, on: layer)
                run("transform", sizes, from: drop.first, on: layer)
            }
            shapes.addSublayer(body)
            glows.addSublayer(glow)
            return pair
        }

        private func bridge(_ neck: LavaFlow.Neck) -> CALayer {
            let shape = CAShapeLayer()
            shape.contentsScale = window?.backingScaleFactor ?? 2
            if still { shape.path = neck.paths.first }
            run("path", neck.paths, from: neck.first, on: shape)
            shapes.addSublayer(shape)
            return shape
        }

        private func run(_ property: String, _ values: [Any], from tick: Int, on layer: CALayer) {
            guard values.count > 1 else { return }
            let track = CAKeyframeAnimation(keyPath: property)
            track.values = values
            track.beginTime = layer.convertTime(Double(tick) * LavaFlow.step, from: nil)
            track.duration = Double(values.count - 1) * LavaFlow.step
            layer.add(track, forKey: property)
        }

        private func settle(_ id: Int) {
            guard let index = pours.firstIndex(where: { $0.id == id }) else { return }
            let spent = pours.remove(at: index)
            quietly { for layer in spent.layers { layer.removeFromSuperlayer() } }
            if pours.isEmpty { drain() }
        }

        func drain() {
            pours.removeAll()
            quietly {
                shapes.sublayers = nil
                glows.sublayers = nil
                gleam?.removeFromSuperlayer()
                gleam = nil
                glass.removeFromSuperlayer()
                glass.removeAllAnimations()
                glass.opacity = 1
            }
        }

        private func fill() {
            if !still {
                let light = MarginGleam.stream(height: bounds.height, slot: 1)
                light.position.x = 0
                gel.addSublayer(light)
                gleam = light
            }
            layer?.addSublayer(glass)
            arrange()
        }

        // Keep x = 0 on the middle of the page. A resize slides the gel along
        // with it and leaves every running animation alone.
        private func arrange() {
            let page = CGRect(x: -bounds.midX, y: 0, width: bounds.width, height: bounds.height)
            let sheets: [CALayer] = [glass, gel, shapes, glows, ink, veil]
            for sheet in sheets {
                sheet.anchorPoint = .zero
                sheet.bounds = page
                sheet.position = sheet === glass ? .zero : page.origin
            }
            gleam?.bounds.size.width = page.width
            let height = max(1, page.height)
            veil.locations = [0, max(0, mouth - 4) / height, (mouth + 18) / height, 1].map { NSNumber(value: Double($0)) }
        }

        override func layout() {
            super.layout()
            if glass.superlayer != nil { quietly { arrange() } }
        }

        private var heart: [CGColor] {
            let pale = NSColor(VoiceMargin.gradient(dark: dark, frame: HChatFrame()).stops[2].color)
            return [1, 0.5, 0].map { pale.withAlphaComponent($0 * LavaLamp.glow(dark: dark)).cgColor }
        }

        private func colour() {
            ink.colors = VoiceMargin.gradient(dark: dark, frame: HChatFrame()).stops.map { NSColor($0.color).cgColor }
            let page = LavaLamp.veil(dark: dark)
            veil.colors = [0.92, 0.92, page, page].map { NSColor.black.withAlphaComponent($0).cgColor }
            for case let glow as CAGradientLayer in glows.sublayers ?? [] { glow.colors = heart }
        }

        private func quietly(_ work: () -> Void) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            work()
            CATransaction.commit()
        }

        // Nobody can see a covered, hidden or closed window's lava.
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            let name = NSWindow.didChangeOcclusionStateNotification
            NotificationCenter.default.removeObserver(self, name: name, object: nil)
            if newWindow !== window { drain() }
            if let newWindow {
                NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged), name: name, object: newWindow)
            }
        }
        @objc private func visibilityChanged(_ notification: Notification) {
            if window?.occlusionState.contains(.visible) != true { drain() }
        }
    }
}
