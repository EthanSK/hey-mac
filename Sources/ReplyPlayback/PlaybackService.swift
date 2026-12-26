// "You set it up once, and then different apps integrate with it and communicate with it."
// Only the app holding PlaybackHost's lease runs this, so one process ever captures or plays
// the audio. Others can ask for a brief dip or for sound levels. No request returns audio,
// changes the Spotify slider or works before the user turns this on. — Claude Opus 5.6
import Darwin
import Foundation

public final class PlaybackService: @unchecked Sendable {
    public struct Report: Equatable, Sendable {
        public var enabled = false
        /// off, waiting, idle, connecting, ready, dipping or unavailable.
        public var state = "off"
        public var reason = ""
        /// Measured in the audio callback, never copied from a request.
        public var reductionDb = 0
        /// The app lowering Spotify now.
        public var app = ""
        /// Dips the audio callback has applied since this host started.
        public var dips = 0
        public var apps = [PlaybackApp]()
        public init() {}
    }
    static let connectionLimit = 8
    static let connectionsPerApp = 3
    static let idleLimit: TimeInterval = 60

    private final class Connection {
        let fd: Int32
        let peer: PlaybackPeer
        let source: DispatchSourceRead
        var received = Data()
        var used: TimeInterval
        var refusals = 0
        // Only while reading what the app sent during a slow signature check.
        var late = false
        var streams = [String: AudioSource]()
        var quiet = Set<String>()
        var open = true
        init(_ fd: Int32, _ peer: PlaybackPeer, _ source: DispatchSourceRead, _ now: TimeInterval) {
            self.fd = fd
            self.peer = peer
            self.source = source
            used = now
        }
    }
    // Shared by all of an app's connections, so reconnecting doesn't reset it.
    private struct Allowance {
        var requests = 20.0, dips = 6.0, at: TimeInterval
        mutating func take(dip: Bool, _ now: TimeInterval) -> Bool {
            requests = min(20, requests + (now - at) * 10)
            dips = min(6, dips + (now - at) * 2)
            at = now
            guard requests >= 1, !dip || dips >= 1 else { return false }
            requests -= 1
            if dip { dips -= 1 }
            return true
        }
    }

    private let queue = DispatchQueue(label: "com.ethansk.LumaBeat.service", qos: .userInitiated)
    // Checking a signature reads the app from disk. Never hold up another app's dip for it.
    private let vetting = DispatchQueue(label: "com.ethansk.LumaBeat.service.identity", qos: .userInitiated, attributes: .concurrent)
    private let directory: URL
    private let host: String
    private let board: PlaybackBoard
    private let identify: (Int32) -> PlaybackPeer?
    private let serve: (PlaybackDemand) -> Void
    private let own: [String]
    private var apps: PlaybackApps
    private var changed: ((Report) -> Void)?
    private var enabled = false
    private var fault = ""
    private var listener: DispatchSourceRead?
    private var connections = [Connection]()
    private var checking = 0
    private var generation = 0
    private var allowances = [String: Allowance]()
    private var demand = PlaybackDemand()
    private var lowering: (app: String, rule: String, until: TimeInterval)?
    private var report = Report()
    private var meter: DispatchSourceTimer?
    private var housekeeping: DispatchSourceTimer?
    private var heard = [AudioSource: TimeInterval]()
    private var path: String { directory.appendingPathComponent(PlaybackLink.socket.lastPathComponent).path }
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// The caller must hold the lease until `stop()` returns.
    public convenience init(holding lease: PlaybackHost, host: String, board: PlaybackBoard,
                            serve: @escaping (PlaybackDemand) -> Void) {
        self.init(holding: lease, host: host, board: board, team: PlaybackPeer.ownTeam(),
                  identify: PlaybackPeer.connected, serve: serve)
    }
    init(holding lease: PlaybackHost, host: String, board: PlaybackBoard, team: String,
         identify: @escaping (Int32) -> PlaybackPeer?, serve: @escaping (PlaybackDemand) -> Void) {
        directory = lease.directory
        self.host = host
        self.board = board
        self.identify = identify
        self.serve = serve
        apps = PlaybackApps(directory: lease.directory, team: team)
        // Neither host is a player. Their output includes Spotify's replacement and private speech.
        own = ["com.ethansk.heychat"] + [Bundle.main.bundleIdentifier?.lowercased()].compactMap { $0 }
    }
    deinit {
        // Leave the path alone. Without `stop()`, another host may already own it.
        listener?.cancel()
        for connection in connections { connection.source.cancel() }
        meter?.cancel()
        housekeeping?.cancel()
    }

    /// Called on a private queue after anything in the report changes.
    public func observe(_ change: @escaping (Report) -> Void) {
        queue.async { [self] in
            changed = change
            change(report)
        }
    }

    @discardableResult public func start() -> Bool {
        queue.sync {
            guard listener == nil else { return true }
            let opened = listen()
            fault = opened && !apps.unreadable ? "" : "storage"
            if opened {
                board.observe { [weak self] in self?.queue.async { self?.publish() } }
                updateDemand()
            }
            publish()
            return opened
        }
    }

    /// Call this before releasing the lease. After that, the socket's path belongs to the next host.
    public func stop() {
        queue.sync {
            guard let listener else { return }
            generation += 1
            unlink(path)
            listener.cancel()
            self.listener = nil
            board.observe(nil)
            for connection in connections { close(connection) }
            updateDemand()
            housekeeping?.cancel()
            housekeeping = nil
            changed = nil
        }
    }

    /// The user's shared switch.
    public func allow(_ value: Bool) {
        queue.async { [self] in
            guard enabled != value else { return }
            enabled = value
            applyAccess()
        }
    }
    /// The user's choice for one app.
    public func choose(_ id: String, _ permission: PlaybackPermission, _ allowed: Bool) {
        queue.async { [self] in
            fault = (try? apps.choose(id, permission, allowed)) == nil ? "storage" : ""
            applyAccess()
        }
    }
    public func forget(_ id: String) {
        queue.async { [self] in
            if let rule = apps.entries.first(where: { PlaybackPeer.key($0.rule) == id })?.rule {
                board.endDip(.music, app: rule, releaseMs: 300)
            }
            fault = (try? apps.forget(id)) == nil ? "storage" : ""
            applyAccess()
        }
    }
    private func applyAccess() {
        // Turning access off takes effect now, including on a dip or reading in progress.
        let ending = enabled ? apps.notAllowed(.lowerSpotify) : apps.entries.map(\.rule)
        for rule in ending { board.endDip(.music, app: rule, releaseMs: 300) }
        if let dip = lowering, ending.contains(dip.rule) { lowering = nil }
        for connection in connections where !connection.streams.isEmpty {
            guard let state = refusal(connection.peer, .soundLevels) else { continue }
            for id in connection.streams.keys { send(["id": id, "event": "ended", "state": state], to: connection) }
            connection.streams = [:]
        }
        updateDemand()
        publish()
    }

    // MARK: Connections

    private func listen() -> Bool {
        var folder = stat()
        guard lstat(directory.path, &folder) == 0, folder.st_mode & S_IFMT == S_IFDIR,
              folder.st_uid == geteuid(), folder.st_mode & 0o022 == 0 else { return false }
        // The lease proves that anything here is left over from a host that has gone.
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              PlaybackLink.address(path, { Darwin.bind(fd, $0, $1) }) == 0 else {
            Darwin.close(fd)
            return false
        }
        guard chmod(path, 0o600) == 0, Darwin.listen(fd, Int32(Self.connectionLimit)) == 0 else {
            Darwin.close(fd)
            unlink(path)
            return false
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.accept(fd) }
        source.setCancelHandler { Darwin.close(fd) }
        listener = source
        source.resume()
        return true
    }

    private func accept(_ listener: Int32) {
        while true {
            let fd = Darwin.accept(listener, nil, nil)
            guard fd >= 0 else {
                if errno == EINTR || errno == ECONNABORTED { continue }
                return
            }
            var one: Int32 = 1
            guard connections.count + checking < Self.connectionLimit,
                  fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                Darwin.close(fd)
                continue
            }
            checking += 1
            let current = generation, opened = now
            vetting.async { [weak self, identify] in
                let peer = identify(fd)
                guard let self else { Darwin.close(fd); return }
                self.queue.async {
                    self.checking -= 1
                    guard current == self.generation, self.listener != nil else { Darwin.close(fd); return }
                    self.admit(fd, peer, opened: opened)
                }
            }
        }
    }

    private func admit(_ fd: Int32, _ peer: PlaybackPeer?, opened: TimeInterval) {
        guard let peer, connections.filter({ $0.peer.rule == peer.rule }).count < Self.connectionsPerApp else {
            write(["ok": false, "state": peer == nil ? "invalid" : "busy", "reason": peer == nil ? "identity" : "connections"], fd)
            Darwin.close(fd)
            return
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let connection = Connection(fd, peer, source, now)
        source.setEventHandler { [weak self, weak connection] in
            guard let self, let connection else { return }
            self.read(connection)
        }
        source.setCancelHandler { Darwin.close(fd) }
        connections.append(connection)
        source.resume()
        // On a busy Mac the check can outlast the sound. Answer a dip sent meanwhile, but don't play it.
        if (now - opened) * 1_000_000_000 > Double(DipLayer.patience) {
            connection.late = true
            read(connection)
            connection.late = false
        }
        guard housekeeping == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 15, repeating: 15, leeway: .seconds(2))
        timer.setEventHandler { [weak self] in self?.closeIdle() }
        housekeeping = timer
        timer.resume()
    }

    private func closeIdle() {
        for connection in connections where connection.streams.isEmpty && now - connection.used > Self.idleLimit { close(connection) }
        // Keep a recent limit, or reconnecting would clear it.
        allowances = allowances.filter { rule, allowance in
            now - allowance.at < Self.idleLimit || connections.contains { $0.peer.rule == rule }
        }
        if connections.isEmpty && allowances.isEmpty { housekeeping?.cancel(); housekeeping = nil }
    }

    private func close(_ connection: Connection) {
        guard connection.open else { return }
        connection.open = false
        connection.source.cancel()
        connections.removeAll { $0 === connection }
        if !connection.streams.isEmpty { updateDemand() }
    }

    private func read(_ connection: Connection) {
        guard connection.open else { return }
        var bytes = [UInt8](repeating: 0, count: PlaybackLink.lineLimit)
        let count = recv(connection.fd, &bytes, bytes.count, 0)
        guard count > 0 else {
            if count == 0 || (errno != EAGAIN && errno != EINTR) { close(connection) }
            return
        }
        connection.received.append(contentsOf: bytes[0..<count])
        while connection.open, let end = connection.received.firstIndex(of: 10) {
            let line = Data(connection.received[connection.received.startIndex..<end])
            connection.received.removeSubrange(...end)
            guard line.count < PlaybackLink.lineLimit else { return drop(connection, "size") }
            handle(line, connection)
        }
        if connection.received.count >= PlaybackLink.lineLimit { drop(connection, "size") }
    }
    private func drop(_ connection: Connection, _ reason: String) {
        send(["ok": false, "state": "invalid", "reason": reason], to: connection)
        close(connection)
    }

    // MARK: Requests

    private func refusal(_ peer: PlaybackPeer, _ permission: PlaybackPermission) -> String? {
        guard enabled else { return "off" }
        switch apps.access(peer, permission) {
        case .allowed: return nil
        case .waiting: return "approval"
        case .denied: return "denied"
        }
    }

    private func handle(_ line: Data, _ connection: Connection) {
        connection.used = now
        let request: PlaybackRequest?, problem: PlaybackRequest.Fault?
        do { request = try PlaybackRequest(line); problem = nil }
        catch { request = nil; problem = error as? PlaybackRequest.Fault }

        let peer = connection.peer
        // A rejected request to lower an unsupported player still counts
        // against the general rate limit. It cannot spend a Spotify dip.
        let asksForDip = request?.operation == .dip && request?.app.lowercased() == AudioSource.music.bundle
        guard allowances[peer.rule, default: Allowance(at: now)].take(dip: asksForDip, now) else {
            connection.refusals += 1
            reply(connection, request?.id ?? problem?.id, "busy", "rate")
            if connection.refusals > 40 { close(connection) }
            return
        }
        connection.refusals = 0
        guard let request else { return reply(connection, problem?.id, "invalid", problem?.reason ?? "json") }

        if request.operation == .stop {
            guard let id = request.id, connection.streams.removeValue(forKey: id) != nil else {
                return reply(connection, request.id, "invalid", "id")
            }
            connection.quiet.remove(id)
            updateDemand()
            return reply(connection, id, "stopped", ok: true)
        }
        let permission: PlaybackPermission = request.operation == .levels ? .soundLevels : .lowerSpotify
        guard let source = AudioSource(player: request.app), !own.contains(where: source.bundle.lowercased().hasPrefix),
              // Lowering means replacing an app's output. Only Spotify has that safe route.
              permission == .soundLevels || source == .music else {
            return reply(connection, request.id, "unavailable", "app")
        }
        // Note who asked even while this is off, so the user can see it before turning it on.
        guard apps.note(peer, permission) else {
            if apps.unreadable {
                fault = "storage"
                publish()
                return reply(connection, request.id, "unavailable", fault)
            }
            return reply(connection, request.id, "busy", "apps")
        }
        updateDemand()
        defer { publish() }

        if let state = refusal(peer, permission) { return reply(connection, request.id, state) }

        switch request.operation {
        case .status:
            let (state, reason) = Self.words(board.state(source))
            reply(connection, request.id, state, reason, ok: state == "ready", includeControls: true)
        case .dip:
            guard !connection.late else { return reply(connection, request.id, "connecting") }
            switch board.dip(source, request.dip, app: peer.rule) {
            case .started:
                reply(connection, request.id, "dipping", ok: true)
                started(request.dip, peer)
            case .full:
                reply(connection, request.id, "busy", "dips")
            case .waiting(let state):
                let (word, reason) = Self.words(state)
                reply(connection, request.id, word, reason)
            }
        case .cancel:
            board.endDip(source, app: peer.rule, releaseMs: request.dip.releaseMs)
            if lowering?.rule == peer.rule { lowering?.until = now + Double(request.dip.releaseMs) / 1000 }
            reply(connection, request.id, Self.words(board.state(source)).0, ok: true)
        case .levels:
            guard let id = request.id else { return reply(connection, nil, "invalid", "id") }
            guard connection.streams[id] != nil || connections.reduce(0, { $0 + $1.streams.count }) < Self.connectionLimit else {
                return reply(connection, id, "busy", "levels")
            }
            connection.streams[id] = source
            connection.quiet.remove(id)
            updateDemand()
            reply(connection, id, "listening", ok: true)
        case .stop:
            break
        }
    }

    private static func words(_ state: PlaybackBoard.State) -> (String, String) {
        switch state {
        case .idle: return ("idle", "")
        case .connecting: return ("connecting", "")
        case .listening: return ("connecting", "listening")
        case .ready: return ("ready", "")
        case .unavailable(let reason): return ("unavailable", reason)
        }
    }

    // Report again once the callback has had time to lower the music, then when it's back.
    private func started(_ dip: PlaybackDip, _ peer: PlaybackPeer) {
        let length = Double(dip.attackMs + dip.holdMs + dip.releaseMs) / 1000
        lowering = (peer.name, peer.rule, now + length)
        queue.asyncAfter(deadline: .now() + .milliseconds(dip.attackMs + 40)) { [weak self] in self?.publish() }
        queue.asyncAfter(deadline: .now() + length + 0.1) { [weak self] in self?.publish() }
    }

    private func updateDemand() {
        var next = PlaybackDemand()
        // Without the socket, and so perhaps without the lease, ask the engine for nothing.
        if enabled && listener != nil {
            next.dips = apps.anyAllowed(.lowerSpotify)
            for connection in connections where !connection.streams.isEmpty && refusal(connection.peer, .soundLevels) == nil {
                next.levels.formUnion(connection.streams.values)
            }
        }
        heard = heard.filter { next.levels.contains($0.key) }
        if next.levels.isEmpty { meter?.cancel(); meter = nil }
        else if meter == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50), leeway: .milliseconds(5))
            timer.setEventHandler { [weak self] in self?.sendLevels() }
            meter = timer
            timer.resume()
        }
        guard next != demand else { return }
        demand = next
        serve(next)
    }

    // Three loudness figures, 20 times a second. That's all another app can learn from a tap.
    private func sendLevels() {
        var readings = [AudioSource: [Double]]()
        for source in demand.levels {
            if let reading = board.levels(source) { readings[source] = reading; heard[source] = now }
        }
        for connection in connections {
            for (id, source) in connection.streams {
                if let reading = readings[source] {
                    connection.quiet.remove(id)
                    func rounded(_ value: Double) -> Double { (min(1, value) * 10_000).rounded() / 10_000 }
                    send(["id": id, "event": "levels", "low": rounded(reading[0]), "mid": rounded(reading[1]),
                          "high": rounded(reading[2])], to: connection)
                } else if now - (heard[source] ?? 0) > 0.5, connection.quiet.insert(id).inserted {
                    let (state, reason) = Self.words(board.state(source))
                    var fields: [String: Any] = ["id": id, "event": "quiet", "state": state]
                    if !reason.isEmpty { fields["reason"] = reason }
                    send(fields, to: connection)
                }
            }
        }
    }

    private func reply(_ connection: Connection, _ id: String?, _ state: String, _ reason: String = "",
                       ok: Bool = false, includeControls: Bool = false) {
        var fields: [String: Any] = ["ok": ok, "state": state]
        if includeControls { fields["controls"] = PlaybackDip.controls }
        if let id { fields["id"] = id }
        if !reason.isEmpty { fields["reason"] = reason }
        send(fields, to: connection)
    }
    // An app that stops reading loses its connection. Nothing queues up for it.
    private func send(_ fields: [String: Any], to connection: Connection) {
        if connection.open && !write(fields, connection.fd) { close(connection) }
    }
    @discardableResult private func write(_ fields: [String: Any], _ fd: Int32) -> Bool {
        var fields = fields
        fields["v"] = PlaybackLink.version
        if fields["event"] == nil { fields["host"] = host }
        guard var line = try? JSONSerialization.data(withJSONObject: fields, options: .sortedKeys) else { return false }
        line.append(10)
        return line.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) } == line.count
    }

    // MARK: Status

    private func publish() {
        var next = Report()
        next.enabled = enabled
        next.apps = apps.rows
        next.dips = board.dips
        if let dip = lowering, now > dip.until { lowering = nil }
        if !fault.isEmpty { (next.state, next.reason) = ("unavailable", fault) }
        else if enabled {
            let reduction = board.reduction(.music)
            if let dip = lowering, reduction > 0 {
                next.state = "dipping"
                next.app = dip.app
                next.reductionDb = reduction
            } else if demand.dips {
                (next.state, next.reason) = Self.words(board.state(.music))
            } else {
                let choices = next.apps.compactMap { $0.access[.lowerSpotify] }
                next.state = "waiting"
                next.reason = choices.isEmpty ? "apps" : choices.contains(.waiting) ? "approval" : "denied"
            }
        }
        guard next != report else { return }
        report = next
        changed?(next)
    }
}

extension PlaybackService.Report {
    /// The same sentence in both apps' settings. `host` is the app keeping Spotify ready.
    public static func explanation(state: String, reason: String, reductionDb: Int, app: String, host: String) -> String {
        switch state {
        case "off": return "Other apps can’t change Spotify."
        case "waiting":
            switch reason {
            case "approval": return "An app is waiting for you to allow it."
            case "denied": return "You haven’t allowed any app to lower Spotify."
            default: return "No app has asked yet. Each one appears here when it does."
            }
        case "idle": return "Ready when Spotify plays."
        case "connecting":
            return reason == "listening" ?
                "Waiting to hear Spotify. If music is playing, check system audio access in Privacy & Security." :
                "Connecting to Spotify…"
        case "ready": return "Ready. Spotify plays through \(host) so a dip can start at once."
        case "dipping": return "\(app) is lowering Spotify by \(reductionDb) dB."
        default:
            switch reason {
            case "access": return "Check system audio access in Privacy & Security."
            case "route": return "Waiting for Spotify on this Mac’s current audio output."
            case "storage": return "Couldn’t save or start this. Reopen \(host) to try again."
            case "checking": return "Checking…"
            default: return "Spotify is playing directly. Turn this off and on to try again."
            }
        }
    }
}
