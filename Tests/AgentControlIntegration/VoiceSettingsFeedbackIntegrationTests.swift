// Actual Home/Settings views and spoken Spotify failures on an isolated profile.
// Consent/player ports are inert; no window is shown, call started or audio touched. — GPT-6.1 Sol
import AppKit
import SwiftUI
import XCTest
import ReplyPlayback
@testable import HelloChat

@MainActor final class VoiceSettingsFeedbackIntegrationTests: XCTestCase {
    private final class Player: @unchecked Sendable {
        private let lock = NSLock()
        var denied = true
        var unavailable = false
        var allowConsent = false
        private var requests = 0
        var permissionRequests: Int { lock.withLock { requests } }
        var writes: [Int] = []
        var volume = 20
        var access: SpotifyVolumeSession.Access {
            .init(read: {
                if self.unavailable { throw SpotifyControlError.unavailable }
                if self.denied { throw SpotifyControlError.permissionRequired }
                return self.volume
            }, write: { value, _, _ in self.volume = value; self.writes.append(value); return value },
                load: { nil }, save: { _ in })
        }
        func authorize() throws {
            lock.lock(); defer { lock.unlock() }
            requests += 1
            if !allowConsent { throw SpotifyControlError.permissionRequired }
            denied = false
        }
    }
    private func isolatedHome() throws {
        guard let home = ProcessInfo.processInfo.environment["HCHAT_CONTROL_FIXTURE_HOME"],
              home == ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"],
              FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path == URL(fileURLWithPath: home).resolvingSymlinksInPath().path,
              FileManager.default.fileExists(atPath: home + "/control-fixture-owner") else { throw XCTSkip("Needs isolated app profile") }
    }
    private func model(_ player: Player) throws -> GateModel {
        try isolatedHome()
        let feedback = FeedbackSounds(locate: { _ in nil }, createPlayer: { _ in XCTFail("No cue playback"); throw CancellationError() }, record: { _, _, _ in })
        let model = GateModel(enableSpotifyControl: false, spotifyVolumeAccess: player.access,
            spotifyAuthorization: { try player.authorize() }, feedback: feedback)
        model.openHome = {}; model.bringHomeForward = false
        return model
    }
    private func settle(until predicate: () -> Bool) async {
        let deadline = Diagnostics.now + 3
        while !predicate(), Diagnostics.now < deadline { await Task.yield() }
        XCTAssertTrue(predicate(), "Expected asynchronous model publication")
    }
    private func host<V: View>(_ content: V, name: String, width: CGFloat = 500, height: CGFloat = 520, dark: Bool = true,
                               inspect: (NSView) async throws -> Void = { _ in }) async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: -20000, y: -20000, width: width, height: height),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let view = NSHostingView(rootView: content.environment(\.colorScheme, dark ? .dark : .light)
            .frame(width: width, height: height, alignment: .topLeading)
            .background(Color(nsColor: .windowBackgroundColor)))
        window.contentView = view
        for _ in 0..<10 { view.layoutSubtreeIfNeeded(); await Task.yield() }
        try await inspect(view)
        if let directory = ProcessInfo.processInfo.environment["HCHAT_COMMAND_SETTINGS_CAPTURE_DIR"] {
            let output = URL(fileURLWithPath: directory)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent(name + ".png"))
        }
        XCTAssertFalse(window.isVisible, "Offscreen fixture must never be ordered in")
    }

#if DEBUG
    func testPermissionFailureRendersConsentAndNeverReplays() async throws {
        for allowed in [false, true] {
            let player = Player(); player.allowConsent = allowed
            let model = try model(player)
            XCTAssertTrue(model.commandFixtureFrame("Spotify volume minus ten", reset: true, finalized: true))
            await settle { model.lastCommandNeedsSpotifyPermission }
            XCTAssertEqual(player.permissionRequests, 0, "A failed command never prompts automatically")
            XCTAssertTrue(player.writes.isEmpty)
            try await host(Form { Section { LastCommandRow(message: model.lastCommandMessage, detail: model.lastCommandDetail,
                spotifyPermission: model.spotifyVolume, openHistory: { XCTFail("No history launch") }) } }.formStyle(.grouped),
                name: allowed ? "last-command-allowed" : "last-command-denied", height: 180) { view in
                XCTAssertTrue(model.lastCommandNeedsSpotifyPermission)
                XCTAssertTrue(model.spotifyVolume.permissionRequired)
                // The hidden host has no public AX children. Exercise the exact existing
                // consent action bound by SpotifyPermissionButton; physical click/TCC UI
                // remains a separate installed check. — GPT-6.1 Sol
                model.spotifyVolume.requestPermission()
                await self.settle { player.permissionRequests == 1 }
                await model.spotifyVolume.waitForPendingChanges()
                for _ in 0..<10 { view.layoutSubtreeIfNeeded(); await Task.yield() }
                if allowed { await self.settle { !model.spotifyVolume.permissionRequired } }
                XCTAssertEqual(model.spotifyVolume.permissionRequired, !allowed)
                XCTAssertTrue(player.writes.isEmpty, "Consent must not replay the missed relative reduction")
            }
            XCTAssertTrue(model.commandFixtureFrame("Show live transcription", reset: true, finalized: true))
            XCTAssertFalse(model.lastCommandNeedsSpotifyPermission, "A different command must not inherit the button")
            await model.notificationReplies.shutdown()
            await model.spotifyVolume.shutdown(preservingVolume: true)
        }
    }
    func testOtherFailureCannotReuseAnOldSpotifyPermissionRecovery() async throws {
        let player = Player()
        let current = try self.model(player)
        XCTAssertTrue(current.commandFixtureFrame("Spotify volume fifty", reset: true, finalized: true))
        await settle { current.lastCommandNeedsSpotifyPermission }
        XCTAssertNotNil(current.spotifyPermissionReceiptID)
        player.unavailable = true
        XCTAssertTrue(current.commandFixtureFrame("Spotify volume sixty", reset: true, finalized: true))
        await settle { current.lastCommandDetail == "Open Spotify, then try again." }
        XCTAssertNil(current.spotifyPermissionReceiptID, "A newly started attempt clears the prior recovery owner")
        XCTAssertFalse(current.lastCommandNeedsSpotifyPermission)
        XCTAssertTrue(player.writes.isEmpty)
        await current.notificationReplies.shutdown()
        await current.spotifyVolume.shutdown(preservingVolume: true)
    }
#endif

    func testAvailableClarityInfoKeepsSavedSettingAndNeverStartsAudio() async throws {
        try isolatedHome()
        let defaults = VoiceClaritySettingsIntegrationTests.MemoryDefaults(suiteName: "ClarityInfoInert")!
        defaults.values[VoiceClarity.enabledKey] = true
        let clarity = VoiceClarity(defaults: defaults, reader: .init(read: { _ in
            XCTFail("Reading info cannot inspect or capture audio")
            return .init(route: .unavailable(.codexNotIdentified), music: nil, readAt: 0)
        }), isAvailable: true, record: { _, _, _ in })
        try await host(Form { VoiceClaritySettingsSection(clarity: clarity) }.formStyle(.grouped), name: "clarity-info")
        
        XCTAssertTrue(clarity.enabled)
        XCTAssertEqual(defaults.values[VoiceClarity.enabledKey] as? Bool, true)
        XCTAssertTrue(VoiceClaritySettingsSection.explanation.contains("Only during music playback"))
        XCTAssertTrue(VoiceClaritySettingsSection.explanation.contains("Screen & System Audio Recording"))
        await clarity.shutdown()
    }
    @MainActor private final class Companion {
        var value: Bool? = false
        var version = 1
        var failRead = false, failWrite = false, dropAck = false, override = false
        var writes = [Bool]()
        var beforeWrite: (() -> Void)?
        var state = "ready"
        var otherApps: Bool?
        lazy var bridge = LumaBeatBridge { [unowned self] data, _ in
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String:Any])
            let op = try XCTUnwrap(request["op"] as? String)
            if op == "set", let flag = request["appDucking"] as? Bool {
                XCTAssertEqual(request.keys.sorted(), ["appDucking","op"])
                otherApps = flag
            } else if op == "set" {
                XCTAssertEqual(request.keys.sorted(), ["op","spotifyDucking"])
                let flag = try XCTUnwrap(request["spotifyDucking"] as? Bool)
                beforeWrite?()
                writes.append(flag)
                if failWrite { throw LumaBeatBridge.Failure.timeout }
                value = flag
                if dropAck { throw LumaBeatBridge.Failure.timeout }
            } else {
                XCTAssertEqual(op, "status")
                if failRead { throw LumaBeatBridge.Failure.unavailable }
                if override && !writes.isEmpty { value = false }
            }
            // Hue can be unavailable or updating while audio remains independent.
            var reply: [String:Any] = ["ok":true,"version":1,"room":"all","status":"Waiting for music",
                "mic":false,"music":true,"replies":false,"updating":true,"active":true,"callActive":true,
                "musicActive":true,"source":"music","speaking":false,"leadMs":120,"available":false]
            if let value {
                reply["spotifyDuckingProtocol"] = version
                reply["spotifyDucking"] = value
                reply["spotifyDuckingDb"] = 9
                reply["spotifyDuckingState"] = value ? state : "off"
                reply["spotifyDuckingReductionDb"] = 2.5
            }
            if let otherApps {
                reply["appDucking"] = otherApps
                reply["appDuckingState"] = otherApps ? "dipping" : "off"
                reply["appDuckingReductionDb"] = otherApps ? 5 : 0
                reply["appDuckingApp"] = otherApps ? "Example" : NSNull()
                reply["appDuckingApps"] = [["id":"1","name":"Example","lowerSpotify":"allowed"]]
            }
            return try JSONSerialization.data(withJSONObject: reply)
        }
    }
    private func spotifyModel(_ player: Player, _ companion: Companion) throws -> GateModel {
        let m = try model(player)
        XCTAssertTrue(m.recordCommandFixtureDispatch { _,_,_ in XCTFail("No command dispatch") })
        _ = try XCTUnwrap(m.armCommandFixtureIsolation())
        m.fixtureLightSwitches(companion.bridge)
        let defaults = UserDefaults.standard
        let keys = ["lowerSpotifyDuringChat", SpotifyVolumePolicy.preferenceKey]
        let old = keys.map { defaults.object(forKey: $0) }
        addTeardownBlock { for (key,value) in zip(keys,old) { UserDefaults.standard.set(value, forKey: key) } }
        player.volume = 83
        player.denied = false
        m.spotifyVolumeLimit = 47
        m.lowerSpotifyDuringChat = false
        return m
    }

    func testBuiltinSpotifyAgentControlWithoutCompanionOrPlayback() async throws {
        let m = try model(Player())
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        m.fixtureLightSwitches(LumaBeatBridge(present: { false }, exchange: { _,_ in
            XCTFail("A standalone command must never invoke the companion")
            throw CancellationError()
        }))
        final class Renderer: ReplyPlaybackRendering {
            var deliver: (([String: Any]) -> Void)?
            let board = PlaybackBoard()
            func serve(_ demand: PlaybackDemand) { XCTFail("No other app asked for anything") }
            var amounts = [Int]()
            func ducking(_ config: [String: Any]) { amounts.append(config["spotifyDuckingDb"] as? Int ?? -1) }
            func routeChanged() { XCTFail("No physical route observation in this fixture") }
            func yieldPlayback(_ released: @escaping () -> Void) { released() }
        }
        let renderer = Renderer()
        let standalone = StandaloneReplyPlayback(directory: directory, watchWorkspace: false,
            makeEngine: { renderer }, companionRunning: { false }, incompatible: { false })
        m.spotifyDucking.startBuiltin(standalone)
        defer { m.spotifyDucking.shutdown() }
        let control = HAgentControl(m, zoom: InterfaceZoom(), updater: AppUpdater())
        func request(_ op: String, _ args: [String: Any] = [:]) async throws -> HControlOutcome {
            let now = Date().timeIntervalSince1970
            let payload: [String: Any] = ["version": 1, "id": UUID().uuidString,
                "expiresAt": now + 5, "operation": op, "arguments": args]
            let input = try HControlRequest(JSONSerialization.data(withJSONObject: payload))
            return try await control.handle(input)
        }
        let before = try await request("spotify.ducking.status")
        XCTAssertEqual((before.result as? [String: Any])?["enabled"] as? Bool, false)
        let enabled = try await request("spotify.ducking.set", ["enabled": true, "amountDb": 9])
        XCTAssertEqual(enabled.state, .confirmed)
        await settle { renderer.amounts == [9] }
        XCTAssertEqual(renderer.amounts, [9])
        try await host(Form { Section("Spotify") { SpotifyVolumeSettings(model: m) } }.formStyle(.grouped),
                       name: "spotify-builtin-compact", width: 360, dark: false)
        try await host(Form { Section("Spotify") { SpotifyVolumeSettings(model: m) } }.formStyle(.grouped),
                       name: "spotify-builtin", dark: true)
        XCTAssertTrue(m.spotifyDucking.enabled)
        XCTAssertEqual(m.spotifyDucking.amount, 9)
        XCTAssertFalse(m.lowerSpotifyDuringChat)
        let off = try await request("spotify.ducking.set", ["enabled": false])
        XCTAssertEqual(off.state, .confirmed)
        XCTAssertFalse(m.spotifyDucking.enabled)
        XCTAssertEqual(m.spotifyDucking.amount, 9)
    }

    func testOtherAppsSwitchLeavesRepliesAndTheCallLimitAlone() async throws {
        final class Renderer: ReplyPlaybackRendering {
            var deliver: (([String: Any]) -> Void)?
            let board = PlaybackBoard()
            func serve(_ demand: PlaybackDemand) {}
            func ducking(_ config: [String: Any]) { XCTFail("Other apps must not start reply lowering") }
            func routeChanged() {}
            func yieldPlayback(_ released: @escaping () -> Void) { released() }
        }
        let companion = Companion(), player = Player()
        let m = try spotifyModel(player, companion)
        m.fixtureLightSwitches(LumaBeatBridge(present: { false }, exchange: { _,_ in throw CancellationError() }))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(#"{"version":1,"apps":[{"rule":"a","name":"Example Chime","team":"","asked":["lowerSpotify"],"choices":{"lowerSpotify":true}},{"rule":"b","name":"Desk Meter With A Rather Long Name","team":"","asked":["lowerSpotify","soundLevels"],"choices":{}}]}"#.utf8)
            .write(to: directory.appendingPathComponent("playback-apps.json"))
        m.lowerSpotifyDuringChat = true
        m.spotifyDucking.startBuiltin(StandaloneReplyPlayback(directory: directory, watchWorkspace: false,
            makeEngine: { Renderer() }, companionRunning: { false }, incompatible: { false }))
        defer { m.spotifyDucking.shutdown() }
        let control = HAgentControl(m, zoom: InterfaceZoom(), updater: AppUpdater())
        func request(_ op: String, _ args: [String: Any] = [:]) async throws -> HControlOutcome {
            let input = try HControlRequest(JSONSerialization.data(withJSONObject: ["version": 1, "id": UUID().uuidString,
                "expiresAt": Date().timeIntervalSince1970 + 5, "operation": op, "arguments": args]))
            do { return try await control.handle(input) } catch let failure as HControlFailure { return failure.outcome }
        }
        func others(_ outcome: HControlOutcome) -> [String: Any] { (outcome.result as? [String: Any])?["otherApps"] as? [String: Any] ?? [:] }
        let bad: [[String: Any]] = [[:], ["enabled": 1], ["enabled": true, "allow": "Example Chime"]]
        for args in bad {
            let refused = try await request("spotify.otherApps.set", args)
            XCTAssertEqual(refused.state, .invalid, "Only the shared switch can be set, never an app’s permission")
        }
        let on = try await request("spotify.otherApps.set", ["enabled": true])
        XCTAssertEqual(on.state, .confirmed)
        XCTAssertEqual(others(on)["enabled"] as? Bool, true)
        await settle { m.spotifyDucking.appRows.count == 2 }
        let status = try await request("spotify.ducking.status")
        XCTAssertEqual(others(status)["host"] as? String, "Hey Mac")
        XCTAssertEqual((others(status)["apps"] as? [[String: String]])?.map { $0["lowerSpotify"] }, ["allowed", "waiting"])
        XCTAssertFalse(m.spotifyDucking.enabled)
        XCTAssertFalse(m.spotifyDucking.limitSuspended)
        XCTAssertTrue(m.lowerSpotifyDuringChat, "The older call limit keeps working")
        XCTAssertTrue(m.spotifyDucking.canEdit)
        for (name, width, dark) in [("spotify-other-apps", CGFloat(500), true), ("spotify-other-apps-compact", 360, false)] {
            try await host(Form { Section("Spotify") { OtherAppsSpotifySettings(ducking: m.spotifyDucking) } }.formStyle(.grouped),
                           name: name, width: width, dark: dark)
        }
        let off = try await request("spotify.otherApps.set", ["enabled": false])
        XCTAssertEqual(others(off)["enabled"] as? Bool, false)
        XCTAssertTrue(player.writes.isEmpty)
        m.lowerSpotifyDuringChat = false
        await m.spotifyVolume.shutdown(preservingVolume: false)
    }

    func testOtherAppsSwitchFollowsLightsAction() async throws {
        let c = Companion(), m = try spotifyModel(Player(), c)
        let older = await m.spotifyDucking.setApps(true)
        XCTAssertEqual(older.state, .unavailable)
        XCTAssertFalse(m.spotifyDucking.canEditApps)
        XCTAssertEqual(m.spotifyDucking.appsExplanation, "Update Lights Action to use this.")
        c.otherApps = false
        _ = await c.bridge.send("status")
        XCTAssertTrue(m.spotifyDucking.canEditApps)
        XCTAssertNotEqual(m.spotifyDucking.appsExplanation, "Update Lights Action to use this.")
        let on = await m.spotifyDucking.setApps(true)
        XCTAssertEqual(on.state, .confirmed)
        XCTAssertTrue(m.spotifyDucking.appsEnabled)
        XCTAssertTrue(c.writes.isEmpty, "The reply switch isn’t part of this request")
        XCTAssertEqual(m.spotifyDucking.appsExplanation, "Example is lowering Spotify by 5 dB. Choose which apps in Lights Action.")
        let summary = (on.result as? [String: Any])?["otherApps"] as? [String: Any]
        XCTAssertEqual(summary?["host"] as? String, "Lights Action")
        XCTAssertEqual(summary?["apps"] as? [[String: String]], [["id": "1", "name": "Example", "lowerSpotify": "allowed"]])
        let mixed = await c.bridge.send("set", arguments: ["appDucking": true, "music": false])
        XCTAssertEqual(mixed.state, .invalid)
        await m.spotifyVolume.shutdown(preservingVolume: false)
    }

    func testSpotifyDuckingHandsOffOnlyAfterRestoringLimitAndProtectsManualVolume() async throws {
        for manual in [false, true] {
            let player = Player(), companion = Companion()
            let m = try spotifyModel(player, companion)
            m.lowerSpotifyDuringChat = true
            m.spotifyDucking.observe(.init(presence: .active, callIdentifier: "test"))
            await settle { m.spotifyVolume.message.contains("47") }
            await m.spotifyVolume.waitForPendingChanges()
            XCTAssertEqual(player.writes, [47])
            if manual { player.volume = 66 }
            companion.beforeWrite = {
                XCTAssertFalse(m.lowerSpotifyDuringChat)
                XCTAssertEqual(player.volume, manual ? 66 : 83)
            }
            let control = HAgentControl(m, zoom: InterfaceZoom(), updater: AppUpdater())
            func submit(_ args: [String:Any]) async throws -> HControlOutcome {
                let request = try HControlRequest(JSONSerialization.data(withJSONObject:
                    ["version":1, "id":UUID().uuidString,"expiresAt":Date().timeIntervalSince1970+5,
                     "operation":"lumaBeat.set","arguments":args]))
                do { return try await control.handle(request) }
                catch let failure as HControlFailure { return failure.outcome }
            }
            let mixed = try await submit(["spotifyDucking":true,"music":false])
            XCTAssertEqual(mixed.state, .invalid)
            XCTAssertTrue(m.lowerSpotifyDuringChat)
            let on = try await submit(["spotifyDucking":true])
            XCTAssertEqual(on.state, .confirmed)
            XCTAssertEqual((on.result as? [String:Any])?["spotifyDucking"] as? Bool, true)
            XCTAssertEqual(companion.bridge.currentReport?.spotifyDuckingReductionDb, 2.5)
            XCTAssertFalse(m.spotifyDucking.canEnableLimit)
            let again = try await submit(["spotifyDucking":true])
            XCTAssertEqual(again.state, .confirmed)
            XCTAssertEqual(companion.writes, [true])
            companion.bridge.disconnected()
            XCTAssertNil(companion.bridge.currentReport)
            m.spotifyDucking.observe(.init(presence:.active,callIdentifier:"new"))
            let off = try await submit(["spotifyDucking":false])
            XCTAssertEqual(off.state, .confirmed)
            XCTAssertEqual(companion.writes, [true,false])
            XCTAssertTrue(m.spotifyDucking.canEnableLimit)
            XCTAssertEqual(m.spotifyVolumeLimit, 47)
            XCTAssertFalse(UserDefaults.standard.bool(forKey:"lowerSpotifyDuringChat"))
            XCTAssertEqual(player.writes, manual ? [47] : [47,83])
            companion.beforeWrite = nil
            await m.spotifyVolume.shutdown(preservingVolume:false)
        }
    }

    func testSpotifyDuckingUnavailableOldTimedOutAndSupersededNeverReplayOrFallBack() async throws {
        let player = Player(), c = Companion()
        let m = try spotifyModel(player,c)
        c.value = nil
        let old = await m.spotifyDucking.set(true)
        XCTAssertEqual(old.state,.unavailable)
        c.value = false; c.version = 2
        let newer = await m.spotifyDucking.set(true)
        XCTAssertEqual(newer.state,.unavailable)
        c.version = 1
        _ = await c.bridge.send("status")
        m.lowerSpotifyDuringChat = true
        c.failRead = true
        let missing = await m.spotifyDucking.set(true)
        XCTAssertEqual(missing.state,.unavailable)
        XCTAssertFalse(m.lowerSpotifyDuringChat)
        XCTAssertTrue(c.writes.isEmpty)
        c.failRead = false; c.failWrite = true
        m.lowerSpotifyDuringChat = true
        let failed = await m.spotifyDucking.set(true)
        XCTAssertEqual(failed.state,.unknown)
        XCTAssertFalse(m.lowerSpotifyDuringChat)
        c.failWrite = false; c.override = true
        let override = await m.spotifyDucking.set(true)
        XCTAssertEqual(override.state,.unknown)
        XCTAssertEqual(c.bridge.currentReport?.spotifyDucking,false)
        c.override = false; c.dropAck = true
        let saved = await m.spotifyDucking.set(true)
        XCTAssertEqual(saved.state,.confirmed)
        XCTAssertEqual(c.writes,[true,true,true])
        XCTAssertFalse(m.lowerSpotifyDuringChat)
        m.spotifyDucking.observe(.init(presence:.active,callIdentifier:"test"))
        await m.spotifyVolume.waitForPendingChanges()
        XCTAssertEqual(player.writes,[])
        await m.spotifyVolume.shutdown(preservingVolume:false)
    }

    func testSpotifyDuckingChecksFreshOwnerBeforeFirstCapAndOnReconnect() async throws {
        let player = Player(), c = Companion()
        let m = try spotifyModel(player,c)
        _ = await c.bridge.send("status")
        m.lowerSpotifyDuringChat = true
        c.value = true
        m.spotifyDucking.observe(.init(presence:.active,callIdentifier:"test"))
        await settle { m.spotifyDucking.limitSuspended }
        c.bridge.disconnected()
        c.failRead = true
        _ = await c.bridge.send("status")
        m.spotifyDucking.observe(.init(presence:.active,callIdentifier:"test",microphoneMuted:false))
        await m.spotifyVolume.waitForPendingChanges()
        XCTAssertTrue(player.writes.isEmpty)
        XCTAssertTrue(m.lowerSpotifyDuringChat, "An external choice does not rewrite a legacy preference")
        XCTAssertEqual(m.spotifyVolumeLimit,47)
        c.failRead = false
        _ = await c.bridge.send("status")
        XCTAssertFalse(m.spotifyDucking.canEnableLimit)
        m.spotifyDucking.observe(.init(presence:.inactive,callIdentifier:nil))
        c.value = false
        _ = await c.bridge.send("status")
        XCTAssertTrue(m.spotifyDucking.canEnableLimit)
        m.lowerSpotifyDuringChat = false
        await m.spotifyVolume.shutdown(preservingVolume:false)
    }

    func testOlderLightsActionKeepsAnExplicitLimitAndCurrentVersionCanTakeOver() async throws {
        let player = Player(), c = Companion()
        let m = try spotifyModel(player,c)
        c.value = nil
        m.lowerSpotifyDuringChat = true
        m.spotifyDucking.observe(.init(presence:.active,callIdentifier:"test"))
        await settle { m.spotifyVolume.message.contains("47") }
        XCTAssertTrue(m.lowerSpotifyDuringChat)
        XCTAssertEqual(player.writes, [47])
        c.bridge.disconnected()
        c.value = true
        _ = await c.bridge.send("status")
        await m.spotifyVolume.waitForPendingChanges()
        XCTAssertEqual(player.writes, [47,83])
        XCTAssertTrue(m.spotifyDucking.limitSuspended)
        m.spotifyVolumeLimit = 49
        m.spotifyDucking.observe(.init(presence:.active,callIdentifier:"test",microphoneMuted:false))
        await m.spotifyVolume.waitForPendingChanges()
        XCTAssertEqual(player.writes, [47,83])
        XCTAssertTrue(c.writes.isEmpty)
        m.lowerSpotifyDuringChat = false
        await m.spotifyVolume.shutdown(preservingVolume:false)
    }

    func testSpotifyDuckingRefusesWhenRestoreFailed() async throws {
        let player = Player(), c = Companion()
        let m = try spotifyModel(player,c)
        m.lowerSpotifyDuringChat = true
        m.spotifyDucking.observe(.init(presence:.active,callIdentifier:"test"))
        await settle { m.spotifyVolume.message.contains("47") }
        player.denied = true
        let outcome = await m.spotifyDucking.set(true)
        XCTAssertEqual(outcome.state, .unavailable)
        XCTAssertTrue(c.writes.isEmpty)
        XCTAssertFalse(m.lowerSpotifyDuringChat)
        XCTAssertEqual(player.permissionRequests,0)
        player.denied = false
        await m.spotifyVolume.shutdown(preservingVolume:false)
    }

    func testLightCommandSoundsFitSmallSettingsWithoutPlayback() async throws {
        let player = Player()
        let model = try model(player)
        for dark in [false, true] {
            let palette = Color.clear.settingsSheet(isPresented: .constant(true)) {
                LightCommandSounds(model: model)
            }.modifier(SettingsPalette())
            try await host(palette, name: dark ? "lights-dark" : "lights-light",
                           width: dark ? 540 : 380, height: 570, dark: dark) { view in
                try await Task.sleep(for: .milliseconds(180))
                view.layoutSubtreeIfNeeded()
                XCTAssertFalse(view.window?.isVisible ?? true)
                func scrollViews(_ v: NSView) -> [NSScrollView] {
                    (v as? NSScrollView).map { [$0] } ?? v.subviews.flatMap(scrollViews)
                }
                let scroll = try XCTUnwrap(scrollViews(view).first)
                XCTAssertLessThanOrEqual(scroll.documentView?.frame.width ?? .infinity, scroll.contentSize.width + 1)
            }
        }
        XCTAssertTrue(player.writes.isEmpty)
        await model.spotifyVolume.shutdown(preservingVolume: false)
    }

    func testSpotifyDuckingSettingsShowCompanionState() async throws {
        let player = Player(), c = Companion()
        let m = try spotifyModel(player,c)
        for (name,value,state) in [("ready",true,"ready"),("off",false,"off"),("unavailable",true,"unavailable")] {
            c.value = value; c.state = state
            _ = await c.bridge.send("status")
            try await host(Form { Section("Spotify") { SpotifyVolumeSettings(model:m) } }.formStyle(.grouped),
                           name:"spotify-ducking-"+name,width:360,height:580)
            try await host(Form { GroupBox("Spotify volume during Voice") { SpotifyVolumeSettings(model:m) } },
                           name:"spotify-gear-"+name,width:500,height:580,dark:false)
        }
        XCTAssertTrue(c.writes.isEmpty)
        XCTAssertTrue(player.writes.isEmpty)
        await m.spotifyVolume.shutdown(preservingVolume:false)
    }

    func testSharedSpotifySettingsExplainCeilingWithoutChangingSavedValues() async throws {
        let player = Player()
        let model = try self.model(player)
        model.fixtureLightSwitches(LumaBeatBridge { _, _ in throw LumaBeatBridge.Failure.unavailable })
        let oldLimit = model.spotifyVolumeLimit, oldEnabled = model.lowerSpotifyDuringChat
        for width in [CGFloat(500), 360] {
            try await host(Form { Section("Spotify") { SpotifyVolumeSettings(model: model) } }.formStyle(.grouped),
                name: "spotify-settings-\(Int(width))", width: width)
            
        }
        XCTAssertEqual(model.spotifyVolumeLimit, oldLimit); XCTAssertEqual(model.lowerSpotifyDuringChat, oldEnabled)
        XCTAssertTrue(player.writes.isEmpty)
        await model.notificationReplies.shutdown()
    }
    func testReadableDiagnosticsRenderGoodAndPartialEntriesWithoutChangingLogs() async throws {
        try isolatedHome()
        let source = "{\"event\":\"speech.input.route_changed\",\"time\":\"2026-12-02T15:56:48Z\",\"result\":\"confirmed\",\"device_id\":300}\n{\"event\":\"partial"
        let events = Diagnostics.recentEvents(in: source)
        XCTAssertEqual(events.count, 2)
        for width in [CGFloat(500), 360] {
            try await host(Form { Section("Diagnostics") { DisclosureGroup("Recent events", isExpanded: .constant(true)) {
                DiagnosticEventHistory(events: events)
            } } }.formStyle(.grouped), name: "diagnostics-events-\(Int(width))", width: width)
            
        }
        XCTAssertEqual(Diagnostics.recentEvents(in: source).map(\.id), events.map(\.id))
    }
}
