// The apps that have asked, and what the user decided. Only the host holding the lease writes
// this file, so both host apps keep the same choices. No audio, times or activity. — Claude Opus 5.6
import Foundation

public enum PlaybackAccess: String, Codable, Sendable {
    case allowed, waiting, denied
}

/// What an app can be allowed to do. There is no way to ask for audio itself.
public enum PlaybackPermission: String, Codable, CaseIterable, Sendable {
    case lowerSpotify
    case soundLevels
}

/// One row in the host's settings.
public struct PlaybackApp: Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let team: String
    /// Made by the host's own developer, so brief dips need no extra approval.
    public let sameDeveloper: Bool
    /// Only what this app has asked for.
    public let access: [PlaybackPermission: PlaybackAccess]

    /// Plain values for a status report. Leaves out the signing rule.
    public var summary: [String: String] {
        var result = ["id": id, "name": name]
        for (permission, choice) in access { result[permission.rawValue] = choice.rawValue }
        return result
    }
}

struct PlaybackApps {
    struct Entry: Codable, Equatable {
        let rule: String
        var name: String
        let team: String
        var asked: [PlaybackPermission]
        var choices: [String: Bool]
    }
    private struct Saved: Codable { var version = 1; var apps = [Entry]() }
    static let limit = 32
    private let file: URL
    private let team: String
    private(set) var entries = [Entry]()
    private(set) var unreadable = false

    init(directory: URL, team: String) {
        file = directory.appendingPathComponent("playback-apps.json")
        self.team = team
        // An unreadable file means no approvals. Never guess one.
        do {
            let data = try Data(contentsOf: file)
            guard data.count < 262_144,
                  let saved = try? JSONDecoder().decode(Saved.self, from: data),
                  saved.version == 1, saved.apps.count <= Self.limit,
                  Set(saved.apps.map(\.rule)).count == saved.apps.count,
                  saved.apps.allSatisfy({ Set($0.asked).count == $0.asked.count }) else {
                unreadable = true
                return
            }
            entries = saved.apps
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            // First use.
        } catch { unreadable = true }
    }

    private func access(_ entry: Entry, _ permission: PlaybackPermission) -> PlaybackAccess {
        if let choice = entry.choices[permission.rawValue] { return choice ? .allowed : .denied }
        // Turning on the shared switch covers this developer's own apps, for dips only.
        return permission == .lowerSpotify && !team.isEmpty && entry.team == team ? .allowed : .waiting
    }
    func access(_ peer: PlaybackPeer, _ permission: PlaybackPermission) -> PlaybackAccess {
        entries.first { $0.rule == peer.rule }.map { access($0, permission) } ?? .waiting
    }
    /// An app is allowed only once it has asked, so an unused choice never keeps an output open.
    func anyAllowed(_ permission: PlaybackPermission) -> Bool {
        entries.contains { $0.asked.contains(permission) && access($0, permission) == .allowed }
    }
    func notAllowed(_ permission: PlaybackPermission) -> [String] {
        entries.filter { access($0, permission) != .allowed }.map(\.rule)
    }
    var rows: [PlaybackApp] {
        entries.map { entry in
            PlaybackApp(id: PlaybackPeer.key(entry.rule), name: entry.name, team: entry.team,
                        sameDeveloper: !team.isEmpty && entry.team == team,
                        access: Dictionary(uniqueKeysWithValues: entry.asked.map { ($0, access(entry, $0)) }))
        }
    }

    /// Remember that this app asked. Returns false if there is no room for another app.
    mutating func note(_ peer: PlaybackPeer, _ permission: PlaybackPermission) -> Bool {
        guard !unreadable else { return false }
        let before = entries
        if let index = entries.firstIndex(where: { $0.rule == peer.rule }) {
            guard entries[index].name != peer.name || !entries[index].asked.contains(permission) else { return true }
            entries[index].name = peer.name
            if !entries[index].asked.contains(permission) { entries[index].asked.append(permission) }
        } else {
            // Every rebuild of a local app looks new. Replace the last one unless the user chose.
            if peer.team.isEmpty { entries.removeAll { $0.team.isEmpty && $0.name == peer.name && $0.choices.isEmpty } }
            // An app the user never decided on makes way for a new one. A decision never does.
            if entries.count >= Self.limit {
                guard let unused = entries.firstIndex(where: { entry in
                    entry.choices.isEmpty && !entry.asked.contains { access(entry, $0) == .allowed }
                }) else { return false }
                entries.remove(at: unused)
            }
            entries.append(Entry(rule: peer.rule, name: peer.name, team: peer.team, asked: [permission], choices: [:]))
        }
        do { try save() } catch { entries = before; unreadable = true; return false }
        return true
    }
    mutating func choose(_ id: String, _ permission: PlaybackPermission, _ allowed: Bool) throws {
        guard let index = entries.firstIndex(where: { PlaybackPeer.key($0.rule) == id }) else { return }
        let before = entries
        entries[index].choices[permission.rawValue] = allowed
        do { try save() } catch { entries = before; throw error }
    }
    mutating func forget(_ id: String) throws {
        let before = entries
        entries.removeAll { PlaybackPeer.key($0.rule) == id }
        do { try save() } catch { entries = before; throw error }
    }

    private func save() throws {
        guard !unreadable else { throw PlaybackHost.Fault.storage }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try encoder.encode(Saved(apps: entries)).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
