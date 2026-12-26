// "Lower Spotify while Codex speaks." Both hosts use ReplyPlaybackEngine and
// timing.json. Only the host holding the lease may drive the output or save it.
import AppKit
import CoreAudio
import ReplyPlayback

protocol ReplyPlaybackRendering: AnyObject {
    var deliver: (([String: Any]) -> Void)? { get set }
    var board: PlaybackBoard { get }
    func serve(_ demand: PlaybackDemand)
    func ducking(_ config: [String: Any])
    func routeChanged()
    func yieldPlayback(_ released: @escaping () -> Void)
}
extension ReplyPlaybackEngine: ReplyPlaybackRendering {}

@MainActor final class StandaloneReplyPlayback {
    let directory: URL
    var changed: (() -> Void)?
    var preparePlayback: (() async -> Bool)?
    private var preparation: Task<Void, Never>?
    private var prepared = false
    var settings = ReplyPlaybackChoice.initial
    private(set) var state = "off"
    private(set) var reason = ""
    private(set) var reduction = 0.0
    // Replies and other apps share one engine. Either can need it without the other.
    private(set) var apps = PlaybackService.Report()
    private var replies = false
    private var service: PlaybackService?
    private var lease: PlaybackHost?
    private var engine: ReplyPlaybackRendering?
    private var generation = 0
    private var lastReport: TimeInterval?
    private var running = false
    private var yielding = false
    private var listeners = [NSObjectProtocol]()
    private var retry: Task<Void, Never>?
    private var routeListener: AudioObjectPropertyListenerBlock?
    private var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                     mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
    private var output: UInt32 = 0
    private let hardware = AudioObjectID(kAudioObjectSystemObject)
    private let companionRunning: () -> Bool
    private let incompatible: () -> Bool
    private let makeEngine: () -> ReplyPlaybackRendering
    private let watchWorkspace: Bool

    init(directory: URL = PlaybackHost.directory, watchWorkspace: Bool = true,
         makeEngine: @escaping () -> ReplyPlaybackRendering = { ReplyPlaybackEngine() },
         companionRunning: @escaping () -> Bool = {
             NSRunningApplication.runningApplications(withBundleIdentifier: LumaBeatBridge.identifier).contains { !$0.isTerminated }
         }, incompatible: @escaping () -> Bool = {
             let registered = NSWorkspace.shared.urlForApplication(withBundleIdentifier: LumaBeatBridge.identifier)
             let urls = Set(LumaBeatBridge.supportedBundles + [registered].compactMap { $0 })
             return urls.contains { url in
                 let info = url.appendingPathComponent("Contents/Info.plist")
                 guard FileManager.default.fileExists(atPath: url.path) else { return false }
                 guard let data = try? Data(contentsOf: info),
                       let fields = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return true }
                 return fields["CFBundleIdentifier"] as? String == LumaBeatBridge.identifier &&
                        fields["ReplyPlaybackHostProtocol"] as? Int != 1
             }
         }) {
        self.directory = directory
        self.watchWorkspace = watchWorkspace
        self.makeEngine = makeEngine
        self.companionRunning = companionRunning
        self.incompatible = incompatible
    }

    func start() {
        if !running {
            running = true
            if watchWorkspace {
                let center = NSWorkspace.shared.notificationCenter
                for event in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
                    listeners.append(center.addObserver(forName: event, object: nil, queue: .main) { [weak self] note in
                        guard (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == LumaBeatBridge.identifier else { return }
                        Task { @MainActor in
                            self?.refresh()
                            // Launch Services can still list the outgoing PID at the first notification.
                            try? await Task.sleep(for: .milliseconds(500))
                            self?.refresh()
                        }
                    })
                }
            }
        }
        refresh()
    }

    func stop() {
        running = false
        retry?.cancel()
        retry = nil
        for listener in listeners { NSWorkspace.shared.notificationCenter.removeObserver(listener) }
        listeners.removeAll()
        release()
    }

    private func release() {
        preparation?.cancel()
        preparation = nil
        prepared = false
        replies = false
        guard let engine, let held = lease else { return }
        generation += 1
        // Close the socket while the lease is still held. After that, its path belongs to the next host.
        service?.stop()
        service = nil
        if apps != .init() {
            apps = .init()
            changed?()
        }
        self.engine = nil
        lease = nil
        yielding = true
        if let listener = routeListener {
            AudioObjectRemovePropertyListenerBlock(hardware, &address, .main, listener)
            routeListener = nil
        }
        engine.yieldPlayback { [weak self] in
            withExtendedLifetime(held) {}
            Task { @MainActor in
                self?.yielding = false
                self?.refresh()
            }
        }
    }

    private func show(_ state: String, _ reason: String = "", _ db: Double = 0) {
        guard self.state != state || self.reason != reason || reduction != db else { return }
        self.state = state
        self.reason = reason
        reduction = db
        changed?()
    }

    private func observeRoute(_ engine: ReplyPlaybackRendering) {
        func device(_ hardware: AudioObjectID) -> UInt32 {
            var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                     mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
            var id: UInt32 = 0
            var size = UInt32(MemoryLayout.size(ofValue: id))
            _ = AudioObjectGetPropertyData(hardware, &address, 0, nil, &size, &id)
            return id
        }
        output = device(hardware)
        let listener: AudioObjectPropertyListenerBlock = { [weak self, weak engine] _,_ in
            guard let self, let engine else { return }
            let id = device(self.hardware)
            if id != self.output { self.output = id; engine.routeChanged() }
        }
        if AudioObjectAddPropertyListenerBlock(hardware, &address, .main, listener) == noErr { routeListener = listener }
    }

    func refresh() {
        guard running else { return }
        if companionRunning() {
            release()
            show("companion")
            return
        }
        if yielding { show("waiting", "handoff"); return }
        do {
            let saved = try PlaybackHost.read(at: directory)
            if settings != saved { settings = saved; changed?() }
            if incompatible() {
                release()
                show("unavailable", "older")
                return
            }
            if !saved.enabled {
                preparation?.cancel()
                preparation = nil
                prepared = false
                show("off")
            }
            guard saved.enabled || saved.apps else { release(); return }
            var wanted = saved.enabled && prepare()
            if engine == nil {
                guard wanted || saved.apps, try open() else { return }
                wanted = wanted && settings.enabled
            }
            service?.allow(settings.apps)
            guard wanted != replies else {
                if replies, let lastReport, ProcessInfo.processInfo.systemUptime - lastReport > 1.6 { show("unavailable", "checking") }
                return
            }
            replies = wanted
            if replies {
                lastReport = ProcessInfo.processInfo.systemUptime
                show("waiting", "checking")
            }
            apply()
        } catch PlaybackHost.Fault.busy {
            show("waiting", "handoff")
            if retry == nil {
                retry = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, !Task.isCancelled else { return }
                    self.retry = nil
                    self.refresh()
                }
            }
        } catch { release(); show("unavailable", "storage") }
    }

    // Only reply lowering waits for the older volume limit. Other apps never use that limit.
    private func prepare() -> Bool {
        guard let preparePlayback, !prepared else { return true }
        guard preparation == nil else { return false }
        show("waiting", "preparing")
        preparation = Task { @MainActor [weak self] in
            let ready = await preparePlayback()
            guard let self, !Task.isCancelled else { return }
            self.preparation = nil
            guard ready else { self.show("unavailable", "limit"); return }
            self.prepared = true
            self.refresh()
        }
        return false
    }

    private func open() throws -> Bool {
        let held = try PlaybackHost(directory: directory)
        guard !companionRunning() else { show("companion"); return false }
        settings = try PlaybackHost.read(at: directory)
        guard settings.enabled || settings.apps else { show("off"); return false }
        let engine = makeEngine()
        self.engine = engine
        lease = held
        generation += 1
        let revision = generation
        engine.deliver = { [weak self] frame in
            guard let report = frame["ducking"] as? [String: Any], let state = report["state"] as? String else { return }
            Task { @MainActor in
                guard let self, self.generation == revision, self.engine != nil, self.replies else { return }
                self.lastReport = ProcessInfo.processInfo.systemUptime
                self.show(state, report["reason"] as? String ?? "", (report["reductionDb"] as? NSNumber)?.doubleValue ?? 0)
            }
        }
        let service = PlaybackService(holding: held, host: "Hey Mac", board: engine.board) { [weak engine] in engine?.serve($0) }
        service.observe { [weak self] report in
            Task { @MainActor in
                guard let self, self.generation == revision, self.service != nil, self.apps != report else { return }
                self.apps = report
                self.changed?()
            }
        }
        // Replies don't need the socket, so a failure here only affects other apps.
        service.start()
        self.service = service
        if watchWorkspace { observeRoute(engine) }
        return true
    }

    func choose(_ app: PlaybackApp, _ permission: PlaybackPermission, _ allowed: Bool) {
        service?.choose(app.id, permission, allowed)
    }
    func forget(_ app: PlaybackApp) { service?.forget(app.id) }

    private func apply() {
        engine?.ducking(["revision": generation, "spotifyDucking": settings.enabled && replies, "spotifyDuckingDb": settings.amount])
    }

    func save(enabled: Bool? = nil, amount: Int? = nil, apps: Bool? = nil) throws {
        guard running, !yielding, !companionRunning(), !incompatible() else { throw PlaybackHost.Fault.busy }
        // Retain the lock only through this write if there is no active renderer.
        do {
            let held = try lease ?? PlaybackHost(directory: directory)
            guard !companionRunning() else { throw PlaybackHost.Fault.busy }
            settings = try held.save(enabled: enabled, amount: amount, apps: apps)
        }
        if replies && settings.enabled { apply() }
        changed?()
        refresh()
    }
}
