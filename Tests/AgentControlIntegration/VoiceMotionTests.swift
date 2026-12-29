import AppKit
import SwiftUI
import XCTest
@testable import HelloChat

@MainActor final class VoiceMotionTests: XCTestCase {
    private func tone(_ frequency: Double, rate: Double = 48_000) -> InputAudioLevel {
        var accumulator = InputAudioLevelAccumulator(sampleRate: rate)
        for n in 0..<Int(rate / 20) {
            accumulator.add(Float(0.15 * sin(2 * .pi * frequency * Double(n) / rate)), capturedAt: 2)
        }
        return accumulator.take(capturedAt: 2)
    }

    func testBandEnergyFollowsSoundWithoutChangingInputMeter() throws {
        let meter = AudioMeter()
        let motion = HChatMotion()
        meter.artworkLevel = motion.read
        for rate in [16_000.0, 44_100, 48_000] {
            let tones: [Double] = [100, 160, 220, 280, 360, 440, 520, 620, 720, 840, 960, 1090,
                                   1230, 1390, 1560, 1750, 1950, 2200, 2490, 2790, 3170, 3680, 4300]
            for (index, hz) in tones.enumerated() {
                let sample = tone(hz, rate: rate)
                XCTAssertEqual(sample.rmsAmplitude, 0.15/sqrt(2), accuracy: 0.000001)
                let higherPeak = InputAudioLevel(rmsAmplitude: 0.20, peakAmplitude: 1, capturedAt: 1.8)
                let merged = sample.preservingPeak(from: higherPeak)
                XCTAssertEqual(merged.bandPower, sample.bandPower)
                XCTAssertEqual(merged.peakAmplitude, 1)
                XCTAssertEqual(merged.bandPower[index], merged.bandPower.max())
                meter.show(merged, now: 2)
                XCTAssertEqual(meter.display.rmsDBFS, merged.rmsDBFS)
                XCTAssertGreaterThan(motion.current[index], 0.6)
                let frame = HChatFrame(bands: motion.current)
                let heights = (0..<23).map { frame.height(40, position: CGFloat($0) / 22) }
                let strongest = try XCTUnwrap(heights.firstIndex(of: heights.max()!))
                XCTAssertEqual(strongest, index, "Rate \(rate), tone \(hz)")
                XCTAssertEqual(heights[index < 11 ? 22 : 0], HChatFrame().height(40, position: 0), accuracy: 0.01)
                meter.reset()
                XCTAssertEqual(motion.current, .zero)
            }
        }
        meter.show(tone(940), now: 3)
        XCTAssertEqual(motion.current, .zero, "Expired readings cannot move the wave")
        motion.read(tone(100).bandPower)
        let high = motion.current
        motion.read(.zero)
        XCTAssertGreaterThan(motion.current[0], 0)
        XCTAssertLessThan(motion.current[0], high[0])
        for _ in 0..<15 { motion.read(.zero) }
        XCTAssertEqual(motion.current, .zero)
        let rest = HChatFrame()
        let speaking = HChatFrame(bands: VoicePowers(repeating: 1))
        for h: CGFloat in [6, 29, 40, 69, 92] {
            XCTAssertLessThan(rest.height(h, position: 0.5), 63)
            XCTAssertGreaterThan(speaking.height(h, position: 0.5), h)
            XCTAssertLessThanOrEqual(speaking.height(h, position: 0.5), 96)
        }
    }

    func testQuietBandDoesNotFollowAnUnrelatedLoudTone() throws {
        func frame(_ bass: Double) -> InputAudioLevel {
            var meter = InputAudioLevelAccumulator(sampleRate: 48_000)
            for i in 0..<2400 {
                let t = 2 * Double.pi * Double(i) / 48000
                meter.add(Float(bass * sin(160 * t) + 0.025 * sin(4400 * t)), capturedAt: 1)
            }
            return meter.take(capturedAt: 1)
        }
        let high = HChatMotion(), mixed = HChatMotion()
        high.read(frame(0).bandPower)
        mixed.read(frame(0.5).bandPower)
        XCTAssertGreaterThan(mixed.current[1], high.current[1] + 0.6)
        XCTAssertEqual(mixed.current[22], high.current[22], accuracy: 0.005)
        XCTAssertGreaterThan(high.current[22], 0.75)
        XCTAssertLessThan(mixed.current[12], 0.02)
    }

    func testRestingWaveHasTwoDistinctCrestsAndAFallingTail() {
        let bars = VoiceWave.restingLevels
        XCTAssertEqual(bars.count, 23)
        let frame = HChatFrame()
        let heights = bars.enumerated().map { i, bar in
            frame.height(bar, position: CGFloat(i) / 22)
        }
        let peaks = (1..<(heights.count - 1)).filter { i in
            heights[i] > heights[i - 1] && heights[i] > heights[i + 1]
        }
        XCTAssertEqual(peaks.count, 2)
        guard let first = peaks.first, let second = peaks.last, first < second else { return }
        XCTAssertLessThan(heights[first], heights[second])
        XCTAssertLessThan(heights[first...second].min()!, heights[first] * 0.6)
        for i in (second + 1)..<heights.count {
            XCTAssertLessThan(heights[i], heights[i - 1])
        }
    }

    func testUpperSpeechHasHeadroomAndStillReachesTheLastBar() {
        for rate in [8000.0, 16000, 44100, 48000] {
            let upper = tone(3760, rate: rate).bandPower
            let treble = tone(3950, rate: rate).bandPower
            XCTAssertEqual(upper[21], upper.max())
            XCTAssertEqual(treble[22], treble.max())
        }
        let motion = HChatMotion()
        var power = VoicePowers.zero
        power[22] = pow(10.0, -3.4)
        for _ in 0..<4 { motion.read(power) }
        XCTAssertEqual(motion.current[22], 0.92, accuracy: 0.01)
        XCTAssertEqual(motion.current[21], 0)
    }

    func testSpeakingRangeFillsHeaderWithoutLiftingSilence() {
        for (hz, amplitude, index) in [(160.0, 0.070, 1), (1390, 0.045, 13), (3950, 0.037, 22), (7000, 0.037, 22)] {
            let motion = HChatMotion()
            var meter = InputAudioLevelAccumulator(sampleRate: 48_000)
            for n in 0..<2400 {
                meter.add(Float(amplitude * sin(2 * .pi * hz * Double(n) / 48_000)), capturedAt: 1)
            }
            let reading = meter.take(capturedAt: 1)
            for _ in 0..<2 { motion.read(reading.bandPower) }
            XCTAssertEqual(reading.rmsAmplitude, amplitude / sqrt(2), accuracy: 0.0001)
            XCTAssertGreaterThan(HChatFrame(bands: motion.current).height(5, position: CGFloat(index) / 22), 92)
            XCTAssertEqual(motion.current[index == 1 ? 22 : 1], 0)
            motion.rest()
            motion.read(VoicePowers(repeating: 0.000001))
            XCTAssertEqual(motion.current, .zero)
        }
    }

    func testEachCommandUsesItsOwnSavedColourIncludingGroupsAndCustoms() throws {
        let domain = "com.ethansk.HelloChat.test.colour." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        var keys = Set<String>()
        for command in HomeCommand.all {
            let entry = CommandPulse.home(command)
            XCTAssertTrue(keys.insert(entry.key).inserted)
            for slot in command.slots {
                XCTAssertEqual(CommandPulse.spoken(slot.rawValue, cue: .slot(slot)), entry)
            }
        }
        XCTAssertEqual(CommandPulse.spoken("speakerOutput", cue: .dedicated(.speakerOutput)), .home(.speakerOutput))
        XCTAssertEqual(CommandPulse.spoken(MicLightAction.key, cue: nil), .micLight)
        XCTAssertTrue(keys.insert(CommandPulse.micLight.key).inserted)
        XCTAssertEqual(CommandPulse.spoken("notificationOpenChat", cue: .dedicated(.notificationChat)), .notification(.openChat))
        for control in NotificationReplyControl.allCases { XCTAssertTrue(keys.insert(CommandPulse.notification(control).key).inserted) }
        for argument in ["one","two"] {
            let identity = CustomCommandSound.Identity(name: "Same", executable: "/usr/bin/true", arguments: [argument], workingDirectory: "")
            let entry = CommandPulse.custom(identity)
            XCTAssertTrue(keys.insert(entry.key).inserted)
            XCTAssertEqual(CommandPulse.spoken("customScript", cue: .custom(identity)), entry)
        }
        let one = CommandPulse.home(.speakerOutput)
        XCTAssertEqual(one.selected(in: defaults), one.suggested)
        defaults.set("jade", forKey: one.key)
        XCTAssertEqual(CommandPulse.home(.speakerOutput).selected(in: defaults), .jade)
        XCTAssertEqual(CommandPulse.micLight.selected(in: defaults), .amber)
        defaults.set("unknown", forKey: one.key)
        XCTAssertEqual(one.selected(in: defaults), one.suggested)
    }

    func testShouldersCurveBackAtBothEnds() {
        let size = CGSize(width: 480, height: 390)
        XCTAssertEqual(HallDepth.parallax(nil, size: size), .zero)
        XCTAssertEqual(HallDepth.parallax(CGPoint(x: 240, y: 195), size: size), .zero)
        XCTAssertEqual(HallDepth.parallax(CGPoint(x: 500, y: -1), size: size), CGSize(width: 1.5, height: -2.5))
        let box = CGRect(x: 3, y: 5, width: 16, height: 320)
        let outline = HChatPillar().path(in: box)
        // Sample both shoulders over tens of points. Short round tabs and
        // straight-sided triangles each miss part of this profile. — GPT-6.3 Astra
        func breadth(at fraction: CGFloat) -> CGFloat {
            let y = box.minY + fraction * box.height
            return CGFloat((0..<160).prefix {
                outline.contains(CGPoint(x: box.minX + CGFloat($0) / 10 + 0.05, y: y))
            }.count) / 10
        }
        XCTAssertLessThan(breadth(at: 0.01), 1.4)
        XCTAssertLessThan(breadth(at: 0.99), 1)
        XCTAssertTrue((7...11).contains(breadth(at: 0.1)))
        XCTAssertGreaterThan(breadth(at: 0.36), 15.8)
        XCTAssertGreaterThan(breadth(at: 0.6), 13)
        XCTAssertTrue((4...8).contains(breadth(at: 0.9)))
    }

    func testScrollParallaxClampsBounceAndWrapsWithoutAccumulatingTravel() {
        func phase(_ y: CGFloat, height: CGFloat = 3600, enabled: Bool = true) -> CGFloat {
            VoiceMargin.Scroll.distance(for: ScrollGeometry(contentOffset: CGPoint(x: 0, y: y),
                contentSize: CGSize(width: 480, height: height),
                contentInsets: EdgeInsets(top: 12, leading: 0, bottom: 8, trailing: 0),
                containerSize: CGSize(width: 480, height: 620)), enabled: enabled)
        }
        XCTAssertEqual(phase(-42), 0)
        XCTAssertEqual(phase(-12), 0)
        XCTAssertEqual(phase(188), 200, accuracy: 0.01)
        XCTAssertEqual(phase(188, enabled: false), 0)
        XCTAssertEqual(phase(188, height: 300), 0)
        XCTAssertEqual(phase(3100), 3000, accuracy: 0.01)
        XCTAssertEqual(phase(2988), phase(3100))
    }

    // Measure the actual blue tips, not just a scroll callback. A grouped form
    // can contain a second scroll view for the transcript. — GPT-6.3 Astra
    func testOnlyOuterFormScrollMovesBothPaintedMargins() async throws {
        _ = NSApplication.shared
        let workspace = NSWorkspace.shared
        try XCTSkipIf(workspace.accessibilityDisplayShouldIncreaseContrast ||
                      workspace.accessibilityDisplayShouldReduceMotion, "Decorative motion is disabled")
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 480, height: 620),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView: Form {
            ScrollView { Color.clear.frame(height: 450) }.frame(height: 100)
            ForEach(0..<18) { _ in Color.clear.frame(height: 192) }
        }.hchatForm().environment(\.colorScheme, .light))
        window.contentView = view
        func settle() async throws {
            for _ in 0..<6 {
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(12))
            }
        }
        func boxes(_ node: NSView) -> [NSScrollView] {
            [node as? NSScrollView].compactMap { $0 } + node.subviews.flatMap(boxes)
        }
        func tips() throws -> [Int] {
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            return try [(3, 360), (476, 530)].map { x, end in
                try XCTUnwrap((0..<end).last { y in
                    guard let color = bitmap.colorAt(x: bitmap.pixelsWide * x / 480,
                        y: bitmap.pixelsHigh * y / 620)?.usingColorSpace(.sRGB) else { return false }
                    return color.blueComponent - color.redComponent > 0.32
                })
            }
        }
        func move(_ box: NSScrollView, to y: CGFloat) async throws {
            box.contentView.scroll(to: CGPoint(x: 0, y: y))
            box.reflectScrolledClipView(box.contentView)
            try await settle()
            XCTAssertEqual(box.documentVisibleRect.minY, y, accuracy: 1)
        }
        try await settle()
        let scrolls = boxes(view)
        let outer = try XCTUnwrap(scrolls.first { $0.bounds.height > 550 })
        let inner = try XCTUnwrap(scrolls.first { $0.bounds.height < 150 })
        let start = try tips()
        try await move(inner, to: 100)
        XCTAssertEqual(try tips(), start)
        for distance: CGFloat in [100, 200, 100, 0] {
            try await move(outer, to: distance)
            let after = try tips()
            for (idx, rate) in [0.46, 0.52].enumerated() {
                XCTAssertEqual(CGFloat(start[idx] - after[idx]), distance * rate, accuracy: 2)
            }
        }
        XCTAssertFalse(window.isVisible)
    }

    // Use each blade's real animation extrema, even if those extrema would
    // never coincide. Check its neighbour on either side of the repeat seam.
    func testBlueQueueKeepsBreathingRoomAtEveryScrollPhase() throws {
        for right in [false, true] {
            let stream = right ? VoiceMargin.right : VoiceMargin.left
            let host = RisingMargin.Host(stream: stream, trailing: right)
            let far = stream.pieces[0], near = stream.pieces[1]
            let bounds = try zip(stream.pieces, host.lanes).map { piece, lane -> ClosedRange<CGFloat> in
                XCTAssertNil(lane.animation(forKey: "rise"))
                let blade = try XCTUnwrap(lane.sublayers?.first)
                func peak(_ key: String) throws -> CGFloat {
                    let animation = try XCTUnwrap(blade.animation(forKey: key) as? CAKeyframeAnimation)
                    let values = try XCTUnwrap(animation.values as? [NSNumber])
                    return CGFloat(try XCTUnwrap(values.map { abs($0.doubleValue) }.max()))
                }
                let cursor = HallDepth.parallax(.zero, size: CGSize(width: 480, height: 640))
                let motion = try peak("surge") + abs(piece.travel) + abs(cursor.height * piece.sway)
                let swell = try (peak("swell") - 1) * piece.height
                let top = piece.y - swell * blade.anchorPoint.y - motion
                let bottom = piece.y + piece.height + swell * (1 - blade.anchorPoint.y) + motion
                XCTAssertLessThan(bottom, VoiceMargin.period)
                return top...bottom
            }
            var minimum = VoiceMargin.period
            for i in 0...4096 {
                let distance = VoiceMargin.period * CGFloat(i) / (4096 * stream.depth)
                let lead = stream.shift(distance, for: near) - stream.shift(distance, for: far)
                minimum = min(minimum, bounds[0].lowerBound - bounds[1].upperBound + lead,
                              VoiceMargin.period + bounds[1].lowerBound - bounds[0].upperBound - lead)
            }
            print("HCHAT_QUEUE", right ? "right" : "left", "minimum_gap", minimum)
            XCTAssertGreaterThan(minimum, 40)
        }
    }

    func testDepthAndRiseKeepTheSameOutlineWithoutRebuildingOnScroll() throws {
        for right in [false, true] {
            let stream = right ? VoiceMargin.right : VoiceMargin.left
            let pieces = stream.pieces
            let host = RisingMargin.Host(stream: stream, trailing: right)
            host.frame = NSRect(x: 0, y: 0, width: 24, height: 759)
            host.layout()
            func move(_ distance: CGFloat, active: Bool = true) {
                host.update(RisingMargin(stream: stream, distance: distance, trailing: right,
                                        active: active, signal: HChatFrame(), pointer: .zero, dark: false))
            }
            move(0)
            XCTAssertNil(host.hitTest(.zero))
            XCTAssertEqual(host.lanes.count, 2)
            let lanes = host.lanes
            let rise = try XCTUnwrap(host.flow.animation(forKey: "rise") as? CABasicAnimation)
            XCTAssertTrue(rise.isAdditive && rise.repeatCount.isInfinite)
            XCTAssertEqual(VoiceMargin.period / rise.duration, stream.rise, accuracy: 0.001)
            XCTAssertLessThan(stream.shift(200, for: pieces[0]), stream.shift(200, for: pieces[1]))
            move(200)
            for (lane, piece) in zip(lanes, pieces) {
                XCTAssertEqual(lane.position.y, -stream.shift(200, for: piece), accuracy: 0.0001)
                XCTAssertEqual(lane.instanceCount, 3)
                XCTAssertEqual(try XCTUnwrap(rise.toValue as? CGFloat), -lane.instanceTransform.m42)
                let blade = try XCTUnwrap(lane.sublayers?.first as? CAGradientLayer)
                let path = try XCTUnwrap((blade.mask as? CAShapeLayer)?.path)
                XCTAssertEqual(path, HChatPillar().path(in: blade.bounds).cgPath)
                XCTAssertEqual(blade.anchorPoint, CGPoint(x: 0, y: 0.36))
                XCTAssertEqual(blade.colors?.count, 3)
                let scale = try XCTUnwrap(blade.animation(forKey: "swell") as? CAKeyframeAnimation)
                let sizes = try XCTUnwrap(scale.values as? [NSNumber]).map(\.doubleValue)
                XCTAssertEqual(sizes[0], sizes.last!, accuracy: 0.00001)
                XCTAssertLessThan(sizes.min()!, 0.92)
                XCTAssertGreaterThan(sizes.max()!, 1.10)
                XCTAssertLessThan(sizes.max()! * piece.width * 1.07, VoiceMargin.breadth)
                let bob = try XCTUnwrap(blade.animation(forKey: "surge") as? CAKeyframeAnimation)
                let positions = try XCTUnwrap(bob.values as? [NSNumber]).map(\.doubleValue)
                let drift = stream.rise * bob.duration / Double(positions.count - 1)
                XCTAssertTrue(zip(positions, positions.dropFirst()).allSatisfy { $1 - $0 < drift })
                XCTAssertEqual(positions.first!, positions.last!, accuracy: 0.00001)
                XCTAssertNotNil(blade.sublayers?.first?.animation(forKey: "stream"))
                move(VoiceMargin.period / stream.depth + 200)
                XCTAssertEqual(lane.position.y, -stream.shift(200, for: piece), accuracy: 0.0001)
                XCTAssertTrue(lane.sublayers?.first === blade)
                move(200)
            }
            move(0, active: false)
            XCTAssertEqual(host.flow.speed, 0)
            XCTAssertTrue(host.lanes.allSatisfy { $0.position.y == 0 })
            move(0)
            XCTAssertEqual(host.flow.speed, 1)
            XCTAssertEqual(host.lanes, lanes)
        }
    }

    func testDownwardGleamSharesTheBladeAndRepeatsThroughScrollWrap() throws {
        let host = RisingMargin.Host(stream: VoiceMargin.left, trailing: false)
        XCTAssertNil(host.hitTest(.init(x: 3, y: 56)))
        let waves = try host.lanes.map { lane -> CAKeyframeAnimation in
            let part = try XCTUnwrap(lane.sublayers?.first)
            let mask = try XCTUnwrap(part.mask as? CAShapeLayer)
            XCTAssertEqual(mask.path, HChatPillar().path(in: part.bounds).cgPath)
            let band = try XCTUnwrap(part.sublayers?.first as? CAGradientLayer)
            XCTAssertEqual(band.animationKeys(), ["stream"])
            let wave = try XCTUnwrap(band.animation(forKey: "stream") as? CAKeyframeAnimation)
            XCTAssertEqual(wave.keyPath, "transform.translation.y")
            XCTAssertGreaterThan(wave.duration, 8)
            XCTAssertTrue(wave.repeatCount.isInfinite)
            let points = try XCTUnwrap(wave.values as? [NSNumber]).map { CGFloat($0.doubleValue) }
            XCTAssertEqual(points.sorted(), points)
            XCTAssertGreaterThan(try XCTUnwrap(points.last), part.bounds.height * 2)
            return wave
        }
        // A lane replicates the same animated blade through each wrap.
        XCTAssertEqual(waves.count, 2)
        XCTAssertNotEqual(waves[0].timeOffset, waves[1].timeOffset)
    }

    func testReplyOrbitRunsClockwiseAroundThePaddingAtEveryPanelSize() throws {
        let host = ReplyOrbit.Host()
        var start: CFTimeInterval?
        for size in [CGSize(width: 320, height: 88), CGSize(width: 440, height: 176), CGSize(width: 480, height: 286)] {
            host.frame.size = size
            host.layout()
            let layers = try XCTUnwrap(host.layer?.sublayers as? [CAGradientLayer])
            XCTAssertEqual(layers.count, 2)
            XCTAssertTrue(host.isFlipped)
            let rim = ReplyOrbit.Rim(size: size)
            let inset = CGPath(roundedRect: CGRect(origin: .zero, size: size).insetBy(dx: 7, dy: 7),
                               cornerWidth: ReplyOrbit.radius - 7, cornerHeight: ReplyOrbit.radius - 7, transform: nil)
            for i in 0..<1000 {
                let d = 2 * rim.half * CGFloat(i) / 1000
                let p = rim.point(d)
                let q = rim.point(d + rim.half)
                XCTAssertEqual(p.x + q.x, size.width, accuracy: 0.001)
                XCTAssertEqual(p.y + q.y, size.height, accuracy: 0.001)
                XCTAssertFalse(inset.contains(rim.point(d, inset: 6)))
            }
            for (index, layer) in layers.enumerated() {
                XCTAssertEqual(layer.affineTransform().a, index == 0 ? 1 : -1, accuracy: 0.0001)
                XCTAssertEqual(layer.affineTransform().d, index == 0 ? 1 : -1, accuracy: 0.0001)
                let orbit = try XCTUnwrap(layer.mask?.animation(forKey: "orbit") as? CAKeyframeAnimation)
                XCTAssertTrue(orbit.repeatCount.isInfinite)
                XCTAssertTrue((4...5).contains(orbit.duration))
                if start == nil { start = orbit.beginTime }
                XCTAssertEqual(start, orbit.beginTime)
                let paths = try XCTUnwrap(orbit.values as? [CGPath])
                XCTAssertEqual(paths.first, paths.last)
                let heads = paths.map { $0.currentPoint }
                var sides: [String] = []
                for p in heads {
                    let side = p.y == 0 ? "top" : p.x == size.width ? "right" :
                        p.y == size.height ? "bottom" : p.x == 0 ? "left" : nil
                    if let side, side != sides.last { sides.append(side) }
                }
                XCTAssertEqual(sides, ["top", "right", "bottom", "left", "top"])
                for key in ["front", "tail"] {
                    let animation = try XCTUnwrap(layer.animation(forKey: key) as? CAKeyframeAnimation)
                    XCTAssertEqual(animation.values?.count, paths.count)
                    XCTAssertEqual(animation.duration, orbit.duration)
                    XCTAssertEqual(animation.beginTime, orbit.beginTime)
                }
            }
        }
    }

    func testReplyOrbitTurnsInPlaceAndKeepsItsClockAcrossUpdates() throws {
        let host = ReplyOrbit.Host(frame: NSRect(x: 0, y: 0, width: 440, height: 176))
        host.layout()
        let pair = try XCTUnwrap(host.layer?.sublayers as? [CAGradientLayer])
        func track(_ blob: CAGradientLayer) throws -> CAKeyframeAnimation {
            try XCTUnwrap(blob.mask?.animation(forKey: "orbit") as? CAKeyframeAnimation)
        }
        let forward = try track(pair[0])
        let turn = forward.beginTime + 2.25 * forward.duration
        host.setMotion(.sending, at: turn)
        host.layout()
        let back = try track(pair[0])
        let clockwise = try XCTUnwrap(forward.values as? [CGPath])
        let counterclockwise = try XCTUnwrap(back.values as? [CGPath])
        XCTAssertEqual(counterclockwise, Array(clockwise.reversed()))
        XCTAssertEqual((turn - back.beginTime) / back.duration, 0.75, accuracy: 0.00001)
        XCTAssertEqual(forward.duration / back.duration, 1.2, accuracy: 0.00001)
        host.setMotion(.sending, at: turn + 0.3)
        host.setPalette(dark: true)
        host.frame.size.height = 116
        host.layout()
        for blob in pair {
            for animation in [try track(blob), blob.animation(forKey: "front"), blob.animation(forKey: "tail")] {
                XCTAssertEqual(animation?.beginTime, back.beginTime)
                XCTAssertEqual(animation?.duration, back.duration)
            }
        }
        let next = turn + back.duration / 8
        host.setMotion(.waiting, at: next)
        host.layout()
        let resumed = try track(pair[0])
        XCTAssertEqual((next - resumed.beginTime) / resumed.duration, 0.125, accuracy: 0.00001)
    }

    func testReplyReversesItsTwoBlobsOnlyWhileSending() async throws {
        _ = NSApplication.shared
        let event = UUID()
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 440, height: 176),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        func orbit(_ node: NSView) -> ReplyOrbit.Host? {
            if let host = node as? ReplyOrbit.Host { return host }
            return node.subviews.lazy.compactMap { orbit($0) }.first
        }
        for dark in [false, true] {
            func content(_ phase: NotificationReplyCore.Phase) -> some View {
                var panel = NotificationReplyCoordinator.Presentation(event: event, phase: phase, reason: "",
                    spokenText: "The export is ready.", replyText: phase == .waiting ? "" : "Thanks, looks good.",
                    replyAccepted: phase != .waiting, media: .none)
                panel.canOpenChat = true
                return NotificationReplyHUDContent(presentation: panel, referenceHeight: 18, replyHeight: 18, dismiss: { XCTFail("Display only") },
                                            openChat: { XCTFail("Display only") })
                    .padding(12).frame(width: 440, alignment: .topLeading)
                    .hchatPanel(orbit: phase.outlineMotion)
                    .environment(\.colorScheme, dark ? .dark : .light)
            }
            let view = NSHostingView(rootView: content(.waiting))
            window.setContentSize(view.fittingSize)
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(125))
            XCTAssertFalse(window.isVisible)
            if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                XCTAssertNil(orbit(view))
                continue
            }
            let host = try XCTUnwrap(orbit(view))
            XCTAssertNil(host.hitTest(.zero))
            let blobs = try XCTUnwrap(host.layer?.sublayers as? [CAGradientLayer])
            XCTAssertEqual(blobs.count, 2)
            for blob in blobs {
                XCTAssertNotNil(blob.mask?.animation(forKey: "orbit"))
                XCTAssertEqual(blob.colors?.count, 3)
            }
            func capture(_ state: String) throws {
                let env = ProcessInfo.processInfo.environment
                guard let dir = env["HCHAT_COMMAND_SETTINGS_CAPTURE_DIR"], let root = env["HCHAT_CONTROL_FIXTURE_HOME"],
                      root == env["CFFIXED_USER_HOME"], FileManager.default.fileExists(atPath: root + "/control-fixture-owner") else { return }
                let prefix = state + (dark ? "night" : "day")
                let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: image)
                try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to:
                    URL(fileURLWithPath: dir).appendingPathComponent("panel-\(prefix).png"))
                // Sample the actual layer keyframes offscreen. No live notification,
                // desktop image, speech, clock manipulation or input is needed.
                let url = URL(fileURLWithPath: dir)
                if FileManager.default.fileExists(atPath: url.appendingPathComponent("orbit-frames").path) {
                    let paths = try XCTUnwrap(blobs[0].mask?.animation(forKey: "orbit") as? CAKeyframeAnimation)
                    let frames = try XCTUnwrap(paths.values as? [CGPath])
                    let heads = try XCTUnwrap((blobs[0].animation(forKey: "front") as? CAKeyframeAnimation)?.values as? [NSValue])
                    let tails = try XCTUnwrap((blobs[0].animation(forKey: "tail") as? CAKeyframeAnimation)?.values as? [NSValue])
                    for i in 0..<frames.count - 1 {
                        try autoreleasepool {
                            CATransaction.begin()
                            CATransaction.setDisableActions(true)
                            for blob in blobs {
                                (blob.mask as? CAShapeLayer)?.path = frames[i]
                                blob.startPoint = heads[i].pointValue
                                blob.endPoint = tails[i].pointValue
                            }
                            CATransaction.commit()
                            view.cacheDisplay(in: view.bounds, to: image)
                            try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to:
                                url.appendingPathComponent(String(format: "%@-%03d.png", prefix, i)))
                        }
                    }
                }
            }
            try capture("")
            for phase in [NotificationReplyCore.Phase.preparing, .announcing, .composing, .releasing, .queued, .cancelled, .delivered, .unavailable] {
                view.rootView = content(phase)
                window.setContentSize(view.fittingSize)
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(35))
                if [.preparing, .announcing, .composing, .releasing].contains(phase) {
                    XCTAssertTrue(orbit(view) === host)
                    for blob in blobs {
                        let track = try XCTUnwrap(blob.mask?.animation(forKey: "orbit") as? CAKeyframeAnimation)
                        let paths = try XCTUnwrap(track.values as? [CGPath])
                        XCTAssertEqual(track.duration, phase == .releasing ? 4 : 4.8)
                        let dx = paths[1].currentPoint.x - paths[0].currentPoint.x
                        XCTAssertTrue(phase == .releasing ? dx < 0 : dx > 0)
                    }
                    if phase == .composing { try capture("composing-") }
                    if phase == .releasing { try capture("sending-") }
                } else { XCTAssertNil(orbit(view)) }
            }
        }
    }

    // MARK: Waveform and lava

    // The header leaves 60 points for its gear. Measure x from the page's middle.
    private func spout(_ page: CGSize) -> CGRect {
        let width = min(162, page.width - 306)
        return CGRect(x: page.width / 2 - 60 - width, y: 4, width: width, height: 30)
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        return view.subviews.lazy.compactMap { self.find(type, in: $0) }.first
    }

    func testLavaSinksSlowlyFromTheWaveformToTheMiddleOfThePage() throws {
        for page in [CGSize(width: 380, height: 380), CGSize(width: 565, height: 759), CGSize(width: 930, height: 580)] {
            let source = spout(page)
            for turn in 0..<4 {
                let drops = LavaFlow.pour(turn, from: source, page: page, at: 100)
                XCTAssertEqual(drops.count, 5)
                XCTAssertEqual(drops[0].first, 100)
                for drop in drops {
                    let first = try XCTUnwrap(drop.poses.first), last = try XCTUnwrap(drop.poses.last)
                    XCTAssertTrue(source.contains(first.centre))
                    XCTAssertTrue((page.height * 0.35...page.height * 0.85).contains(last.centre.y), "\(page) \(last.centre)")
                    XCTAssertLessThan(abs(last.centre.x), abs(first.centre.x))
                    XCTAssertTrue((14...17).contains(Double(drop.poses.count) * LavaFlow.step))
                    // It grows out of the waveform and thins away. Nothing pops.
                    XCTAssertLessThan(max(first.size.width, first.size.height), 0.5)
                    XCTAssertLessThan(max(last.size.width, last.size.height), 0.5)
                    XCTAssertGreaterThan(drop.poses.map(\.size.height).max()!, drop.radius * 0.95)
                    for (before, after) in zip(drop.poses, drop.poses.dropFirst()) {
                        XCTAssertGreaterThanOrEqual(after.centre.y, before.centre.y)
                        let travel = hypot(after.centre.x - before.centre.x, after.centre.y - before.centre.y)
                        XCTAssertLessThan(travel / CGFloat(LavaFlow.step), 100)
                    }
                }
            }
        }
    }

    func testGelClingsStretchesAndSplitsWithoutChangingItsOutlineParts() throws {
        func parts(_ path: CGPath) -> [CGPathElementType] {
            var found = [CGPathElementType]()
            path.applyWithBlock { found.append($0.pointee.type) }
            return found
        }
        for page in [CGSize(width: 565, height: 759), CGSize(width: 560, height: 660), CGSize(width: 930, height: 580)] {
            let drops = LavaFlow.pour(0, from: spout(page), page: page, at: 0)
            let strand = try XCTUnwrap(LavaFlow.necks(drops[0], drops[1]).first)
            let outline = parts(strand.paths[0])
            var clinging = [CGFloat](), parted = 0
            for (index, path) in strand.paths.enumerated() {
                // Core Animation can only blend paths with matching points.
                XCTAssertEqual(parts(path), outline)
                XCTAssertTrue(path.boundingBox.isNull || path.boundingBox.width.isFinite && path.boundingBox.height.isFinite)
                let a = try XCTUnwrap(drops[0].pose(at: strand.first + index))
                let b = try XCTUnwrap(drops[1].pose(at: strand.first + index))
                let contact = LavaFlow.Contact(a, b)
                let middle = CGPoint(x: a.centre.x + cos(contact.axis) * contact.seam,
                                     y: a.centre.y + sin(contact.axis) * contact.seam)
                if contact.gap > 2, contact.gap < contact.reach * 0.8, path.contains(middle) {
                    clinging.append(contact.waist)
                }
                if contact.gap > contact.reach, !path.contains(middle) { parted += 1 }
            }
            XCTAssertGreaterThan(clinging.count, 4, "A neck must bridge the open gap: \(page)")
            XCTAssertLessThan(clinging.min()!, clinging.max()! * 0.7, "The neck must thin before it snaps")
            XCTAssertGreaterThan(parted, 0, "The strand must split: \(page)")
        }
    }

    func testNewGelMeetsGelFromEarlierClicks() {
        let page = CGSize(width: 565, height: 759), source = spout(page)
        let older = LavaFlow.pour(0, from: source, page: page, at: 0)
        for delay in [2, 4, 12, 30] {
            let alone = LavaFlow.pour(1, from: source, page: page, at: delay)
            let together = LavaFlow.pour(1, from: source, page: page, at: delay, among: older)
            var shift: CGFloat = 0
            for (a, b) in zip(alone, together) {
                for (p, q) in zip(a.poses, b.poses) {
                    shift = max(shift, hypot(p.centre.x - q.centre.x, p.centre.y - q.centre.y))
                }
            }
            XCTAssertGreaterThan(shift, 1, "Earlier gel must push or pull the new gel")
            let shared = together.flatMap { drop in older.flatMap { LavaFlow.necks(drop, $0) } }
            XCTAssertFalse(shared.isEmpty, "Clicks \(delay) ticks apart must cling together")
        }
    }

    func testRapidClicksAddGelWithoutTouchingWhatIsAlreadyMoving() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 565, height: 759),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let lamp = LavaLamp.Host(frame: NSRect(x: 0, y: 0, width: 565, height: 759))
        window.contentView = lamp
        lamp.layoutSubtreeIfNeeded()
        XCTAssertNil(lamp.hitTest(NSPoint(x: 400, y: 20)))
        XCTAssertTrue(lamp.layer?.sublayers?.isEmpty ?? true, "The lamp costs nothing at rest")

        func tracks(_ layer: CALayer) -> [String] {
            (layer.animationKeys() ?? []).sorted().compactMap { key in
                (layer.animation(forKey: key) as? CAKeyframeAnimation).map {
                    "\(key) \($0.beginTime) \($0.duration) \($0.values?.count ?? 0) \($0.repeatCount)"
                }
            }
        }
        let source = spout(lamp.bounds.size).offsetBy(dx: lamp.bounds.midX, dy: 0)
        let start = CACurrentMediaTime()
        lamp.pour(from: source, at: start)
        let first = try XCTUnwrap(lamp.shapes.sublayers) + (lamp.glows.sublayers ?? [])
        let moving = first.map(tracks)
        XCTAssertEqual(lamp.glows.sublayers?.count, 5)
        XCTAssertGreaterThan(lamp.shapes.sublayers?.count ?? 0, 5, "Necks join the drops in one mask")
        for layer in lamp.shapes.sublayers ?? [] {
            let keys = layer.animationKeys() ?? []
            XCTAssertEqual(Set(keys), layer is CAShapeLayer ? ["path"] : ["position", "transform"])
            for key in keys {
                let track = try XCTUnwrap(layer.animation(forKey: key))
                XCTAssertEqual(track.repeatCount, 0)
                XCTAssertTrue(track.isRemovedOnCompletion)
            }
        }
        for click in 1...12 {
            let previous = lamp.drops.count
            lamp.pour(from: source, at: start + Double(click) * 0.1)
            XCTAssertGreaterThan(lamp.drops.count, previous)
            XCTAssertEqual(first.map(tracks), moving, "An earlier pour keeps its own clock and path")
            XCTAssertTrue(first.allSatisfy { $0.superlayer != nil })
        }
        for click in 0..<60 { lamp.pour(from: source, at: start + 1.6 + Double(click) * 0.05) }
        XCTAssertEqual(lamp.drops.count, LavaLamp.Host.capacity)
        XCTAssertEqual(lamp.glows.sublayers?.count, LavaLamp.Host.capacity)
        XCTAssertLessThanOrEqual(lamp.shapes.sublayers?.count ?? 0, LavaLamp.Host.capacity + LavaLamp.Host.bridges)
        XCTAssertEqual(first.map(tracks), moving)

        // Resizing carries the gel with the middle of the page.
        let sheet = try XCTUnwrap(lamp.layer?.sublayers?.first)
        window.setContentSize(NSSize(width: 720, height: 600))
        XCTAssertEqual(lamp.bounds.size, CGSize(width: 720, height: 600))
        lamp.needsLayout = true
        lamp.layoutSubtreeIfNeeded()
        XCTAssertTrue(lamp.layer?.sublayers?.first === sheet)
        XCTAssertEqual(sheet.bounds, CGRect(x: -360, y: 0, width: 720, height: 600))
        XCTAssertEqual(sheet.convert(CGPoint.zero, to: lamp.layer).x, 360, accuracy: 0.01)
        XCTAssertEqual(first.map(tracks), moving)

        // Spent gel makes room even before its completion arrives.
        lamp.pour(from: source, at: start + 60)
        XCTAssertEqual(lamp.drops.count, 5)
        XCTAssertEqual(lamp.glows.sublayers?.count, 5)
        window.contentView = NSView()
        XCTAssertTrue(lamp.drops.isEmpty)
        XCTAssertTrue(lamp.layer?.sublayers?.isEmpty ?? true)
        XCTAssertTrue(lamp.shapes.sublayers?.isEmpty ?? true)
    }

    func testReducedMotionShowsOneStillFormAndEmptiesItself() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 565, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let lamp = LavaLamp.Host(frame: NSRect(x: 0, y: 0, width: 565, height: 480))
        window.contentView = lamp
        lamp.layoutSubtreeIfNeeded()
        let source = spout(lamp.bounds.size).offsetBy(dx: lamp.bounds.midX, dy: 0)
        lamp.pour(from: source)
        XCTAssertEqual(lamp.drops.count, 5)
        lamp.style(still: true, dark: false)
        XCTAssertTrue(lamp.drops.isEmpty, "Turning on the preference stops gel already moving")
        lamp.pour(from: source)
        lamp.pour(from: source)
        XCTAssertEqual(lamp.drops.count, 3)
        for layer in (lamp.shapes.sublayers ?? []) + (lamp.glows.sublayers ?? []) { XCTAssertNil(layer.animationKeys()) }
        for pose in lamp.drops.flatMap(\.poses) {
            XCTAssertLessThan(pose.centre.y + pose.size.height, source.maxY + 16, "Stay above the first words")
        }
        // Core Animation reports the end. There is no timer to fall back on.
        for _ in 0..<50 where !lamp.drops.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(lamp.drops.isEmpty)
        XCTAssertTrue(lamp.layer?.sublayers?.isEmpty ?? true)
        XCTAssertFalse(window.isVisible)
    }

    func testPrimaryTextStaysReadableThroughTheGel() throws {
        func mix(_ top: [Double], _ amount: Double, _ base: [Double]) -> [Double] {
            zip(top, base).map { $0 * amount + $1 * (1 - amount) }
        }
        func luminance(_ colour: [Double]) -> Double {
            let linear = colour.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        }
        for dark in [false, true] {
            let ink = try VoiceMargin.gradient(dark: dark, frame: HChatFrame()).stops.map { stop -> [Double] in
                let colour = try XCTUnwrap(NSColor(stop.color).usingColorSpace(.sRGB))
                return [colour.redComponent, colour.greenComponent, colour.blueComponent].map { Double($0) }
            }
            let page: [Double] = dark ? [0.104, 0.144, 0.28] : [1, 1, 1]
            let text = mix(dark ? [1, 1, 1] : [0, 0, 0], 0.85, page)
            let veil = Double(LavaLamp.veil(dark: dark)), glow = Double(LavaLamp.glow(dark: dark))
            for stop in ink {
                for heart in [0, glow] {
                    for gleam in [0, 0.33] {
                        let gel = mix([0.77, 0.87, 1], gleam, mix(ink[2], heart, stop))
                        let a = luminance(mix(gel, veil, page)), b = luminance(mix(gel, veil, text))
                        let ratio = (max(a, b) + 0.05) / (min(a, b) + 0.05)
                        XCTAssertGreaterThanOrEqual(ratio, 4.5, "dark \(dark), ink \(stop), heart \(heart), gleam \(gleam)")
                    }
                }
            }
        }
    }

    // Synthetic events go straight to the control in an offscreen panel. The
    // panel records the native drag request before AppKit can track a pointer.
    func testWaveformDragsOnTheFirstPressAndPoursOnlyOnAClick() async throws {
        _ = NSApplication.shared
        let panel = SettingsDragPanel(contentRect: NSRect(x: -20000, y: -20000, width: 162, height: 30),
                                      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        var pours = 0
        let root = NSHostingView(rootView: WaveformButton { _ in pours += 1 }.frame(width: 162, height: 30))
        root.sizingOptions = []
        panel.contentView = root
        panel.orderBack(nil) // Far off every display, so events can name their window.
        for _ in 0..<4 {
            root.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(12))
        }
        let button = try XCTUnwrap(find(WaveformButton.Target.self, in: root))
        XCTAssertFalse(panel.isKeyWindow)
        XCTAssertTrue(button.acceptsFirstMouse(for: nil))
        XCTAssertFalse(button.mouseDownCanMoveWindow)
        func event(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat = 15) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
        }
        func check(_ expectedPours: Int, _ expectedDrags: Int, _ note: String, line: UInt = #line) {
            XCTAssertEqual(pours, expectedPours, note, line: line)
            XCTAssertEqual(panel.drags, expectedDrags, note, line: line)
        }

        button.mouseDown(with: try event(.leftMouseDown, 80))
        check(0, 0, "A press alone does nothing")
        button.mouseUp(with: try event(.leftMouseUp, 80))
        check(1, 0, "A still click pours")
        button.mouseDown(with: try event(.leftMouseDown, 80))
        button.mouseDragged(with: try event(.leftMouseDragged, 81))
        button.mouseUp(with: try event(.leftMouseUp, 81))
        check(2, 0, "A tiny wobble is still a click")

        button.mouseDown(with: try event(.leftMouseDown, 80))
        button.mouseDragged(with: try event(.leftMouseDragged, 85))
        check(2, 1, "The first real movement drags at once")
        button.mouseDragged(with: try event(.leftMouseDragged, 99))
        button.mouseUp(with: try event(.leftMouseUp, 99))
        check(2, 1, "One press asks for one drag and never pours")

        button.mouseDown(with: try event(.leftMouseDown, 80))
        button.mouseDragged(with: try event(.leftMouseDragged, 88))
        button.mouseDown(with: try event(.leftMouseDown, 40))
        button.mouseUp(with: try event(.leftMouseUp, 40))
        check(3, 2, "A drag can keep its release. The next click still works")
        button.mouseUp(with: try event(.leftMouseUp, 40))
        check(3, 2, "A stray release does nothing")
        button.mouseDown(with: try event(.leftMouseDown, 150))
        button.mouseUp(with: try event(.leftMouseUp, 175))
        check(3, 2, "Releasing somewhere else is not a click")

        button.mouseDown(with: try event(.leftMouseDown, 161))
        button.mouseUp(with: try event(.leftMouseUp, 163))
        check(3, 2, "A tiny movement off the edge cancels the click")
        button.performClick(nil)
        check(4, 2, "The keyboard uses the native button action")
        XCTAssertTrue(button.accessibilityPerformPress())
        for _ in 0..<20 where pours < 5 { try await Task.sleep(for: .milliseconds(20)) }
        check(5, 2, "Accessibility Press pours once")
        button.mouseDown(with: try event(.leftMouseDown, 80))
        button.isEnabled = false
        button.mouseDragged(with: try event(.leftMouseDragged, 120))
        XCTAssertFalse(button.accessibilityPerformPress())
        button.mouseDown(with: try event(.leftMouseDown, 80))
        button.mouseUp(with: try event(.leftMouseUp, 80))
        check(5, 2, "A disabled waveform ignores the press")
        button.isEnabled = true
        button.mouseDown(with: try event(.leftMouseDown, 80))
        panel.contentView = NSView()
        button.mouseUp(with: try event(.leftMouseUp, 80))
        check(5, 2, "Leaving the window forgets the press")
    }

    // Optional visual check. Put an empty `lava-frames` marker in the capture
    // directory. Pose the real layers from their own keyframes over a real page,
    // for three clicks in both appearances. The compositor still needs a live look.
    func testLavaFramesOverThePageWithoutOpeningAWindow() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["HCHAT_COMMAND_SETTINGS_CAPTURE_DIR"], let root = env["HCHAT_CONTROL_FIXTURE_HOME"],
              root == env["CFFIXED_USER_HOME"], FileManager.default.fileExists(atPath: root + "/control-fixture-owner"),
              FileManager.default.fileExists(atPath: dir + "/lava-frames") else { return }
        _ = NSApplication.shared
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ||
                      NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast, "Decorative motion is disabled")
        func pose(_ layer: CALayer, at time: CFTimeInterval) {
            for key in layer.animationKeys() ?? [] {
                guard let track = layer.animation(forKey: key) as? CAKeyframeAnimation, track.repeatCount == 0,
                      let property = track.keyPath, let values = track.values else { continue }
                let index = Int(((time - track.beginTime) / LavaFlow.step).rounded())
                if let shape = layer as? CAShapeLayer {
                    let paths = values as? [CGPath] ?? []
                    shape.path = paths.indices.contains(index) ? paths[index] : nil
                } else {
                    layer.setValue(values[min(values.count - 1, max(0, index))], forKeyPath: property)
                }
            }
            if let mask = layer.mask { pose(mask, at: time) }
            for child in layer.sublayers ?? [] { pose(child, at: time) }
        }
        for dark in [false, true] {
            let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 565, height: 660),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let view = NSHostingView(rootView: Form {
                ForEach(0..<5) { group in
                    Section("Commands", symbol: "waveform") {
                        ForEach(0..<3) { row in
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Switch audio \(group * 3 + row + 1)")
                                Text("Switch output, switch speakers").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }.hchatForm().modifier(HChatHeaderBar(title: AppVersion.windowTitle, settings: { XCTFail() }))
                .environment(\.colorScheme, dark ? .dark : .light))
            window.contentView = view
            for _ in 0..<8 {
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
            }
            let button = try XCTUnwrap(find(WaveformButton.Target.self, in: view))
            let lamp = try XCTUnwrap(find(LavaLamp.Host.self, in: view))
            XCTAssertEqual(lamp.dark, dark)
            let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            func capture() throws -> Data {
                view.cacheDisplay(in: view.bounds, to: image)
                return try XCTUnwrap(image.representation(using: .png, properties: [:]))
            }
            let empty = try capture()
            let start = CACurrentMediaTime()
            let source = lamp.convert(button.bounds, from: button)
            for click in [0, 0.5, 3] { lamp.pour(from: source, at: start + click) }
            let gel = try XCTUnwrap(lamp.layer?.sublayers?.first)
            for frame in 0..<104 {
                try autoreleasepool {
                    let time = Double(frame) * 0.2
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    pose(gel, at: start + time)
                    CATransaction.commit()
                    let png = try capture()
                    if frame == 20 { XCTAssertNotEqual(png, empty, "The gel must be drawn over the page") }
                    try png.write(to: URL(fileURLWithPath: dir)
                        .appendingPathComponent(String(format: "lava-%@-%03d.png", dark ? "night" : "day", frame)))
                }
            }
            XCTAssertFalse(window.isVisible)
        }
    }

    func testBackgroundMotionHasOneCompositorAnimationPerSquare() throws {
        _ = NSApplication.shared
        let host = HallDepth.Host(frame: CGRect(x: 0, y: 0, width: 480, height: 640))
        let blue = NSColor.blue.cgColor
        host.update(color: blue, offset: .zero, drift: false)
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()
        let squares = try XCTUnwrap(host.layer?.sublayers)
        XCTAssertEqual(squares.count, 12)
        XCTAssertNil(host.hitTest(CGPoint(x: 4, y: 90)))
        for square in squares { XCTAssertNil(square.animation(forKey: "drift")) }
        let anchor = try XCTUnwrap(squares.first).position
        host.update(color: blue, offset: .zero, drift: true)
        let next = CGSize(width: 1, height: -1)
        host.update(color: NSColor.orange.cgColor, offset: next, drift: true)
        for square in squares {
            let animation = try XCTUnwrap(square.animation(forKey: "drift") as? CAAnimationGroup)
            XCTAssertEqual(square.animationKeys(), ["drift"])
            XCTAssertEqual(animation.animations?.compactMap { ($0 as? CABasicAnimation)?.keyPath },
                           ["transform.translation.y", "opacity"])
            XCTAssertTrue(animation.autoreverses)
            XCTAssertTrue(animation.repeatCount.isInfinite)
            XCTAssertEqual(square.backgroundColor, NSColor.orange.cgColor)
        }
        XCTAssertGreaterThan(squares[0].position.x, anchor.x)
        XCTAssertLessThan(squares[0].position.y, anchor.y)
        host.update(color: blue, offset: .zero, drift: false)
        XCTAssertEqual(squares[0].position, anchor)
        for square in squares { XCTAssertNil(square.animation(forKey: "drift")) }
    }

    // Optional native preview. Synthetic tones drive the actual capture-level
    // accumulator and the same event stream as the installed views. — GPT-6.3 Astra
    func testMovingArtworkWithoutOpeningAWindow() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["HCHAT_COMMAND_SETTINGS_CAPTURE_DIR"],
              let root = env["HCHAT_CONTROL_FIXTURE_HOME"], root == env["CFFIXED_USER_HOME"],
              FileManager.default.fileExists(atPath: root + "/control-fixture-owner") else { return }
        _ = NSApplication.shared
        try await captureArtwork(directory: dir, dark: false)
        try await captureArtwork(directory: dir, dark: true)
    }

    private func captureArtwork(directory dir: String, dark: Bool) async throws {
        let motion = HChatMotion()
        let meter = AudioMeter()
        meter.artworkLevel = motion.read
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 480, height: 390),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView: Group {
            Form {
                Section {
                    TranscriptionPanel {
                        TranscriptionHeading(playing: false) {
                            Text("Legend").foregroundStyle(HChatInk.cobalt)
                            Image(systemName: "arrow.clockwise").foregroundStyle(HChatInk.cobalt)
                        }
                    } transcript: {
                        Text("Switch audio headset").frame(maxWidth: .infinity, minHeight: 66, alignment: .topLeading)
                    }
                    LastCommandRow(message: "Switch audio", detail: nil, openHistory: { XCTFail() })
                }
                Section("Commands", symbol: "waveform") {
                    HStack {
                        Text("Switch audio")
                        Spacer()
                        CommandColourBadge(.home(.speakerOutput), title: "Switch audio")
                        CommandSettingsButton(title: "Switch audio") { XCTFail() }
                    }
                }
            }.hchatForm().modifier(HChatHeaderBar(title: AppVersion.windowTitle, settings: { XCTFail() }))
        }.environment(\.hchatMotion, motion).environment(\.colorScheme, dark ? .dark : .light)
            .environment(\.appearsActive, true))
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(160))
        let low = tone(110), middle = tone(940), high = tone(6100)
        for i in 0..<48 {
            let sample: InputAudioLevel
            switch i {
            case 4...9: sample = low
            case 10...12, 20...24: sample = middle
            case 16...19, 25...29: sample = high
            default: sample = .silence(at: 2)
            }
            meter.show(sample, now: 2)
            if i == 30 { motion.flashes.send(CommandPulse.home(.speakerOutput).suggested.color) }
            try await Task.sleep(for: .milliseconds(49))
            view.layoutSubtreeIfNeeded()
            XCTAssertFalse(window.isVisible)
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let destination = URL(fileURLWithPath: dir).appendingPathComponent(String(format: dark ? "night-%02d.png" : "motion-%02d.png", i))
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: destination)
        }
    }
}
