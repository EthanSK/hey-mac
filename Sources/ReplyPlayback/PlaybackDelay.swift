// “Just with the delay.” One private, in-memory stereo queue per app.
// The tap writes unchanged samples. Boost and Spotify ducking run only at output. Neither
// callback waits for the other, Hue, or the meter. — GPT-6.3 Astra
import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

// Wake the existing discovery pass on a new helper or a play/pause edge.
// No playback changes on a notification alone. Recheck ownership and route
// first. The ordinary periodic scan still covers missed notifications. — GPT-6.3 Astra
final class PlaybackStarts {
    private let queue:DispatchQueue
    private let changed:AudioObjectPropertyListenerBlock
    private var listening=Set<AudioObjectID>()
    init(queue:DispatchQueue,wake:@escaping ()->Void) {
        self.queue=queue
        changed={_,_ in wake()}
    }
    func watch(_ ids:Set<AudioObjectID>) {
        for id in listening.symmetricDifference(ids) {
            // IsRunningOutput reads correctly but missed both notifications in
            // the silent device check. IsRunning wakes the full output check.
            let selector=id==kAudioObjectSystemObject ? kAudioHardwarePropertyProcessObjectList:kAudioProcessPropertyIsRunning
            var address=AudioObjectPropertyAddress(mSelector:selector,mScope:kAudioObjectPropertyScopeGlobal,mElement:0)
            if ids.contains(id) {
                if AudioObjectAddPropertyListenerBlock(id,&address,queue,changed)==noErr {listening.insert(id)}
            } else {
                AudioObjectRemovePropertyListenerBlock(id,&address,queue,changed)
                listening.remove(id)
            }
        }
    }
    deinit {watch([])}
}

// “Same volume” means delaying the actual stereo pair. On the Scarlett,
// Core Audio's eight-channel stereo mixdown attenuated it by 12 dB. Never
// compensate with gain, which would clip on another output. — GPT-6.3 Astra
struct StereoPair:Equatable,Sendable {
    let count:Int,left:Int,right:Int
    static let stereo=try! StereoPair(2,[1,2])
    init(_ count:Int,_ preferred:[UInt32])throws {
        guard count>=2,preferred.count==2,preferred[0] != preferred[1],
              preferred.allSatisfy({$0>0 && $0<=count}) else{throw DelayOutput.Fault.format}
        self.count=count;left=Int(preferred[0])-1;right=Int(preferred[1])-1
    }
    // The view never escapes the audio callback. Validate both planes before
    // advancing pointers, even if the device changed between callbacks.
    func view(_ input:UnsafePointer<AudioBufferList>)->(l:UnsafePointer<Float>,r:UnsafePointer<Float>,stride:Int,n:Int)? {
        let list=UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating:input))
        guard list.count==1 || list.count==count else{return nil}
        let interleaved=list.count==1, stride=interleaved ? count:1
        let a=list[interleaved ? 0:left],b=list[interleaved ? 0:right]
        let bytes=Int(a.mDataByteSize)
        guard a.mNumberChannels==stride,b.mNumberChannels==stride,bytes>0,b.mDataByteSize==bytes,
              bytes%(4*stride)==0,let l=a.mData,let r=b.mData else{return nil}
        return (UnsafePointer(l.assumingMemoryBound(to:Float.self))+(interleaved ? left:0),
                UnsafePointer(r.assumingMemoryBound(to:Float.self))+(interleaved ? right:0),stride,bytes/(4*stride))
    }
}

// Pin capture and playback to the same device, stream and selected channels.
// An ambiguous route falls back to direct playback before muting Spotify. — GPT-6.3 Astra
struct PlaybackStream:Equatable {
    let device:AudioObjectID,uid:String,stream:AudioObjectID,pair:StereoPair
    static func current()throws->Self {
        let id=audioNumber(AudioObjectID(kAudioObjectSystemObject),kAudioHardwarePropertyDefaultOutputDevice)
        let streams=audioIDs(id,kAudioDevicePropertyStreams,scope:kAudioObjectPropertyScopeOutput)
        guard streams.count==1,let stream=streams.first,audioNumber(stream,kAudioStreamPropertyStartingChannel)==1 else{throw DelayOutput.Fault.route}
        let hw=AudioHardwareDevice(id:id)
        var format=AudioStreamBasicDescription(),size=UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var addr=AudioObjectPropertyAddress(mSelector:kAudioStreamPropertyVirtualFormat,mScope:kAudioObjectPropertyScopeGlobal,mElement:0)
        guard AudioObjectGetPropertyData(stream,&addr,0,nil,&size,&format)==noErr else{throw DelayOutput.Fault.format}
        let channels=Int(format.mChannelsPerFrame)
        let preferred=try channels==2 ? [UInt32(1),2]:hw.preferredOutputChannelsForStereo
        return try Self(device:id,uid:hw.uid,stream:stream,pair:StereoPair(channels,preferred))
    }
    func tap(_ processes:[AudioObjectID])->CATapDescription {
        CATapDescription(processes:processes,deviceUID:uid,stream:0)
    }
}

// “Always” applies only to Codex playback. Authorising it never supplies
// call proof to the light meter, microphone or echo filter. — GPT-6.3 Astra
struct CodexBoost:Equatable {
    let db:Int
    let always:Bool
    init(_ values:[String:Any]=[:]) {
        db=max(0,values["codexBoostDb"] as? Int ?? 0)
        always=db>0 && values["codexBoostAlways"] as? Bool==true
    }
    func gain(for source:AudioSource,call:Bool)->Int {
        source == .replies && (always || call) ? db:0
    }
}

// Ethan's “while Codex is speaking” means audio at playback time, not
// call presence or audio waiting in the Codex delay. One callback writes
// this summary per tap. Never mix the channels (anti-phase speech) or store
// speech. — GPT-6.3 Astra
//
// “Maybe we just ignore like tiny little blips ... so little blips don't cause
// that dip in volume, which lasts for so long.” ChatGPT's own mute and unmute
// tones are audible for 20-40 ms, but 10 ms was enough to hold Spotify down for
// 1.2 s. Now only about 100 ms of sound counts as speech. Each quiet window takes
// back half of what a loud one adds, so the gaps inside a word survive while
// well-spaced tones fade out. The check never delays or changes the reply.
// “I don't want to like cut off actual voice.” — Claude Opus 5.6
final class ReplyActivity: @unchecked Sendable {
    // Leave room for “natural speaking gaps” between clauses. Each audible
    // block moves the same deadline, so no earlier phrase can restore Spotify
    // over a later one. This holds the gain, never the audio. — GPT-6.3 Astra
    static let quietHoldNS:UInt64 = 1_200_000_000
    // Over twice the longest tone measured. At 120 ms a generated “up” was missed,
    // and every reply starts under full-volume music for this long.
    static let speechNS:UInt64 = 100_000_000
    // A sound that starts just inside the hold may be the next phrase. Wait for
    // it to prove itself instead of fading up and straight back down. However
    // many blips arrive, they can only add this once. — Claude Opus 5.6
    static let undecidedNS:UInt64 = 200_000_000
    private let window:Int,windowNS:UInt64=5_000_000
    private let frameNS:Double
    private let enough:Int
    // Audio callback only.
    private var sum:Float=0,framesLeft:Int
    private var evidence=0,measured=0,expected:UInt64=0
    // Even while listening, odd while not. Only the control queue writes this and
    // only the callback writes the rest, so a callback already running when
    // listening stops can't leave its sound behind for the next session.
    private let session=Atomic<Int>(0)
    private let last=Atomic<UInt64>(0)
    private let spokeIn=Atomic<Int>(-1)
    private let undecided=Atomic<Bool>(false)
    func accept(_ value:Bool) {
        let current=session.load(ordering:.relaxed)
        if (current%2==0) != value {session.store(current+1,ordering:.releasing)}
    }
    init(rate:Double){
        window=max(1,Int(rate*0.005))
        framesLeft=window
        frameNS=1_000_000_000/rate
        enough=2*Int(Self.speechNS/windowNS)
    }
    func measure(_ left:UnsafePointer<Float>,_ right:UnsafePointer<Float>,stride:Int,frames:Int,
                 now:UInt64=DispatchTime.now().uptimeNanoseconds){
        let listening=session.load(ordering:.acquiring)
        guard listening%2==0 else{return}
        if listening != measured {measured=listening;evidence=0;framesLeft=window;sum=0}
        // Callbacks can stop while nothing plays. Count the missing time as quiet,
        // or two tones a minute apart would look like one long sound.
        if now>expected {evidence=max(0,evidence-Int(min((now-expected)/windowNS,UInt64(enough))))}
        expected=now+UInt64(Double(frames)*frameNS)
        var sound=false,speech=false
        for i in 0..<frames {
            let l=left[i*stride],r=right[i*stride]
            sum+=l*l+r*r
            framesLeft-=1
            if framesLeft==0 {
                if sum.isFinite && sum>Float(window)*0.00001 { // −53 dB stereo RMS
                    sound=true
                    evidence=min(enough,evidence+2)
                    if evidence==enough {speech=true}
                } else if evidence>0 {evidence-=1}
                sum=0;framesLeft=window
            }
        }
        if speech {
            undecided.store(false,ordering:.releasing)
            last.store(now,ordering:.releasing)
            spokeIn.store(listening,ordering:.releasing)
        } else if evidence==0 {
            undecided.store(false,ordering:.releasing)
        } else if sound && spokeIn.load(ordering:.relaxed)==listening && now<=last.load(ordering:.relaxed)+Self.quietHoldNS {
            undecided.store(true,ordering:.releasing)
        }
    }
    func deadline(since start:UInt64)->UInt64 {
        guard spokeIn.load(ordering:.acquiring)==session.load(ordering:.acquiring) else{return 0}
        let t=last.load(ordering:.acquiring)
        guard t>=start else{return 0}
        return t+Self.quietHoldNS+(undecided.load(ordering:.acquiring) ? Self.undecidedNS:0)
    }
}

// Spotify and Codex can finish moving at different times. A temporary
// mismatch used to leave Spotify bypassed for the rest of the call. While
// playback stays direct, require the same verified route on two scans.
// Allow only one retry per output change, never a loop of muted taps.
// Found and fixed by GPT-6.3 Astra.
struct DuckRouteRecovery {
    struct Route:Equatable {
        let stream:PlaybackStream
        let rate:Double
        let music:[AudioOwner]
        let reply:AudioOwner?

        static func current(music:[AudioOwner],reply:[AudioOwner])->Self? {
            guard reply.count==1 else{return nil}
            return verified(music,reply)
        }
        // Another app's dip has no reply to match, just a settled Spotify output.
        static func current(music:[AudioOwner])->Self? {verified(music,[])}
        private static func verified(_ music:[AudioOwner],_ reply:[AudioOwner])->Self? {
            guard !music.isEmpty,let stream=try? PlaybackStream.current(),
                  let rate=try? AudioHardwareDevice(id:stream.device).nominalSampleRate,
                  (16000...192000).contains(rate),
                  DelayOutput.routed(music+reply,to:stream.device) else{return nil}
            return Self(stream:stream,rate:rate,music:music,reply:reply.first)
        }
    }
    private var candidate:Route?
    private var since=0.0
    private(set) var attempted=false
    mutating func ready(_ route:Route?,now:Double)->Bool {
        guard !attempted else{return false}
        guard let route else{candidate=nil;return false}
        guard candidate==route,now>=since,now-since<=1 else{
            candidate=route;since=now;return false
        }
        guard now-since>=0.25 else{return false}
        attempted=true
        return true
    }
}

// “There should be safeguards against it.” One initial handoff and at most
// two more in a burst, across helper, call and device changes. Never reset
// this on a good frame or a new route. Once tripped, stay direct until an
// explicit retry. This is a safety limit, not a scheduled reconnect. — GPT-6.3 Astra
struct SpotifyHandoffs {
    private var recent=[Double]()
    private(set) var blocked=false
    private(set) var attempts=0
    mutating func begin(at time:Double)->Bool {
        guard !blocked else{return false}
        recent.removeAll{time-$0>=30}
        guard recent.count<3 else{blocked=true;return false}
        recent.append(time)
        attempts+=1
        return true
    }
}

// No lighting source has to run for this feature. A short invalidation
// resets the speech window but needn't drop and reopen the Spotify output.
struct SpotifyDucking {
    var db=0,revision=0
    var enabled:Bool {db>0}
    private var since:UInt64=0
    var zeroDelay=false
    var routeOK=false
    mutating func watch(_ config:[String:Any],now:UInt64){
        revision=config["revision"] as? Int ?? 0
        let amount=config["spotifyDuckingDb"] as? Int ?? 0
        let requested=config["spotifyDucking"] as? Bool==true && amount>0
        if !enabled || !requested {since=now}
        db=requested ? amount:0
    }
    mutating func deadline(_ activity:ReplyActivity?,call:Bool,now:UInt64)->UInt64 {
        guard enabled && call && routeOK,let activity else{since=now;return 0}
        let end=activity.deadline(since:since)
        // Confirm quiet here, after reading the latest speech. Otherwise
        // Spotify can start fading up one block before a returning phrase
        // reaches this 20 ms meter. The render deadline is just a failsafe
        // for a stalled meter. Never extend it from the poll time. — GPT-6.3 Astra
        return end>now ? end+40_000_000:0
    }
    // A held output can finish its fade but must never authorise a new
    // one after an interruption, route change, or manual switch-off.
    func canStartRelay(call:Bool,probe:Bool)->Bool {
        enabled && zeroDelay && routeOK && call && !probe
    }
    // For a positive delay always reuse the original queue. At zero, use one
    // temporary relay for the call, never one per word. No second writer.
    func relay(call:Bool,rechecking:Bool,probe:Bool,delayed:Bool,reply:Bool,restoring:Bool)->Bool {
        guard !probe && !delayed else{return false}
        return (enabled && ((call && reply && routeOK) || (zeroDelay && (call || rechecking)))) ||
            (zeroDelay && restoring)
    }
}

// Opening an output can outlast a short sound, so while an allowed app might
// ask, one Spotify output stays ready. Never open one per dip. This has its own
// limit and faults, so other apps can't cost the user a reply dip. — Claude Opus 5.6
struct AppPlayback {
    private(set) var wanted=false
    private(set) var fault:String?
    // Without audio access, a tap can deliver silence and still report success.
    // Never replace Spotify until one real sound has reached this process.
    private(set) var heard=false
    private(set) var releaseAt:Double?
    private var handoffs=SpotifyHandoffs()
    private var recovery=DuckRouteRecovery()
    private var stopped:Double?
    var keeps:Bool {wanted && fault==nil}
    // Turning the switch off and on is the deliberate retry. An output that is
    // no longer wanted finishes its dip before Spotify plays directly again.
    mutating func want(_ value:Bool,at now:Double) {
        guard value != wanted else{return}
        wanted=value;handoffs=SpotifyHandoffs();newRoute()
        releaseAt=value ? nil:now+PlaybackGain.recoverySeconds+0.04
    }
    mutating func newRoute(){fault=nil;recovery=DuckRouteRecovery()}
    mutating func fail(_ reason:String){if wanted {fault=reason}}
    mutating func sound(){heard=true}
    mutating func begin(at now:Double)->Bool {
        guard keeps && heard else{return false}
        if handoffs.begin(at:now) {return true}
        fault="unstable"
        return false
    }
    // A real pause starts a new burst. A player whose output flickers still
    // reaches the limit, and reaching it is never undone here.
    mutating func playing(_ running:Bool,at now:Double) {
        if !running {stopped=stopped ?? now;return}
        if let since=stopped,now-since>=2,!handoffs.blocked {handoffs=SpotifyHandoffs()}
        stopped=nil
    }
    mutating func settle(_ route:@autoclosure ()->DuckRouteRecovery.Route?,at now:Double) {
        guard wanted,fault=="route",!recovery.attempted else{return}
        if recovery.ready(route(),now:now) {fault=nil}
    }
    mutating func released(_ gain:PlaybackGain?,at now:Double)->Bool {
        guard let until=releaseAt else{return false}
        guard gain == nil || gain!.atUnity || now>=until else{return false}
        releaseAt=nil
        return gain != nil
    }
    mutating func yield(){wanted=false;releaseAt=nil}
}

// Smooth level edits in the render callback. A stereo-linked soft knee
// leaves headroom for peaks. The unity path stays sample-exact. — GPT-6.3 Astra
final class PlaybackGain: @unchecked Sendable {
    static let recoverySeconds = 0.32
    private let target=Atomic<Float>(1)
    private let releaseAt=Atomic<UInt64>(0)
    private let current=Atomic<Float>(1)
    private let rampFrames:Int,recoveryFrames:Int
    private var scale:Float=1,goal:Float=1,step:Float=0
    private var remaining=0
    // Other apps get their own layers, so their sounds can't shorten a reply
    // dip or be mistaken for one. The deepest layer wins. — Claude Opus 5.6
    static let appLimit = 4
    private let dips:[DipLayer]
    private let dipped=Atomic<Float>(1)
    init(rate:Double){
        rampFrames=max(1,Int(0.045*rate))
        recoveryFrames=max(1,Int(Self.recoverySeconds*rate))
        dips=(0..<Self.appLimit).map{_ in DipLayer(rate:rate)}
    }
    // Replies only. This is the evidence that Codex is being heard over Spotify.
    var reduction:Int {Self.decibels(current.load(ordering:.acquiring))}
    var appReduction:Int {Self.decibels(dipped.load(ordering:.acquiring))}
    var appDips:Int {dips.reduce(0){$0+$1.applied}}
    private static func decibels(_ level:Float)->Int {Int(max(0,-20*log10(level)).rounded())}
    var atUnity:Bool {current.load(ordering:.acquiring)==1 && dipped.load(ordering:.acquiring)==1}
    func dip(_ dip:PlaybackDip,layer:Int,now:UInt64=DispatchTime.now().uptimeNanoseconds){
        dips[layer].start(dip,now:now)
    }
    func endDip(layer:Int,releaseMs:Int){dips[layer].end(releaseMs:releaseMs)}
    func endDips(){for layer in dips {layer.end(releaseMs:Int(Self.recoverySeconds*1000))}}
    // A stalled control queue cannot leave Spotify quiet. Only a new audible
    // reply can keep extending this deadline. The original samples are untouched.
    func duck(by db:Int,until time:UInt64){
        releaseAt.store(time,ordering:.releasing)
        set(-max(0,db))
    }
    func set(_ db:Int){
        target.store(Float(pow(10.0,Double(db)/20)),ordering:.releasing)
    }
    func render(_ output:UnsafeMutablePointer<Float>,frames:Int,now:UInt64=DispatchTime.now().uptimeNanoseconds){
        let requested=target.load(ordering:.acquiring)
        let next:Float = requested<1 && now>=releaseAt.load(ordering:.acquiring) ? 1:requested
        if next != goal {
            goal=next;remaining=scale<1 && next==1 ? recoveryFrames:rampFrames;step=(goal-scale)/Float(remaining)
        }
        var dipping=false
        for layer in dips {if layer.begin(now) {dipping=true}}
        guard remaining>0 || goal != 1 || dipping else{return}
        var depth:Float=1
        for i in 0..<frames {
            if remaining>0 {
                remaining-=1
                scale=remaining==0 ? goal:scale+step
            }
            if dipping {
                depth=1
                for layer in dips {depth=min(depth,layer.advance())}
            }
            let level=min(scale,dipping ? depth:scale)
            let l=output[i*2],r=output[i*2+1]
            guard l.isFinite && r.isFinite else{output[i*2]=0;output[i*2+1]=0;continue}
            let peak=max(abs(l),abs(r)),boosted=peak*level
            var gain=level
            if level>1 && boosted>0.85 {
                let excess=boosted-0.85
                let limited=1-0.15/(1+excess/0.15)
                gain=min(1,max(peak,limited))/peak
            }
            output[i*2]=l*gain;output[i*2+1]=r*gain
        }
        current.store(scale,ordering:.releasing)
        dipped.store(depth,ordering:.releasing)
    }
}

final class PlaybackDelay: @unchecked Sendable {
    let milliseconds:Int
    let rate:Double
    let gain:PlaybackGain
    private let reply:ReplyActivity?
    private let delay:Int
    private let capacity:Int
    private let samples:UnsafeMutablePointer<SIMD2<Float>>
    private let produced=Atomic<Int>(0)
    private let consumed=Atomic<Int>(0)
    private let rendered=Atomic<Int>(0)
    private let broken=Atomic<Bool>(false)
    private var primed=false

    init(milliseconds:Int,rate:Double,reply:ReplyActivity?=nil) {
        self.reply=reply
        self.milliseconds=milliseconds
        self.rate=rate
        gain=PlaybackGain(rate:rate)
        delay=Int((Double(milliseconds)*rate/1000).rounded())
        capacity=delay+Int(rate)
        samples = .allocate(capacity:capacity)
        samples.initialize(repeating:.zero,count:capacity)
    }
    deinit { samples.deinitialize(count:capacity);samples.deallocate() }

    func capture(_ input:UnsafePointer<AudioBufferList>,pair:StereoPair = .stereo) {
        guard !failed else{return}
        guard let (l,r,stride,n)=pair.view(input) else{return fail()}
        let end=produced.load(ordering:.relaxed)
        guard n<=capacity-(end-consumed.load(ordering:.acquiring)) else{return fail()}
        var cursor=end%capacity
        for i in 0..<n {
            samples[cursor]=SIMD2(l[stride*i],r[stride*i])
            cursor+=1
            if cursor==capacity {cursor=0}
        }
        produced.store(end+n,ordering:.releasing)
    }

    func render(_ output:UnsafeMutablePointer<Float>,frames:Int,now:UInt64=DispatchTime.now().uptimeNanoseconds) {
        rendered.wrappingAdd(frames,ordering:.relaxed)
        output.update(repeating:0,count:2*frames)
        guard !failed else{return}
        let start=consumed.load(ordering:.relaxed), available=produced.load(ordering:.acquiring)-start
        // Only the first block can have a silent prefix. After that, preserve
        // every frame in order even across different callback sizes. — GPT-6.3 Astra
        // A zero-delay gain change uses just one I/O block of margin for the
        // independent capture and output callbacks on the same device.
        let reserve=milliseconds==0 ? frames:delay
        let n=primed ? frames:min(frames,max(0,available-reserve))
        guard n>0 else{return}
        guard available>=n else{return fail()}
        primed=true
        var cursor=start%capacity
        for i in (frames-n)..<frames {
            let pair=samples[cursor]
            output[2*i]=pair.x
            output[2*i+1]=pair.y
            cursor+=1
            if cursor==capacity {cursor=0}
        }
        let played=output+(frames-n)*2
        gain.render(played,frames:n,now:now)
        reply?.measure(played,played+1,stride:2,frames:n,now:now)
        consumed.store(start+n,ordering:.releasing)
    }
    func fail(){broken.store(true,ordering:.releasing)}
    var failed:Bool {broken.load(ordering:.acquiring)}
    var progress:(input:Int,output:Int,played:Int) {
        (produced.load(ordering:.acquiring),rendered.load(ordering:.acquiring),consumed.load(ordering:.acquiring))
    }
}

// Use the same physical output as the source. Never redirect the system,
// open hardware input, change device gain, or spill audio onto other channels.
// Stop the tap first so macOS restores normal sound on any failure. — GPT-6.3 Astra
final class DelayOutput {
    let buffer:PlaybackDelay
    let device:AudioObjectID
    private let stream:PlaybackStream
    private var unit:AudioUnit?
    private var lastInput=0,lastOutput=0
    private var inputAt=0.0,outputAt=0.0
    enum Fault:Error {case route,format,unit(OSStatus)}

    init(owners:[AudioOwner],milliseconds:Int,rate:Double,stream:PlaybackStream,boostDb:Int,ducking:Bool=false,reply:ReplyActivity?=nil) throws {
        guard (PlaybackSettings.spotifyRange.contains(milliseconds) || (milliseconds==0 && (boostDb>0 || ducking))), (16000...192000).contains(rate) else{throw Fault.format}
        let id=audioNumber(AudioObjectID(kAudioObjectSystemObject),kAudioHardwarePropertyDefaultOutputDevice)
        guard Self.matches(owners,id,rate),stream.device==id else {throw Fault.route}
        self.stream=stream
        device=id
        buffer=PlaybackDelay(milliseconds:milliseconds,rate:rate,reply:reply)
        buffer.gain.set(boostDb)
        var desc=AudioComponentDescription(componentType:kAudioUnitType_Output,componentSubType:kAudioUnitSubType_HALOutput,
            componentManufacturer:kAudioUnitManufacturer_Apple,componentFlags:0,componentFlagsMask:0)
        guard let component=AudioComponentFindNext(nil,&desc) else {throw Fault.format}
        var created:AudioUnit?
        try check(AudioComponentInstanceNew(component,&created))
        guard let created else{throw Fault.format}
        unit=created
        do{
            var current=id
            try check(AudioUnitSetProperty(created,kAudioOutputUnitProperty_CurrentDevice,kAudioUnitScope_Global,0,&current,4))
            var format=AudioStreamBasicDescription(mSampleRate:rate,mFormatID:kAudioFormatLinearPCM,
                    mFormatFlags:kAudioFormatFlagsNativeFloatPacked,mBytesPerPacket:8,mFramesPerPacket:1,
                    mBytesPerFrame:8,mChannelsPerFrame:2,mBitsPerChannel:32,mReserved:0)
            try check(AudioUnitSetProperty(created,kAudioUnitProperty_StreamFormat,kAudioUnitScope_Input,0,&format,UInt32(MemoryLayout.size(ofValue:format))))
            var hw=AudioStreamBasicDescription(),size=UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try check(AudioUnitGetProperty(created,kAudioUnitProperty_StreamFormat,kAudioUnitScope_Output,0,&hw,&size))
            guard hw.mSampleRate==rate,hw.mChannelsPerFrame>=2,
                  Int(hw.mChannelsPerFrame)==stream.pair.count else{throw Fault.format}
            if hw.mChannelsPerFrame>2 {
                let map=Self.channelMap(stream.pair)
                try map.withUnsafeBytes { bytes in
                    try check(AudioUnitSetProperty(created,kAudioOutputUnitProperty_ChannelMap,kAudioUnitScope_Output,0,bytes.baseAddress!,UInt32(bytes.count)))
                }
            }
            var callback=AURenderCallbackStruct(inputProc:{ref,_,_,_,count,data in
                let b=Unmanaged<PlaybackDelay>.fromOpaque(ref).takeUnretainedValue()
                guard let data,data.pointee.mNumberBuffers==1,data.pointee.mBuffers.mNumberChannels==2,
                      data.pointee.mBuffers.mDataByteSize>=count*8,
                      let output=data.pointee.mBuffers.mData?.assumingMemoryBound(to:Float.self)
                else{b.fail();return kAudio_ParamError}
                b.render(output,frames:Int(count))
                return noErr
            },inputProcRefCon:Unmanaged.passUnretained(buffer).toOpaque())
            try check(AudioUnitSetProperty(created,kAudioUnitProperty_SetRenderCallback,kAudioUnitScope_Input,0,&callback,UInt32(MemoryLayout.size(ofValue:callback))))
            try check(AudioUnitInitialize(created))
            try check(AudioOutputUnitStart(created))
        } catch {close();throw error}
    }
    // The output unit is prepared before capture is allowed to start.
    // Do not charge that setup time to the running stream. — GPT-6.3 Astra
    func started() {
        inputAt=ProcessInfo.processInfo.systemUptime;outputAt=inputAt
    }

    func stillMatches(_ owners:[AudioOwner])->Bool {
        Self.matches(owners,device,buffer.rate) && (try? PlaybackStream.current())==stream
    }
    static func matches(_ owners:[AudioOwner],_ id:AudioObjectID,_ rate:Double)->Bool {
        guard id != 0,!owners.isEmpty,
              audioNumber(AudioObjectID(kAudioObjectSystemObject),kAudioHardwarePropertyDefaultOutputDevice)==id,
              (try? AudioHardwareDevice(id:id).nominalSampleRate)==rate else{return false}
        return routed(owners,to:id)
    }
    static func routed(_ owners:[AudioOwner],to id:AudioObjectID)->Bool {
        guard id != 0,!owners.isEmpty else{return false}
        for owner in owners {
            var addr=AudioObjectPropertyAddress(mSelector:kAudioProcessPropertyDevices,mScope:kAudioObjectPropertyScopeOutput,mElement:0)
            var actual:AudioObjectID=0,size:UInt32=0
            // Refuse a second output even if the driver would truncate the list.
            guard AudioObjectGetPropertyDataSize(owner.id,&addr,0,nil,&size)==noErr,size==4,
                  AudioObjectGetPropertyData(owner.id,&addr,0,nil,&size,&actual)==noErr,size==4,actual==id else{return false}
        }
        return true
    }
    static func channelMap(_ count:Int,_ preferred:[UInt32]) throws ->[Int32] {
        try channelMap(StereoPair(count,preferred))
    }
    private static func channelMap(_ pair:StereoPair)->[Int32] {
        var map=[Int32](repeating:-1,count:pair.count)
        map[pair.left]=0;map[pair.right]=1
        return map
    }
    func healthy(_ now:Double)->Bool {
        let p=buffer.progress
        if p.input != lastInput {lastInput=p.input;inputAt=now}
        if p.output != lastOutput {lastOutput=p.output;outputAt=now}
        return !buffer.failed && now-inputAt<0.35 && now-outputAt<0.35
    }
    private func check(_ status:OSStatus)throws {if status != noErr {throw Fault.unit(status)}}
    func close() {
        buffer.fail()
        if let unit {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            self.unit=nil
        }
    }
    deinit {close()}
}

// “Only ... Spotify and output from the computer, Codex.” Other music
// players, microphone monitoring and diagnostics always stay passive. — GPT-6.3 Astra
enum PlaybackSettings {
    // Up to two seconds for the animation plus 400 ms of positive light lag.
    // Codex Voice has its own, shorter range. — GPT-6.3 Astra
    static let spotifyRange=1...2400
    static func delays(_ config:[String:Any],enabled:Set<AudioSource>,probe:Bool)->[AudioSource:Int] {
        guard !probe else{return [:]}
        var result=[AudioSource:Int]()
        for (key,source) in [("spotifyDelay",AudioSource.music),("codexDelay",AudioSource.replies)] {
            if enabled.contains(source),config[key] as? Bool==true,
               let ms=config[key+"Ms"] as? Int,(source == .music ? spotifyRange:20...1000).contains(ms){result[source]=ms}
        }
        return result
    }
}
