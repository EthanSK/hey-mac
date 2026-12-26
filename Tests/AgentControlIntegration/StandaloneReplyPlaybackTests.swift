import Foundation
import XCTest
import ReplyPlayback
@testable import HelloChat

@MainActor final class StandaloneReplyPlaybackTests: XCTestCase {
    private final class Audio: ReplyPlaybackRendering {
        var deliver: (([String: Any]) -> Void)?
        let board = PlaybackBoard()
        private let lock = NSLock()
        private var asked = [PlaybackDemand]()
        var demands: [PlaybackDemand] { lock.withLock { asked } }
        func serve(_ demand: PlaybackDemand) { lock.withLock { asked.append(demand) } }
        var settings = [[String: Any]]()
        var release: (() -> Void)?
        func ducking(_ config: [String: Any]) { settings.append(config) }
        func routeChanged() {}
        func yieldPlayback(_ released: @escaping () -> Void) { release = released }
        func finish() { let done = release; release = nil; done?() }
    }

    private func fixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    // A Unix socket path has 104 bytes, which a deep temporary folder can use up.
    private func socketFixture() throws -> URL {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("work/ps.noindex/" + UUID().uuidString.prefix(8))
        try XCTSkipIf(url.path.utf8.count > 88, "This checkout’s path is too long for a socket")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func settle(_ message: String, _ ready: () -> Bool) async {
        let end = Date().addingTimeInterval(3)
        while !ready(), Date() < end { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(ready(), message)
    }

    // "Different apps integrate with it." Replies and other apps share one output, and
    // turning either one off must not close it for the other. — Claude Opus 5.6
    func testRepliesAndOtherAppsShareOneOutputAndHandItOverTogether() async throws {
        let dir = try socketFixture(), audio = Audio(), socket = dir.appendingPathComponent("playback.sock")
        func listening() -> Bool { FileManager.default.fileExists(atPath: socket.path) }
        try Data(#"{"version":1,"apps":[{"rule":"fixture","name":"Example","team":"","asked":["lowerSpotify"],"choices":{"lowerSpotify":true}}]}"#.utf8)
            .write(to: dir.appendingPathComponent("playback-apps.json"))
        var companion = false, prepared = 0, engines = 0
        let host = StandaloneReplyPlayback(directory: dir, watchWorkspace: false, makeEngine: { engines += 1; return audio },
                                           companionRunning: { companion }, incompatible: { false })
        host.preparePlayback = { prepared += 1; return true }
        host.start()
        XCTAssertFalse(listening(), "With both off, nothing listens or holds the audio")

        try host.save(apps: true)
        XCTAssertTrue(listening())
        await settle("An app allowed earlier needs Spotify ready") { audio.demands.last?.dips == true }
        await settle("Its row is listed") { host.apps.enabled && host.apps.apps.map(\.name) == ["Example"] }
        XCTAssertEqual(host.state, "off")
        XCTAssertTrue(audio.settings.isEmpty, "Other apps never turn on reply lowering")
        XCTAssertEqual(prepared, 0, "Nor do they wait for the older volume limit")
        // This test runs inside one of Apple's tools, which can run anybody's code.
        let stranger = try PlaybackClient(socket: socket, timeout: 2).next()
        XCTAssertEqual(stranger["reason"] as? String, "identity")

        try host.save(enabled: true, amount: 9)
        await settle("Replies join the same output") { audio.settings.count == 1 }
        XCTAssertEqual(prepared, 1)
        audio.deliver?(["ducking": ["state": "ducking", "reductionDb": 9, "reason": ""]])
        await settle("The reply dip is reported") { host.state == "ducking" && host.reduction == 9 }
        try host.save(enabled: false)
        XCTAssertEqual(audio.settings.last?["spotifyDucking"] as? Bool, false)
        XCTAssertNil(audio.release, "Other apps still need the output")
        audio.deliver?(["ducking": ["state": "ducking", "reductionDb": 9, "reason": ""]])
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(host.state, "off", "A late report can’t turn replies back on")
        XCTAssertEqual(audio.demands.count, 1, "Editing replies never disturbs other apps")

        try host.save(enabled: true)
        await settle("Replies return") { audio.settings.last?["spotifyDucking"] as? Bool == true }
        try host.save(apps: false)
        await settle("Other apps let go") { audio.demands.last?.dips == false }
        XCTAssertNil(audio.release, "Replies still need the output")
        XCTAssertTrue(listening(), "An app can still be told that this is off")
        XCTAssertEqual(engines, 1)

        try host.save(apps: true)
        companion = true
        host.refresh()
        XCTAssertFalse(listening(), "The socket closes before the lease is released")
        XCTAssertThrowsError(try PlaybackHost(directory: dir), "The audio is still closing")
        XCTAssertEqual(host.apps, .init())
        audio.finish()
        await Task.yield()
        XCTAssertTrue(try PlaybackHost.read(at: dir).apps, "The next host reads the same choice")
        _ = try PlaybackHost(directory: dir)
        host.stop()
    }

    func testCleanInstallEditStatusAndOff() async throws {
        let dir = try fixture(), audio = Audio()
        let host = StandaloneReplyPlayback(directory: dir, watchWorkspace: false, makeEngine: { audio },
                                           companionRunning: { false }, incompatible: { false })
        host.start()
        XCTAssertFalse(host.settings.enabled)
        XCTAssertTrue(audio.settings.isEmpty)
        try host.save(enabled: nil, amount: 9)
        XCTAssertTrue(audio.settings.isEmpty)
        try host.save(enabled: true, amount: nil)
        XCTAssertEqual(audio.settings.count, 1)
        XCTAssertEqual(audio.settings.last?["spotifyDuckingDb"] as? Int, 9)
        audio.deliver?(["ducking": ["state": "ducking", "reductionDb": 9, "reason": ""]])
        await Task.yield()
        XCTAssertEqual(host.state, "ducking")
        XCTAssertEqual(host.reduction, 9)
        try host.save(enabled: nil, amount: 6)
        XCTAssertEqual(audio.settings.last?["spotifyDuckingDb"] as? Int, 6)
        XCTAssertThrowsError(try host.save(enabled: nil, amount: 25))
        XCTAssertEqual(try PlaybackHost.read(at: dir).amount, 6)
        try host.save(enabled: false, amount: nil)
        XCTAssertFalse(try PlaybackHost.read(at: dir).enabled)
        audio.finish()
        await Task.yield()
        XCTAssertEqual(host.state, "off")
    }

    func testOneOwnerDuringHandoffAndFreshPreferenceAfterExit() async throws {
        let dir = try fixture(), audio = Audio()
        let file = dir.appendingPathComponent("timing.json")
        try Data(#"{"spotifyDucking":true,"spotifyDuckingDb":9,"lighting":{"mode":"paused"},"codexBoostDb":4}"#.utf8).write(to: file)
        var companion = false
        let host = StandaloneReplyPlayback(directory: dir, watchWorkspace: false, makeEngine: { audio },
                                           companionRunning: { companion }, incompatible: { false })
        host.start()
        XCTAssertEqual(audio.settings.count, 1)
        XCTAssertThrowsError(try PlaybackHost(directory: dir))
        companion = true
        host.refresh()
        // A slow or stalled audio close must keep the other host out.
        XCTAssertThrowsError(try PlaybackHost(directory: dir))
        XCTAssertThrowsError(try host.save(enabled: false, amount: 16))
        audio.finish()
        await Task.yield()
        var other: PlaybackHost? = try PlaybackHost(directory: dir)
        _ = try other?.save(enabled: true, amount: 15)
        other = nil
        companion = false
        host.refresh()
        XCTAssertEqual(audio.settings.count, 2)
        XCTAssertEqual(host.settings.amount, 15)
        let values = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(values["codexBoostDb"] as? Int, 4)
        XCTAssertEqual((values["lighting"] as? [String: String])?["mode"], "paused")
        host.stop()
        audio.finish()
    }

    func testOldAppAndUnreadablePreferencesCannotOpenOrOverwrite() async throws {
        let dir = try fixture(), audio = Audio(), file = dir.appendingPathComponent("timing.json")
        var old = true
        let host = StandaloneReplyPlayback(directory: dir, watchWorkspace: false, makeEngine: { audio },
                                           companionRunning: { false }, incompatible: { old })
        try Data(#"{"spotifyDucking":true,"spotifyDuckingDb":9}"#.utf8).write(to: file)
        host.start()
        XCTAssertEqual(host.reason, "older")
        XCTAssertThrowsError(try host.save(enabled: false, amount: nil))
        old = false
        let broken = Data("{".utf8)
        try broken.write(to: file)
        host.refresh()
        XCTAssertEqual(host.reason, "storage")
        XCTAssertThrowsError(try host.save(enabled: false, amount: nil))
        XCTAssertEqual(try Data(contentsOf: file), broken)
        XCTAssertTrue(audio.settings.isEmpty)
        host.stop()
    }
}
