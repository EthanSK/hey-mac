import Foundation
import XCTest
@testable import HelloChat

final class WandPowerTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let key = "wandAnimations"
    private let permission = SpokenDispatchPermission(expires: nil, clock: { 1 })
    private var request: URL { directory.appendingPathComponent("settings.request") }
    private var lock: URL { directory.appendingPathComponent("settings.mcp.lock") }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testBothDirectionsPublishOneSavedSettingAndRequireReadback() throws {
        for value in [true, false] {
            try status(!value)
            var count = 0
            let owner = client { id in
                count += 1
                try self.status(value, id: id)
            }
            let result = owner.set(value, permission: permission)
            XCTAssertTrue(result.confirmed && result.attempted)
            XCTAssertEqual(count, 1)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["status.json"])
            let noChange = owner.set(value, permission: permission)
            XCTAssertTrue(noChange.confirmed && !noChange.attempted)
            XCTAssertEqual(count, 1)
        }
    }

    func testMatchingTemporarySwitchStillRequiresSavedWrite() throws {
        try status(true, temporary: true)
        let result = client { try self.status(true, id: $0) }.set(true, permission: permission)
        XCTAssertTrue(result.confirmed && result.attempted)
    }

    func testRejectedReceiptDifferentValueAndTemporaryValueNeverConfirm() throws {
        for scenario in 0..<6 {
            try status(false)
            let result = client { id in
                try self.status(scenario != 0, temporary: scenario == 1, id: scenario == 2 ? "unrelated" : id,
                                applied: scenario != 3, error: scenario == 4, pid: scenario == 5 ? 23 : 22)
            }.set(true, permission: permission)
            XCTAssertTrue(result.attempted && !result.confirmed)
            XCTAssertFalse(FileManager.default.fileExists(atPath: request.path))
        }
    }

    func testTimeoutRemovesOnlyOurRequestAndNeverRetries() throws {
        for replace in [false, true] {
            try status(false)
            var ids = Set<String>()
            let owner = client { id in
                ids.insert(id)
                if replace { try Data("successor".utf8).write(to: self.request, options: .atomic) }
            }
            let result = owner.set(true, permission: permission)
            XCTAssertTrue(result.attempted && !result.confirmed)
            XCTAssertEqual(ids.count, 1)
            if replace { XCTAssertEqual(try Data(contentsOf: request), Data("successor".utf8)) }
            else { XCTAssertFalse(FileManager.default.fileExists(atPath: request.path)) }
        }
    }

    func testBusyRequestAndLockStayUntouched() throws {
        try status(false)
        for file in [request, lock] {
            try Data("busy".utf8).write(to: file)
            let result = client().set(true, permission: permission)
            XCTAssertFalse(result.confirmed || result.attempted)
            XCTAssertEqual(try Data(contentsOf: file), Data("busy".utf8))
            try FileManager.default.removeItem(at: file)
        }
    }

    func testUnavailableStaleMalformedCancelledAndWrongProcessRefuseBeforeWriting() throws {
        let owner = client()
        XCTAssertFalse(owner.set(true, permission: permission).attempted)
        for scenario in 0..<6 {
            try status(scenario == 0 ? (0 as Any) : (false as Any), unavailable: scenario == 1,
                       age: scenario == 2 ? 20 : 0, pid: scenario == 3 ? 99 : 22, supported: scenario != 4)
            if scenario == 5 { permission.invalidate() }
            let result = owner.set(true, permission: permission)
            XCTAssertFalse(result.confirmed || result.attempted)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["status.json"])
        }
    }

    func testDefaultsPreserveCustomOwnersReplacementsAndDeletedRows() throws {
        let name = "wand.tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("Night wand", forKey: PhraseSlot.wandPowerOffPhrase.rawValue)
        PhraseList.seedDefaults(in: defaults, customPhrases: ["Magic Wand Debug View"])
        func rows() -> [PhraseSlot: [String]] { PhraseList.decode(defaults.object(forKey: PhraseList.defaultsKey)) }
        XCTAssertNil(rows()[.wandPowerOffPhrase])
        XCTAssertFalse(rows()[.wandDebugPhrase]?.contains("Magic Wand Debug View") ?? true)
        XCTAssertTrue(rows()[.wandPowerOnPhrase]?.contains("Magic Wand Power Mode on") == true)
        defaults.set([PhraseSlot.wandPowerOnPhrase.rawValue: ["My own phrase"]], forKey: PhraseList.defaultsKey)
        PhraseList.seedDefaults(in: defaults)
        XCTAssertEqual(rows()[.wandPowerOnPhrase], ["My own phrase"])
    }

    private func client(_ respond: @escaping (String) throws -> Void = { _ in XCTFail("Unexpected write") }) -> WandPower {
        var consumed = false
        return WandPower(directory: directory, ownsReceiver: { [22, 23].contains($0) }, wait: {
            guard !consumed else { return }
            consumed = true
            do {
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: self.request)) as? [String: Any])
                let token = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: self.lock)) as? [String: Any])
                let id = try XCTUnwrap(payload["id"] as? String)
                XCTAssertEqual(id.count, 32)
                XCTAssertEqual(token["id"] as? String, id)
                XCTAssertEqual(payload["version"] as? Int, 1)
                XCTAssertEqual(payload["scope"] as? String, "saved")
                let settings = try XCTUnwrap(payload["settings"] as? [String: Bool])
                XCTAssertEqual(Array(settings.keys), [self.key])
                try respond(id)
            } catch { XCTFail("\(error)") }
        })
    }

    private func status(_ value: Any, temporary: Bool = false, id: String? = nil, applied: Bool = true,
                        error: Bool = false, unavailable: Bool = false, age: TimeInterval = 0,
                        pid: Int = 22, supported: Bool = true) throws {
        let settings: [String: Any] = ["values": [key: value], "sessionOnly": temporary ? [key] : [],
            "sessionSelectable": supported ? [key] : [], "unavailable": unavailable ? [key: "locked"] : [:]]
        var state: [String: Any] = ["pid": pid, "settings": settings,
            "updatedAt": ISO8601DateFormatter().string(from: Date().addingTimeInterval(-age))]
        if let id {
            let receipt: [String: Any] = ["id": id, "applied": applied ? [key] : [], "errors": error ? [key: "failed"] : [:]]
            state["settingsRequest"] = receipt
        }
        try JSONSerialization.data(withJSONObject: state).write(to: directory.appendingPathComponent("status.json"), options: .atomic)
    }
}
