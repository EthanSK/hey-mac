// One line of the protocol in docs/playback-service.md. Anything out of range is refused with
// the field at fault, never adjusted, so a client finds its own mistake. — Claude Opus 5.6
import Foundation

struct PlaybackRequest {
    enum Operation: String { case status, dip, cancel, levels, stop }
    struct Fault: Error, Equatable { let id: String?, reason: String }

    let id: String?
    let operation: Operation
    let app: String
    let dip: PlaybackDip

    init(_ line: Data) throws {
        guard let fields = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            throw Fault(id: nil, reason: "json")
        }
        var id: String?
        if let value = fields["id"] {
            guard let text = value as? String, text.utf8.count <= 64 else { throw Fault(id: nil, reason: "id") }
            id = text
        }
        func whole(_ key: String, in range: ClosedRange<Int>, or usual: Int) throws -> Int {
            guard let value = fields[key] else { return usual }
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let result = Int(exactly: number.doubleValue), range.contains(result) else { throw Fault(id: id, reason: key) }
            return result
        }
        guard try whole("v", in: 1...Int(Int32.max), or: 0) == PlaybackLink.version else { throw Fault(id: id, reason: "v") }
        guard let name = fields["op"] as? String, let operation = Operation(rawValue: name) else { throw Fault(id: id, reason: "op") }
        guard let app = (fields["app"] ?? AudioSource.music.bundle) as? String, app.utf8.count <= 160 else {
            throw Fault(id: id, reason: "app")
        }
        let usual = PlaybackDip()
        self.id = id
        self.operation = operation
        self.app = app
        dip = PlaybackDip(db: try whole("db", in: PlaybackDip.depths, or: usual.db),
                          attackMs: try whole("attackMs", in: PlaybackDip.attacks, or: usual.attackMs),
                          holdMs: try whole("holdMs", in: PlaybackDip.holds, or: usual.holdMs),
                          releaseMs: try whole("releaseMs", in: PlaybackDip.releases, or: usual.releaseMs))
    }
}
