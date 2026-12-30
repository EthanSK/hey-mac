import Foundation
import CryptoKit

extension HueChange {
    // An unknown spoken name may include unrelated speech. Keep it out of
    // the on-disk fallback journal while still distinguishing each target.
    var journalTarget: String {
        guard let groupName else { return receipt }
        let token = SHA256.hash(data: Data(groupName.precomposedStringWithCanonicalMapping.utf8))
        return adjustment.receipt + "@" + Data(token).base64EncodedString()
    }
}

// One owner for “light brightness plus ten” and “light colour blue”, from
// speech or agent control. The Hue helper selects the lamps and verifies them.
// Keep exact, per-lamp baselines only in memory. A different set, manual
// adjustment or failed readback must never authorize an old undo.
@MainActor final class HueLights {
    struct Result {
        let confirmed: Bool
        let attempted: Bool
        let message: String
        var count = 0

        static func refused(_ reason: String) -> Result {
            Result(confirmed: false, attempted: false, message: reason)
        }
        static let unknown = Result(confirmed: false, attempted: true,
                                    message: "Couldn’t confirm every light. Check Philips Hue.")
    }
    struct Sample: Codable, Equatable {
        let id: UUID
        let level: Double?
        let xy: [Double]?
        let mirek: Int?
    }
    typealias Snapshot = [Sample]
    struct Request: Encodable {
        let control: String
        let expires: Double
        var group: String?
        var groupID: UUID?
        var level: Int?
        var delta: Int?
        var xy: [Double]?
        var expected: Snapshot?
        var target: Snapshot?
    }
    struct Response: Decodable {
        let status: String
        let count: Int
        let before: Snapshot?
        let after: Snapshot?
        var groupID: UUID?
        var groupName: String?

        func matches(_ group: String?) -> Bool {
            guard let group else { return groupID == nil && groupName == nil }
            return groupID != nil && groupName.flatMap(HueGroup.key) == group
        }
    }

    private let send: (Request, SpokenDispatchPermission?) async throws -> Response
    private struct Control: Equatable {
        let slot: PhraseSlot
        let group: String?
    }
    // Two groups may have identical lamps today. Keep the bridge identity as
    // well as the name so a renamed/replaced group cannot inherit an undo.
    private struct State: Equatable {
        let groupID: UUID?
        let lamps: Snapshot
    }
    private var history = AdjustmentHistory<Control, State>()
    private var busy = false
    init(send: @escaping (Request, SpokenDispatchPermission?) async throws -> Response = { request, permission in
        guard let helper = MicLightHelper.installed() else { throw MicLightHelper.Failure.missing }
        let data = try await helper.adjustLights(JSONEncoder().encode(request), permission: permission)
        return try JSONDecoder().decode(Response.self, from: data)
    }) {
        self.send = send
    }

    func apply(_ change: HueChange, slot: PhraseSlot, expires: Double,
               permission: SpokenDispatchPermission? = nil) async -> Result {
        guard !busy, expires > Date().timeIntervalSince1970,
              HueChange.fromReceipt(change.receipt, slot: slot) == change else {
            return .refused("Light command expired or busy.")
        }
        busy = true
        defer { busy = false }
        let key = Control(slot: slot, group: change.groupName)
        let brightness = slot == .lightBrightnessPhrase
        // A new operation name is essential. Older helpers would ignore a
        // group field on an ordinary request and change the whole home.
        let control = key.group == nil ? (brightness ? "brightness" : "colour")
                                       : (brightness ? "groupBrightness" : "groupColour")
        var request = Request(control: control, expires: expires, group: key.group)
        switch change.adjustment {
        case .group: return .refused("Choose one Hue room or zone.")
        case .level(.absolute(let amount)): request.level = amount
        case .level(.relative(let amount)), .rotate(let amount): request.delta = amount
        case .shade(let colour): request.xy = colour.xy
        case .history(let step):
            guard let move = history.transition(step, on: key) else {
                return .refused(AdjustmentHistoryError.empty.message)
            }
            request.groupID = move.expected.groupID
            request.expected = move.expected.lamps
            request.target = move.target.lamps
        }
        let answer = await run(request, permission: permission)
        guard case .success(let reply) = answer else { return refusal(answer) }
        guard reply.matches(key.group), let before = reply.before, let after = reply.after, !before.isEmpty,
              before.count == reply.count, before.map(\.id) == after.map(\.id),
              Set(before.map(\.id)).count == before.count else { return .unknown }
        let prior = State(groupID: reply.groupID, lamps: before)
        let current = State(groupID: reply.groupID, lamps: after)
        if case .history(let step) = change.adjustment {
            guard history.confirm(step, on: key, from: prior, to: current) else { return .unknown }
        } else {
            history.record(key, from: prior, to: current)
        }
        let count = reply.count
        return Result(confirmed: true, attempted: before != after,
                      message: "\(reply.groupName ?? slot.settingsTitle) · \(count) \(count == 1 ? "light" : "lights")", count: count)
    }

    func inspect(expires: Double, group: String? = nil) async -> Result {
        let key = group.flatMap(HueGroup.key)
        guard group == nil || key != nil else { return .refused("Choose one Hue room or zone.") }
        let answer = await run(Request(control: key == nil ? "inspect" : "inspectGroup", expires: expires, group: key))
        guard case .success(let reply) = answer else { return refusal(answer) }
        guard reply.matches(key) else { return .refused("Couldn’t verify the Hue group.") }
        return Result(confirmed: true, attempted: false, message: reply.groupName ?? "Hue Bridge connected.", count: reply.count)
    }

    private enum Answer { case success(Response), failure(Result) }
    private func refusal(_ answer: Answer) -> Result {
        if case .failure(let result) = answer { return result }
        return .unknown
    }
    private func run(_ request: Request, permission: SpokenDispatchPermission? = nil) async -> Answer {
        do {
            let reply = try await send(request, permission)
            switch reply.status {
            case "ok": return .success(reply)
            case "group": return .failure(.refused("Couldn’t use that Hue room or zone. Check its name and access."))
            case "changed": return .failure(.refused("Lights changed since the last command."))
            case "empty": return .failure(.refused("No available Hue lights are on."))
            case "busy": return .failure(.refused("Pause lighting effects first."))
            case "expired": return .failure(.refused("Light command expired."))
            case "unavailable":
                return .failure(.refused(request.group == nil ? "Check the Hue Bridge connection."
                    : "Check the Hue Bridge connection and update your Hue controller."))
            default: return .failure(.unknown)
            }
        } catch is CancellationError {
            return .failure(.refused("Light command expired."))
        } catch MicLightHelper.Failure.missing {
            return .failure(.refused("Set up Philips Hue in Lights Action settings in Hey Mac."))
        } catch { return .failure(.unknown) }
    }
}
