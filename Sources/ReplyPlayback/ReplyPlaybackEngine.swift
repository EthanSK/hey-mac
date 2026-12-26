// Audio lives in the Mac app. The lighting controller gets only short-lived scalar readings. — GPT-6.3 Astra
import AppKit
import AVFoundation
import CoreAudio
import CodexVoiceChangeDetector

public class ReplyPlaybackEngine {
    public init() {}
    public var deliver: (([String:Any])->Void)?
    let queue = DispatchQueue(label:"com.ethansk.LumaBeat.meters",qos:.userInitiated)
    var taps = [AudioSource:SourceTap]()
    var delays=[AudioSource:Int]()
    var duck=SpotifyDucking()
    private var duckRecovery=DuckRouteRecovery()
    var handoffs=SpotifyHandoffs()
    private var duckState="",duckReportAt=0.0
    var voiceAccess=true
    // A tap may now exist for audio alone. Don't accumulate old music or
    // replies to replay into a newly enabled light. — GPT-6.3 Astra
    func sampleChoices(_ key:AudioSource,_ tap:SourceTap) {
        let valid=tap.metering && (key != .replies || recheckingSince==nil)
        tap.bands.acceptSamples(valid && enabled.contains(key))
        tap.reply?.accept(valid && duck.enabled && !spotifyCheck)
    }
    var watchesReplies:Bool {enabled.contains(.replies) || duck.enabled}
    var boost=CodexBoost()
    private var lastBoostState="",boostReportAt=0.0
    private var ambiguousOutput=false
    var releasingUntil:Double?
    var outputKeys:Set<AudioSource> {
        var keys=Set(delays.keys)
        if boost.db>0 {keys.insert(.replies)}
        if duck.zeroDelay || demand.dips {keys.insert(.music)}
        return keys
    }
    // Other apps reach this engine through PlaybackService. AppPlayback decides
    // when they need a Spotify output, and PlaybackBoard carries each dip to
    // it. None of their choices change a reply dip or a light. — Claude Opus 5.6
    public let board=PlaybackBoard()
    private(set) var demand=PlaybackDemand()
    private var apps=AppPlayback()
    private var appFailures=Set<AudioSource>()
    private var playing=Set<AudioSource>()
    private var keepsSpotify:Bool {apps.keeps && !spotifyCheck}
    func demanded(_ key:AudioSource)->Bool {
        (key == .music && demand.dips) || demand.levels.contains(key)
    }
    private func onlyForApps(_ key:AudioSource)->Bool {
        key != .replies && !enabled.contains(key) && !(key == .music && duck.zeroDelay)
    }
    public func serve(_ next:PlaybackDemand) {
        queue.async { [self] in
            guard next != demand else{return}
            let before=demand
            demand=next
            if next.dips != before.dips {
                apps.want(next.dips,at:ProcessInfo.processInfo.systemUptime)
                appFailures.remove(.music)
                if !next.dips {taps[.music]?.output?.buffer.gain.endDips()}
            }
            for key in before.levels.symmetricDifference(next.levels) {
                appFailures.remove(key)
                taps[key]?.levels.acceptSamples(next.levels.contains(key))
            }
            for key in Array(taps.keys) where onlyForApps(key) && !demanded(key) && taps[key]?.output==nil {remove(key)}
            if outputKeys.isEmpty {starts.watch([])}
            nextScan=0
            scheduleSampling()
        }
    }
    // Hand Spotify back unless a call or the lights still use this output.
    private func finishRelease(_ now:Double) {
        guard apps.released(taps[.music]?.output?.buffer.gain,at:now),!duck.zeroDelay,delays[.music]==nil else{return}
        remove(.music);nextScan=0
    }
    private func reportDemand() {
        for key in demand.levels where key != .music || !demand.dips {
            board.set(key,taps[key] != nil ? .ready:appFailures.contains(key) || failures.contains(key) ? .unavailable("access"):
                      playing.contains(key) ? .connecting:.idle)
        }
        guard demand.dips else{return}
        let fault=apps.fault ?? (delays[.music]==nil ? nil:bypass[.music])
        if taps[.music]?.output != nil {board.set(.music,.ready)}
        else if let fault {board.set(.music,.unavailable(fault))}
        else if failures.contains(.music) || appFailures.contains(.music) {board.set(.music,.unavailable("access"))}
        else if !playing.contains(.music) {board.set(.music,.idle)}
        else {board.set(.music,apps.heard ? .connecting:.listening)}
    }
    // “Even if ... lighting mode isn't on.” Gain is independent of the
    // Hue session. Never restart Spotify or voice setup for a slider edit. — GPT-6.3 Astra
    func volume(_ config:[String:Any]){
        queue.async { [self] in
            let next=CodexBoost(enabled.contains(.replies) ? config:[:])
            guard next != boost else{return}
            if (next.db==0 || boost.db==0) && delays[.replies]==nil {
                bypass[.replies]=nil;failures.remove(.replies)
            }
            boost=next;lastBoostState="";nextScan=0
            let now=ProcessInfo.processInfo.systemUptime
            let call=enabled.contains(.replies) && now<callUntil && recheckingSince==nil
            let db=boost.gain(for:.replies,call:call)
            releasingUntil=nil
            if let buffer=taps[.replies]?.output?.buffer {
                buffer.gain.set(db)
                // Keep this existing output just long enough for the 45 ms
                // fade to unity. A new choice or lost route cancels it.
                if db==0 && buffer.milliseconds==0 {releasingUntil=now+0.055}
            }
            if releasingUntil==nil && !watchesReplies && !boost.always {remove(.replies)}
            if outputKeys.isEmpty {starts.watch([])}
            scheduleSampling()
        }
    }
    func updateWatching(_ wasWatching:Bool) {
        let watching=watchesReplies
        guard watching != wasWatching else{return}
        session=Voice.Session();readSessions=true
        nextVoice=0
        DispatchQueue.main.async { [self] in
            self.changes?.stop()
            self.changes=watching ? VoiceChanges { [weak self] boundary in self?.refreshVoice(boundary) } : nil
        }
    }
    // “Reduces the volume of Spotify while Codex is speaking.” Only the
    // output multiplier changes. Never write Spotify's or the Mac's level.
    public func ducking(_ config:[String:Any]){
        queue.async { [self] in
            let wasWatching=watchesReplies,wasEnabled=duck.enabled
            duck.watch(config,now:DispatchTime.now().uptimeNanoseconds)
            duckState=""
            if duck.enabled != wasEnabled {
                duckRecovery=DuckRouteRecovery()
                if duck.enabled && delays[.music]==nil {handoffs=SpotifyHandoffs()}
                updateWatching(wasWatching)
                if !watchesReplies {invalidate()}
                if delays[.music]==nil {bypass[.music]=nil}
                if let tap=taps[.replies] {tap.reply?.accept(duck.enabled && tap.metering && recheckingSince==nil && !spotifyCheck)}
                if !enabled.contains(.replies) {failures.remove(.replies)}
                if !enabled.contains(.music) {failures.remove(.music)}
                nextScan=0
            }
            if !duck.enabled {taps[.music]?.output?.buffer.gain.duck(by:0,until:0)}
            scheduleSampling()
        }
    }
    private func updateDucking(_ now:Double,call:Bool) {
        guard duck.enabled || duck.zeroDelay else{return}
        let stamp=DispatchTime.now().uptimeNanoseconds
        let reply=taps[.replies],spotify=taps[.music]?.output?.buffer
        let live=call && voiceAccess && !spotifyCheck && reply?.metering==true && !ambiguousOutput && !handoffs.blocked
        let end=duck.deadline(reply?.reply,call:live,now:stamp)
        let level=spotify?.gain.reduction ?? 0
        spotify?.gain.duck(by:duck.db,until:end)
        let eligible=call && voiceAccess && !ambiguousOutput && !handoffs.blocked && (reply==nil || duck.routeOK)
        let retaining = !call && voiceAccess && !ambiguousOutput && !handoffs.blocked && session.keepConnection(at:now)
        let relay=duck.relay(call:eligible,rechecking:retaining,probe:spotifyCheck,
                            delayed:delays[.music] != nil,reply:live,restoring:spotify?.gain.atUnity==false)
        if relay != duck.zeroDelay {
            duck.zeroDelay=relay
            // The positive-delay queue is already delivering the music.
            if delays[.music]==nil {
                if !relay && !keepsSpotify && (spotify != nil || !enabled.contains(.music)) {remove(.music)}
                nextScan=0
            }
        }
        if relay && eligible && live && taps[.music] != nil && spotify==nil && bypass[.music]==nil {
            remove(.music);nextScan=0
        }
        guard duck.enabled else{return}
        let state:String,reason:String
        if !voiceAccess {state="unavailable";reason="accessibility"}
        else if spotifyCheck {state="unavailable";reason="checking"}
        else if handoffs.blocked {state="unavailable";reason="unstable"}
        else if !call && level==0 {state="ready";reason=retaining ? "confirming":"call"}
        else if ambiguousOutput || failures.contains(.replies) {state="unavailable";reason=ambiguousOutput ? "owner":"access"}
        else if let fault=bypass[.music] {state="unavailable";reason=fault}
        else if failures.contains(.music) {state="unavailable";reason="access"}
        else if reply != nil && !duck.routeOK {state="unavailable";reason="route"}
        else if level>0 {state="ducking";reason=""}
        else {state="ready";reason=reply==nil || spotify != nil ? "reply":"spotify"}
        let key=state+reason+(call ? "1":"0")+(spotify == nil ? "0":"1")
        guard key != duckState || now>=duckReportAt else{return}
        duckReportAt=now+(state=="ducking" ? 0.10:0.5);duckState=key
        deliver?(["ducking":["revision":duck.revision,"state":state,"reason":reason,"reductionDb":level,"callConfirmed":call,
                             "handoffs":handoffs.attempts,"playingThroughApp":spotify != nil]])
    }
    private func reportVolume(_ now:Double,call:Bool){
        guard boost.db>0 else{return}
        let frames=taps[.replies]?.output?.buffer.progress.played ?? 0
        let state:String
        if !boost.always && !call {state="waiting"}
        else if ambiguousOutput || bypass[.replies] != nil || failures.contains(.replies) {state="unavailable"}
        else if frames>0 {state="active"}
        else {state="ready"}
        guard lastBoostState != state || (state=="active" && now>=boostReportAt) else{return}
        boostReportAt=now+1;lastBoostState=state
        deliver?(["volume":["db":boost.db,"always":boost.always,"state":state,"frames":frames,
                            "reason":state=="unavailable" ? (bypass[.replies] ?? (ambiguousOutput ? "owner":"access")):""]])
    }
    lazy var starts=PlaybackStarts(queue:queue){[weak self] in self?.nextScan=0}
    var bypass=[AudioSource:String]()
    var enabled = Set<AudioSource>()
    var failures = Set<AudioSource>()
    private var timer: DispatchSourceTimer?
    private var waitingForVoice=false

    var spotifyCheck = false
    var hasOtherInputs: Bool { false }
    func resetInputReference() {}
    func scanSongs(at now: Double) {}
    func publishReadings(at now: Double, call: Bool, continuing: Bool) {}
    var nextScan = 0.0, nextVoice = 0.0, callUntil = 0.0
    private var confirmation:Voice.Check?
    var continuity=ReplyContinuity()
    var continuedReads=0
    private var session=Voice.Session()
    private var readSessions=true
    @MainActor private var changes:VoiceChanges?
    private var checking = false, generation = 0
    // Local diagnostics for short gaps between replies. Never retain sound,
    // window titles, process IDs, device IDs or a timeline of calls.
    var replyOpenings=0
    var lastRemoval:String?
    var removedAt:Double?
    var reopenMS:Int?
    var recheckingSince:Double?
    var reverified=0
    var recheckMS:Int?
    var latestCheck:Voice.Evidence?
    var checkMS=0, retries=0, unreadable=0
    var began = [AudioSource:Double](), recent = [AudioSource:Double]()
    func scheduleSampling(){
        if enabled.isEmpty && !hasOtherInputs && !boost.always && releasingUntil==nil && !duck.enabled && !duck.zeroDelay &&
            demand.isEmpty && apps.releaseAt==nil {
            // With lighting off there is no next tick to clear “Checking”.
            // Found and fixed by GPT-6.3 Astra.
            reportVolume(ProcessInfo.processInfo.systemUptime,call:false)
            timer?.cancel();timer=nil;starts.watch([]);return
        }
        if timer==nil {
            let source = DispatchSource.makeTimerSource(queue:queue)
            waitingForVoice=false
            source.schedule(deadline:.now(),repeating:.milliseconds(20),leeway:.milliseconds(2))
            source.setEventHandler { [weak self] in self?.sample() }
            timer=source; source.resume()
        }
        if waitingForVoice {idleCadence(false)}
    }
    // Only the existing call reconciliation cadence is useful when there
    // is nothing to meter. Native events still wake us immediately.
    private func idleCadence(_ waiting:Bool){
        guard waitingForVoice != waiting,let timer else{return}
        waitingForVoice=waiting
        timer.schedule(deadline:waiting ? .now()+0.25:.now(),
                       repeating:.milliseconds(waiting ? 250:20),leeway:.milliseconds(2))
    }
    // A system or saved-session change only requests a new read. Keep the
    // same expiry, device and audio policy even when H Chat isn't running.
    private func refreshVoice(_ boundary:Bool) {
        queue.async { [weak self] in
            guard let self,self.watchesReplies else{return}
            if boundary {self.continuity=ReplyContinuity();self.readSessions=true}
            // One pending refresh survives a change during a slow native read.
            self.nextVoice=0
            self.checkVoice(ProcessInfo.processInfo.systemUptime)
        }
    }
    func hint(_ active:Bool) {
        queue.async { [self] in
            guard watchesReplies else{return}
            let now=ProcessInfo.processInfo.systemUptime
            if !active{
                continuity=ReplyContinuity()
                // H Chat sends false for both unknown and ended. Drop
                // incoming audio immediately. Keep the device only within
                // the original native deadline, never extend it on a hint.
                if let tap=taps[.replies],tap.output==nil,now<callUntil{
                    generation+=1
                    recheckingSince=now
                    sampleChoices(.replies,tap)
                }else{invalidate()}
            }
            nextVoice=0;checkVoice(now)
        }
    }
    /// Release the private taps on their serial queue before another host can acquire ownership.
    public func yieldPlayback(_ released: @escaping () -> Void) {
        queue.async { [self] in
            let wasWatching = watchesReplies
            duck = SpotifyDucking()
            demand = PlaybackDemand()
            apps.yield()
            updateWatching(wasWatching)
            invalidate()
            starts.watch([])
            timer?.cancel()
            timer = nil
            let gain = taps[.music]?.output?.buffer.gain
            gain?.duck(by: 0, until: 0)
            gain?.endDips()
            func finish() {
                for key in Array(taps.keys) { remove(key) }
                board.reset()
                released()
            }
            // Let the renderer finish its normal recovery before releasing the
            // exclusive lease. A stalled device must still yield after one fade.
            if gain?.atUnity == false {
                queue.asyncAfter(deadline: .now() + PlaybackGain.recoverySeconds + 0.04) { finish() }
            } else { finish() }
        }
    }

    public func routeChanged(){
        queue.async{[self] in
            continuity=ReplyContinuity()
            resetInputReference()
            if duck.enabled {
                duck.routeOK=false
                _=duck.deadline(nil,call:false,now:DispatchTime.now().uptimeNanoseconds)
                invalidate();nextVoice=0
                // A route failure can release the zero-delay relay before
                // the output notification arrives. It then isn't in outputKeys.
                // Found and fixed by GPT-6.3 Astra.
                duckRecovery=DuckRouteRecovery()
                bypass[.music]=nil;failures.remove(.music);failures.remove(.replies)
            }
            apps.newRoute();appFailures=[]
            for key in outputKeys {
                remove(key,"speaker changed");bypass[key]=nil;failures.remove(key)
            }
            duck.zeroDelay=false
            nextScan=0
        }
    }
    // Only the optional Spotify dip may recover from a transient mismatch.
    // Keep delay, access, format and stream failures on direct playback.
    // Never open a new relay on a stale call or an old Codex helper. — GPT-6.3 Astra
    private func recoverDuckRoute(_ owners:[AudioOwner],call:Bool,now:Double) {
        guard bypass[.music]=="route",delays[.music]==nil,!duckRecovery.attempted,
              duck.canStartRelay(call:call,probe:spotifyCheck),
              let reply=taps[.replies],reply.metering,
              confirmation?.permitsOpening(for:AudioSource.replies.app?.processIdentifier,at:now)==true
        else{return}
        let live=AudioSource.replies.owners().filter(\.running)
        let route=live==reply.owners ? DuckRouteRecovery.Route.current(music:owners,reply:live):nil
        // Discovery can run past the call deadline. Keep Spotify direct
        // until a fresh check rather than spending the retry on old proof. — GPT-6.3 Astra
        guard ProcessInfo.processInfo.systemUptime<callUntil else{return}
        if duckRecovery.ready(route,now:now) {
            bypass[.music]=nil
            if taps[.music]?.output==nil {remove(.music)}
        }
    }
    // A failed delay stays passive until a deliberate retry or a new route.
    // Do not keep muting a player that just lost its output. — GPT-6.3 Astra
    private func restoreDirect(_ key:AudioSource,_ reason:String) {
        if key == .music {apps.fail(reason)}
        // An output kept only for other apps has no delay or call to bypass.
        // Setting it here would also block the next reply dip.
        if key != .music || delays[key] != nil || duck.zeroDelay {bypass[key]=reason}
        remove(key,"delay bypassed")
        nextScan=0
    }
    // The callback for an async check waits behind discovery on this queue.
    // Long Bluetooth startup used to discard its own call and immediately
    // tear down Spotify. A fresh native read here never runs on an audio
    // callback. Invalidate the *older* queued result, even on failure. — GPT-6.3 Astra
    private func currentCall()->Bool {
        guard watchesReplies,recheckingSince==nil,let proof=confirmation else{return false}
        let clock={ProcessInfo.processInfo.systemUptime}
        guard let fresh=proof.revalidated(for:AudioSource.replies.app?.processIdentifier,clock:clock,read:Voice.check) else{
            generation+=1;nextVoice=0;confirmation=nil;callUntil=0
            return false
        }
        if fresh.at != proof.at {
            generation+=1;confirmation=fresh;latestCheck=fresh.evidence
            callUntil=fresh.validUntil(clock());nextVoice=0
        }
        return callUntil>clock()
    }
    private func open(_ key:AudioSource,_ owners:[AudioOwner],probe:Bool,call:Bool)throws -> SourceTap? {
        let gain=boost.gain(for:key,call:call)
        let ms=key == .replies && !call ? 0:delays[key] ?? 0
        // A ready output already covers a call. If it fails, a reply dip still
        // gets its own attempt below, with its own limit and call proof.
        if key == .music && ms==0 && !probe && apps.begin(at:ProcessInfo.processInfo.systemUptime) {
            do {return try SourceTap(key,owners,ducking:true)}
            catch SourceTap.CaptureError.changed {throw SourceTap.CaptureError.changed}
            catch DelayOutput.Fault.route {apps.fail("route")}
            catch DelayOutput.Fault.format {apps.fail("format")}
            catch {apps.fail("start")}
        }
        let ducks=key == .music && duck.canStartRelay(call:call,probe:probe)
        if key == .music && (ms>0 || ducks) && bypass[key]==nil {
            // Count setup too, including attempts abandoned before mute.
            // Do not open yet another temporary output just to reject it.
            if !handoffs.begin(at:ProcessInfo.processInfo.systemUptime) {bypass[key]="unstable"}
        }
        func beforeStart() throws {
            if ducks && ms==0 {
                guard let reply=taps[.replies],reply.metering,
                      reply.owners==AudioSource.replies.owners().filter(\.running),
                      DelayOutput.routed(reply.owners,to:audioNumber(AudioObjectID(kAudioObjectSystemObject),kAudioHardwarePropertyDefaultOutputDevice)),
                      currentCall() else{throw SourceTap.CaptureError.changed}
            }
            if key == .replies && call && !currentCall() {throw SourceTap.CaptureError.changed}
        }
        if (ms>0 || gain>0 || ducks) && bypass[key]==nil {
            do {return try SourceTap(key,owners,delayMs:ms,boostDb:gain,metering:key != .replies || call,ducking:ducks,beforeStart:beforeStart)}
            catch SourceTap.CaptureError.changed {throw SourceTap.CaptureError.changed}
            catch DelayOutput.Fault.route {bypass[key]="route"}
            catch DelayOutput.Fault.format {bypass[key]="format"}
            catch {bypass[key]="start"}
        }
        // Listen to Spotify without muting it until one sound proves that audio
        // access works. A missing permission must never silence the music.
        let needsSound=key == .music && keepsSpotify && !apps.heard
        guard key == .replies ? call:enabled.contains(key) || demand.levels.contains(key) || needsSound else{return nil}
        return try SourceTap(key,owners,spotifyCheck:probe,beforeStart:key == .replies ? beforeStart:{})
    }
    func invalidate() {
        generation+=1;callUntil=0;confirmation=nil
        endMeter(enabled.contains(.replies) ? "call ended":"disabled")
    }
    private func endMeter(_ reason:String) {
        guard boost.always,let tap=taps[.replies],tap.output?.buffer.milliseconds==0 else{
            remove(.replies,reason);return
        }
        if tap.metering {tap.meter(false);tap.reply?.accept(false);recent[.replies]=nil}
        continuity=ReplyContinuity();recheckingSince=nil
    }
    func remove(_ key:AudioSource,_ reason:String="disabled") {
        if key == .replies{
            continuity=ReplyContinuity()
            recheckingSince=nil
            releasingUntil=nil
            if taps[key] != nil {
                lastRemoval=reason;removedAt=ProcessInfo.processInfo.systemUptime;reopenMS=nil
            }
        }
        board.detach(key)
        taps.removeValue(forKey:key)?.close(); recent[key]=nil;began[key]=nil
    }
    // Only a tap opened from a live control can establish continuity.
    // An interrupted session, route change or negative hint replaces the
    // guard, so a late background read cannot affect its successor. — GPT-6.3 Astra
    private func continuing(_ now:Double)->Bool {
        guard recheckingSince==nil,delays[.replies]==nil,let tap=taps[.replies],tap.output==nil,
              !spotifyCheck,tap.owners.count==1,let proof=confirmation,let pid=proof.pid else{return false}
        let current=continuity,owner=tap.owners[0]
        let pending=checking || latestCheck == .unreadable
        if let request=current.request(now:now,proof:proof,pending:pending) {
            DispatchQueue.global(qos:.utility).async { [weak self] in
                let signal=ReplyContinuity.Identity.read(process:pid,owner:owner)
                self?.queue.async {
                    current.finish(request,signal:signal,started:now,now:ProcessInfo.processInfo.systemUptime)
                }
            }
        }
        return pending && current.covers(proof,owner:owner,at:now)
    }
    private func checkVoice(_ now:Double) {
        if watchesReplies, now >= nextVoice, !checking {
            // Events always request an immediate read. While connected,
            // reconcile at the same cadence as owner discovery.
            checking=true;nextVoice=now+(duck.enabled && session.active ? Self.scanPeriod:0.25)
            let id=generation
            let boundary=readSessions,previous=latestCheck
            readSessions=false
            DispatchQueue.global(qos:.utility).async { [self] in
                let proof=Voice.check()
                let access=proof.evidence != .unavailable || AXIsProcessTrusted()
                // Session/workspace events and actual control transitions
                // reconcile missed starts or ends. No database poll per frame.
                let ledger=boundary || previous != proof.evidence ? proof.sessions():nil
                queue.async { [self] in
                    checking=false
                    guard id==generation else {readSessions=true;nextVoice=0;return}
                    let checked=ProcessInfo.processInfo.systemUptime
                    DispatchQueue.main.async { [weak self] in self?.changes?.observe(proof) }
                    let ended=session.observe(proof,access:access,ledger:ledger)
                    if session.readAgain {nextVoice=0}
                    if session.active || session.readAgain {idleCadence(false)}
                    if ended {endMeter("call ended")}
                    latestCheck=proof.evidence;voiceAccess=access
                    checkMS=Int((proof.at-now)*1000)
                    retries+=proof.retries
                    if !ended && access && (proof.evidence == .unreadable || session.readAgain || (session.active && proof.evidence == .absent)) {
                        if proof.evidence == .unreadable {unreadable+=1}
                        if proof.evidence == .unreadable,let pid=proof.pid,pid==confirmation?.pid,continuing(checked) {
                            continuedReads+=1
                            nextVoice=checked+0.04
                            return
                        }
                        // Drop audio now. A recheck can reuse this exact device
                        // only before the original confirmation expires.
                        if let tap=taps[.replies],tap.output==nil,checked<callUntil {
                            if recheckingSince == nil{
                                recheckingSince=checked
                                sampleChoices(.replies,tap)
                            }
                            nextVoice=checked+0.04
                            return
                        }
                    }
                    // A saved start, unknown read or a former process can never open audio.
                    let expiry=session.active ? proof.validUntil(checked):0
                    if let last=confirmation?.pid,let current=proof.pid,last != current {
                        remove(.replies,"output changed")
                    }
                    if continuity.blocked || confirmation?.pid != proof.pid {continuity=ReplyContinuity()}
                    confirmation=expiry>0 ? proof:nil
                    let ok=expiry>0
                    if let since=recheckingSince,ok,let tap=taps[.replies]{
                        if checked<callUntil && tap.owners==AudioSource.replies.owners().filter(\.running){
                            reverified+=1;recheckMS=Int((checked-since)*1000)
                            recheckingSince=nil
                            sampleChoices(.replies,tap)
                        }else{remove(.replies,"output changed")}
                    }
                    callUntil=expiry
                    if !ok { endMeter(proof.evidence == .unreadable ? "call unreadable":"call unconfirmed") }
                    else if taps[.replies] == nil { nextScan=0 }
                }
            }
        }
    }
    private static let scanPeriod=0.45
    private func sample() {
        var now = ProcessInfo.processInfo.systemUptime
        if duck.enabled && recheckingSince==nil && now>=callUntil && confirmation != nil &&
            latestCheck?.live==true {_=currentCall();now=ProcessInfo.processInfo.systemUptime}
        checkVoice(now)
        let ongoing=continuing(now)
        if now>=callUntil && !ongoing && taps[.replies]?.metering==true {endMeter("confirmation expired")}
        var call=watchesReplies && (now<callUntil || ongoing) && recheckingSince==nil
        if let tap=taps[.replies] {
            let delay=call ? delays[.replies] ?? 0:0
            let replace=(boost.gain(for:.replies,call:call)>0 || delay>0) && bypass[.replies]==nil
            if replace && releasingUntil != nil {
                releasingUntil=nil
                tap.output?.buffer.gain.set(boost.gain(for:.replies,call:call))
            }
            if !replace && now<(releasingUntil ?? 0) {
                // No new tap may be opened by this fade.
            }else if (tap.output != nil) != replace || (replace && tap.output?.buffer.milliseconds != delay) {
                remove(.replies,"playback changed");nextScan=0
            }else if call && !tap.metering {
                // A playback-only tap may predate this Voice session. Recheck
                // the exact helper before the first lighting sample.
                guard confirmation?.permitsOpening(for:AudioSource.replies.app?.processIdentifier,at:now)==true,
                      tap.owners==AudioSource.replies.owners().filter(\.running) else{
                    invalidate();nextScan=0;nextVoice=0;return
                }
                tap.meter(true);sampleChoices(.replies,tap);began[.replies]=now
            }
        }
        for key in outputKeys {
            if let route=taps[key]?.output,!route.healthy(now) {restoreDirect(key,"stream")}
        }
        finishRelease(now)
        if !apps.heard && taps.values.contains(where:\.heard) {apps.sound()}
        // Replace the listening tap once, now that audio access is proven.
        if keepsSpotify && apps.heard && delays[.music]==nil,let tap=taps[.music],tap.output==nil {
            remove(.music);nextScan=0
        }
        if now>=nextScan {
            nextScan=now+Self.scanPeriod
            var watch=Set<AudioObjectID>()
            var sources=enabled
            if duck.enabled && !handoffs.blocked {sources.insert(.replies)}
            if duck.zeroDelay || demand.dips {sources.insert(.music)}
            if boost.always {sources.insert(.replies)}
            sources.formUnion(demand.levels)
            playing.formIntersection(sources)
            var snapshot:AudioSource.Inventory?
            for key in sources where key != .replies || call || boost.always {
                let check=spotifyCheck && key == .music
                if snapshot==nil {snapshot=AudioSource.Inventory()}
                let candidates=key.owners(in:snapshot)
                let owners=candidates.filter{check || $0.running}
                if owners.isEmpty {playing.remove(key);appFailures.remove(key)} else {playing.insert(key)}
                if key == .music {
                    recoverDuckRoute(owners,call:call,now:now)
                    if delays[.music]==nil {apps.settle(DuckRouteRecovery.Route.current(music:owners),at:now)}
                    apps.playing(!owners.isEmpty,at:now)
                }
                if key == .replies {ambiguousOutput=owners.count>1}
                if (outputKeys.contains(key) || (key == .replies && duck.enabled)) && bypass[key]==nil {
                    watch.insert(AudioObjectID(kAudioObjectSystemObject))
                    watch.formUnion(candidates.map(\.id))
                }
                if let old=taps[key],owners != old.owners { remove(key,owners.isEmpty ? "output idle":"output changed") }
                if let route=taps[key]?.output,!route.stillMatches(owners) {
                    restoreDirect(key,"route")
                }
                if taps[key]==nil, !owners.isEmpty, (key != .replies || owners.count==1), !failures.contains(key),
                   !(onlyForApps(key) && appFailures.contains(key)) {
                    do {
                        if key == .replies,call,!currentCall() {
                            invalidate();nextVoice=0;continue
                        }
                        guard let tap=try open(key,owners,probe:check,call:call) else{continue}
                        sampleChoices(key,tap)
                        tap.levels.acceptSamples(demand.levels.contains(key))
                        taps[key]=tap;began[key]=ProcessInfo.processInfo.systemUptime
                        board.attach(key,output:tap.output?.buffer,levels:tap.levels)
                        if key == .replies && call {
                            replyOpenings+=1
                            if let removedAt {reopenMS=Int(1000*(ProcessInfo.processInfo.systemUptime-removedAt))}
                        }
                    }
                    catch SourceTap.CaptureError.changed { continue } // A player may pause or switch helpers during discovery.
                    catch { if onlyForApps(key) {appFailures.insert(key)} else {failures.insert(key)} }
                }
            }
            if duck.enabled,let reply=taps[.replies] {
                let device=audioNumber(AudioObjectID(kAudioObjectSystemObject),kAudioHardwarePropertyDefaultOutputDevice)
                duck.routeOK=DelayOutput.routed(reply.owners,to:device)
            }else{duck.routeOK=false}
            starts.watch(watch)
            scanSongs(at: now)
        }
        // A stale tick cannot drive either gain or lighting. Do not treat a
        // slow setup as a hangup if the same live call can be proved now.
        let started=now
        now=ProcessInfo.processInfo.systemUptime
        if call && now>=callUntil && !(ongoing && now-started<0.08) {
            call=currentCall()
            now=ProcessInfo.processInfo.systemUptime
            if !call {endMeter("confirmation expired")}
        }
        updateDucking(now,call:call)
        reportVolume(now,call:call)
        reportDemand()
        if enabled.isEmpty && !hasOtherInputs {
            // A ready output needs only the health check. Dips run in its callback.
            idleCadence((duck.enabled || !demand.isEmpty) && !call && !duck.zeroDelay && !boost.always && apps.releaseAt==nil &&
                        taps.keys.allSatisfy(demanded))
            if !boost.always && !duck.enabled && demand.isEmpty && apps.releaseAt==nil {scheduleSampling()}
            return
        }
        publishReadings(at: now, call: call, continuing: ongoing)
    }
}
