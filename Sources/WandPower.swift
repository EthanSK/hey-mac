import AppKit
import Foundation

/// “Power Mode” is Receiver's saved wandAnimations switch. Never write the
/// underlying animation choices or keep a second preference in Hey Mac.
struct WandPower {
    struct Result {
        let confirmed: Bool
        let attempted: Bool
        let message: String
    }

    var directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/WandReceiver")
    var ownsReceiver: (Int32) -> Bool = { pid in
        let instances = NSRunningApplication.runningApplications(withBundleIdentifier: AppNameSpellings.wandReceiverID)
            .filter { !$0.isTerminated }
        return instances.count == 1 && instances.first?.processIdentifier == pid
    }
    var wait: () -> Void = { Thread.sleep(forTimeInterval: 0.05) }

    // Use the same exclusive mailbox and versioned receipt as Receiver's
    // dashboard. A late or unrelated status change never confirms our write.
    func set(_ enabled: Bool, permission: SpokenDispatchPermission) -> Result {
        func refused(_ reason: String) -> Result {
            .init(confirmed: false, attempted: false, message: reason)
        }
        let unavailable = refused("Open Wand Receiver and try again.")
        let busy = refused("Wand Receiver is handling another settings change.")
        let confirmed = Result(confirmed: true, attempted: true, message: enabled ? "Power Mode is on." : "Power Mode is off.")
        let unknown = Result(confirmed: false, attempted: true, message: "Wand Receiver didn’t confirm the change.")
        guard trustedDirectory, let initial = status(), permission.permits() else { return unavailable }
        let id = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let lock = directory.appendingPathComponent("settings.mcp.lock")
        let temporary = directory.appendingPathComponent(".settings-" + id)
        let target = directory.appendingPathComponent("settings.request")
        guard let token = try? JSONSerialization.data(withJSONObject: ["id": id, "pid": getpid()]),
              let data = try? JSONSerialization.data(withJSONObject: [
                "version": 1, "id": id, "scope": "saved", "settings": [Self.key: enabled]
              ]) else { return unavailable }
        let fd = create(lock, bytes: token)
        guard fd >= 0 else { return busy }
        defer { removeOwned(lock, fd: fd); close(fd) }
        guard let current = status(), current.pid == initial.pid else { return unavailable }
        var info = stat()
        guard lstat(target.path, &info) != 0 && errno == ENOENT else { return busy }
        if current.saved(enabled) {
            return .init(confirmed: true, attempted: false, message: confirmed.message)
        }
        let request = create(temporary, bytes: data)
        guard request >= 0 else { return unavailable }
        defer { removeOwned(temporary, fd: request); close(request) }
        guard ownsReceiver(current.pid), (try? permission.claimDispatch()) != nil else {
            return refused("The Power Mode request expired.")
        }
        guard link(temporary.path, target.path) == 0 else { return busy }
        defer { removeOwned(target, fd: request) }
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        for _ in 0..<60 {
            wait()
            guard ProcessInfo.processInfo.systemUptime <= deadline, let next = status(),
                  next.pid == current.pid else { break }
            guard let receipt = next.settingsRequest, receipt.id == id else { continue }
            guard receipt.errors.isEmpty, receipt.applied.contains(Self.key), next.saved(enabled) else { break }
            return confirmed
        }
        return unknown
    }

    private static let key = "wandAnimations"
    private struct Status: Decodable {
        struct Settings: Decodable {
            struct Values: Decodable { let wandAnimations: Bool }
            let values: Values
            let sessionSelectable: [String]
            let sessionOnly: [String]
            let unavailable: [String: String]
        }
        struct Receipt: Decodable {
            let id: String
            let applied: [String]
            let errors: [String: String]
        }
        let pid: Int32
        let updatedAt: Date
        let settings: Settings
        let settingsRequest: Receipt?
        func saved(_ value: Bool) -> Bool {
            settings.values.wandAnimations == value && !settings.sessionOnly.contains(WandPower.key)
        }
    }

    private var trustedDirectory: Bool {
        var info = stat()
        return lstat(directory.path, &info) == 0 && info.st_uid == geteuid()
            && info.st_mode & S_IFMT == S_IFDIR && info.st_mode & 0o022 == 0
    }

    private func status() -> Status? {
        let file = directory.appendingPathComponent("status.json")
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o022 == 0, info.st_size > 0, info.st_size <= 1_048_576,
              let data = try? handle.read(upToCount: Int(info.st_size)), data.count == info.st_size,
              let state = try? decoder.decode(Status.self, from: data), state.pid > 0,
              (-5...1).contains(state.updatedAt.timeIntervalSinceNow), ownsReceiver(state.pid),
              state.settings.sessionSelectable.contains(Self.key), state.settings.unavailable[Self.key] == nil
        else { return nil }
        return state
    }

    private func create(_ url: URL, bytes: Data) -> Int32 {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return -1 }
        guard bytes.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) == bytes.count else {
            removeOwned(url, fd: fd)
            close(fd)
            return -1
        }
        return fd
    }

    // Receiver consumes the request by unlinking it. Don't remove a successor.
    private func removeOwned(_ file: URL, fd: Int32) {
        var ours = stat(), theirs = stat()
        if fstat(fd, &ours) == 0, lstat(file.path, &theirs) == 0,
           ours.st_dev == theirs.st_dev, ours.st_ino == theirs.st_ino {
            unlink(file.path)
        }
    }
}
