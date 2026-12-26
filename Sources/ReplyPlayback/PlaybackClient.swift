// The whole client for other native Mac apps. It needs only Foundation and links to nothing
// else here. docs/playback-service.md describes the requests. — Claude Opus 5.6
import Darwin
import Foundation

public enum PlaybackLink {
    public static let version = 1
    public static let lineLimit = 4096
    /// Only the app running the service creates this. If it's missing, nobody is listening.
    public static var socket: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/LumaBeat/playback.sock")
    }

    static func address(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var address = sockaddr_un()
        let name = path.utf8CString
        guard name.count <= MemoryLayout.size(ofValue: address.sun_path) else { errno = ENAMETOOLONG; return -1 }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { field in name.withUnsafeBytes { field.copyBytes(from: $0) } }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }
}

/// One connection. Open a new one for each sound, while it loads, then call `dip` as it starts.
/// The host closes a connection nobody has used for a minute.
/// Every call can wait up to `timeout`, so never call it from an audio or main thread.
public final class PlaybackClient {
    public enum Fault: Error { case notRunning, noReply, tooLong }
    public struct Reply: Equatable {
        public let ok: Bool
        /// `dipping` or `ready` on success. See docs/playback-service.md for the others.
        public let state: String
        public let reason: String
        /// The app running the service, to name in your own settings.
        public let host: String
    }
    private let fd: Int32
    private let waitNs: UInt64
    private var received = Data()

    /// Throws `notRunning` if no app provides the service. Play your sound as normal.
    public init(socket: URL = PlaybackLink.socket, timeout: TimeInterval = 0.15) throws {
        guard timeout.isFinite, (0.001...60).contains(timeout) else { throw Fault.noReply }
        waitNs = UInt64(timeout * 1_000_000_000)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Fault.notRunning }
        var one: Int32 = 1
        var limit = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - timeout.rounded(.down)) * 1_000_000))
        let size = socklen_t(MemoryLayout<timeval>.size)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, size) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, size) == 0,
              PlaybackLink.address(socket.path, { Darwin.connect(fd, $0, $1) }) == 0 else {
            close(fd)
            throw Fault.notRunning
        }
        var uid = uid_t.max, gid = gid_t.max
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else {
            close(fd)
            throw Fault.notRunning
        }
        self.fd = fd
    }
    deinit { close(fd) }

    /// Check whether a dip would start at once. This makes no sound.
    public func status() throws -> Reply { try request("status") }
    /// Lower Spotify briefly. If it can't start at once, nothing happens later.
    public func dip(db: Int? = nil, attackMs: Int? = nil, holdMs: Int? = nil, releaseMs: Int? = nil) throws -> Reply {
        let overrides = ["db": db, "attackMs": attackMs, "holdMs": holdMs, "releaseMs": releaseMs]
        return try request("dip", overrides.compactMapValues { $0 })
    }
    /// Bring Spotify back early.
    public func cancel() throws -> Reply { try request("cancel") }

    public func request(_ operation: String, _ fields: [String: Any] = [:]) throws -> Reply {
        var message = fields
        message["v"] = PlaybackLink.version
        message["op"] = operation
        guard JSONSerialization.isValidJSONObject(message) else { throw Fault.noReply }
        let deadline = DispatchTime.now().uptimeNanoseconds + waitNs
        try write(JSONSerialization.data(withJSONObject: message))
        while true {
            let line = try next(until: deadline)
            // A level reading can arrive before the reply.
            if line["event"] != nil { continue }
            return Reply(ok: line["ok"] as? Bool == true, state: line["state"] as? String ?? "",
                         reason: line["reason"] as? String ?? "", host: line["host"] as? String ?? "")
        }
    }

    /// The next line from the host. After a `levels` request, each reading arrives here.
    public func next() throws -> [String: Any] {
        try next(until: DispatchTime.now().uptimeNanoseconds + waitNs)
    }

    // Samples can arrive every 50 ms. A sample or a fragment of a line
    // must never reset the deadline on the original request. — GPT-6.3 Astra
    private func next(until deadline: UInt64) throws -> [String: Any] {
        while true {
            if let end = received.firstIndex(of: 10) {
                let line = received[received.startIndex..<end]
                received.removeSubrange(...end)
                guard line.count < PlaybackLink.lineLimit,
                      let fields = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                      fields["v"] as? Int == PlaybackLink.version else { throw Fault.noReply }
                return fields
            }
            let now = DispatchTime.now().uptimeNanoseconds
            guard received.count < PlaybackLink.lineLimit, now < deadline else { throw Fault.noReply }
            var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&item, 1, Int32((deadline - now + 999_999) / 1_000_000))
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { throw Fault.noReply }
            var bytes = [UInt8](repeating: 0, count: 1024)
            let count = recv(fd, &bytes, bytes.count, MSG_DONTWAIT)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw Fault.noReply }
            received.append(contentsOf: bytes[0..<count])
        }
    }

    func write(_ request: Data) throws {
        guard request.count < PlaybackLink.lineLimit else { throw Fault.tooLong }
        let line = request + [10]
        let sent = line.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
        guard sent == line.count else { throw Fault.noReply }
    }
}
