// The process that owns these taps also owns writes to the existing preference file.
// Keep the old location so an upgrade preserves both the switch and the amount.
import Darwin
import Foundation

public struct ReplyPlaybackChoice: Equatable {
    public var enabled: Bool
    public var amount: Int
    /// Let other apps ask the host to lower Spotify. Independent of the reply dip.
    public var apps: Bool
    public static let amounts = 3...24
    public static let initial = Self(enabled: false, amount: 12)
    public init(enabled: Bool, amount: Int, apps: Bool = false) {
        self.enabled = enabled
        self.amount = amount
        self.apps = apps
    }
}

public final class PlaybackHost {
    public static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/LumaBeat", isDirectory: true)
    }
    public enum Fault: Error { case busy, storage, invalid }
    private let fd: Int32
    private let file: URL
    let directory: URL

    public init(directory: URL = PlaybackHost.directory) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        self.directory = directory
        file = directory.appendingPathComponent("timing.json")
        let lock = directory.appendingPathComponent("reply-audio.lock").path
        let fd = open(lock, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Fault.storage }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let busy = errno == EWOULDBLOCK
            close(fd)
            throw busy ? Fault.busy : Fault.storage
        }
        self.fd = fd
    }

    private static func fields(at file: URL) throws -> [String: Any] {
        let bytes: Data
        do { bytes = try Data(contentsOf: file) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return [:]
        }
        guard let values = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { throw Fault.invalid }
        return values
    }

    private static func choice(_ fields: [String: Any]) throws -> ReplyPlaybackChoice {
        var choice = ReplyPlaybackChoice.initial
        func flag(_ key: String) throws -> Bool {
            guard let value = fields[key] else { return false }
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { throw Fault.invalid }
            return number.boolValue
        }
        choice.enabled = try flag("spotifyDucking")
        choice.apps = try flag("appDucking")
        if let value = fields["spotifyDuckingDb"] {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let amount = value as? Int, ReplyPlaybackChoice.amounts.contains(amount) else { throw Fault.invalid }
            choice.amount = amount
        }
        return choice
    }

    public static func read(at directory: URL = directory) throws -> ReplyPlaybackChoice {
        try choice(fields(at: directory.appendingPathComponent("timing.json")))
    }

    public func save(enabled: Bool?, amount: Int?, apps: Bool? = nil) throws -> ReplyPlaybackChoice {
        var values = try Self.fields(at: file)
        let previous = try Self.choice(values)
        if let enabled { values["spotifyDucking"] = enabled }
        if let amount { values["spotifyDuckingDb"] = amount }
        if let apps { values["appDucking"] = apps }
        let next = try Self.choice(values)
        if next != previous {
            let data = try JSONSerialization.data(withJSONObject: values)
            try data.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            guard try Self.choice(Self.fields(at: file)) == next else { throw Fault.storage }
        }
        return next
    }

    deinit { close(fd) }
}
