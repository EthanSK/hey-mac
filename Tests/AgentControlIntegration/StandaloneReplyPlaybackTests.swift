import Foundation
import XCTest
import ReplyPlayback
@testable import HelloChat

@MainActor final class StandaloneReplyPlaybackTests: XCTestCase {
    private final class Audio: ReplyPlaybackRendering {
        var deliver: (([String: Any]) -> Void)?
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
