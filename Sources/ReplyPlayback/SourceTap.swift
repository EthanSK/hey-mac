// Private input taps. Only explicit delays, boost and Spotify ducking can replace playback. — GPT-6.3 Astra
import Foundation
import CoreAudio
import AVFoundation
import Synchronization

final class SourceTap {
    let owners:[AudioOwner]
    let name:String
    let bands:Bands
    // Taking a reading clears it. Other apps read their own copy, so they can
    // never take one from the lights. — Claude Opus 5.6
    let levels=Bands()
    private let sound=FirstSound()
    var heard:Bool {sound.heard}
    private(set) var metering=true
    func meter(_ value:Bool){metering=value;bands.acceptSamples(value)}
    private let device=TapDevice()
    private(set) var output:DelayOutput?
    private(set) var reply:ReplyActivity?
    // “Let it play naturally.” One decision governs both muting and opening
    // a replacement output. At zero delay only a requested gain change needs a buffer. — GPT-6.3 Astra
    static func muteBehavior(_ source:AudioSource,spotifyCheck:Bool,delayMs:Int,boostDb:Int,ducking:Bool=false)throws->CATapMuteBehavior {
        guard !ducking || source == .music else{throw CaptureError.format}
        guard delayMs>0 || boostDb>0 || ducking else{return .unmuted}
        guard boostDb==0 || (source == .replies && boostDb>0),
              !spotifyCheck,source == .music || source == .replies else {throw CaptureError.format}
        return .mutedWhenTapped
    }
    init(_ source: AudioSource, _ selected:[AudioOwner], spotifyCheck:Bool=false,delayMs:Int=0,boostDb:Int=0,metering:Bool=true,ducking:Bool=false,
         beforeStart:() throws -> Void = {}) throws {
        let mute=try Self.muteBehavior(source,spotifyCheck:spotifyCheck,delayMs:delayMs,boostDb:boostDb,ducking:ducking)
        self.owners=selected;self.name=source.name
        bands=Bands()
        levels.acceptSamples(false)
        func matches() -> Bool {
            let owners=source.owners()
            if spotifyCheck && source == .music {
                return !selected.isEmpty && owners.map(\.id)==selected.map(\.id) && owners.map(\.pid)==selected.map(\.pid)
            }
            return !selected.isEmpty && owners.filter(\.running)==selected && (source != .replies || selected.count==1)
        }
        guard matches() else { throw CaptureError.changed }
        if !metering {meter(false)}
        let stream=try mute == .mutedWhenTapped ? PlaybackStream.current():nil
        let pair=stream?.pair ?? .stereo
        let desc = stream?.tap(selected.map(\.id)) ?? CATapDescription(stereoMixdownOfProcesses:selected.map(\.id))
        desc.isPrivate = true
        desc.muteBehavior = mute
        desc.name = (Bundle.main.object(forInfoDictionaryKey:"CFBundleDisplayName") as? String ?? "Lighting")+" "+name
        desc.uuid = UUID()
        do {
            try device.start(desc,channels:pair.count,beforeStart:beforeStart){rate in
                guard matches() else{throw CaptureError.changed}
                bands.configure(rate:rate)
                levels.configure(rate:rate)
                let activity=source == .replies ? ReplyActivity(rate:rate):nil
                reply=activity
                // Wait until the matching output unit starts before allowing Core Audio
                // to mute the original. No persistent mute or system device write. — GPT-6.3 Astra
                if let stream {
                    let route=try DelayOutput(owners:selected,milliseconds:delayMs,rate:rate,stream:stream,boostDb:boostDb,ducking:ducking,reply:activity)
                    output=route
                    guard matches(), route.stillMatches(selected) else {throw CaptureError.changed}
                }
                let meter = bands, shared=levels, first=sound, delay=output?.buffer
                return { _,input,time,_,_ in
                    if let delay {delay.capture(input,pair:pair)}
                    else if let activity,let (l,r,stride,n)=pair.view(input){
                        activity.measure(l,r,stride:stride,frames:n)
                    }
                    meter.consume(input,host:time.pointee.mHostTime,pair:pair)
                    shared.consume(input,host:time.pointee.mHostTime,pair:pair)
                    first.listen(input,pair:pair)
                }
            }
            output?.started()
        } catch {close();throw error}
    }
    func close() {
        // Release mutedWhenTapped before silencing its replacement. A slow
        // AudioDeviceStop used to leave neither path playing. — GPT-6.3 Astra
        device.stop {output?.buffer.fail()}
        output?.close();output=nil
        device.close()
    }
    deinit { close() }
    enum CaptureError: Error { case format, changed, hal(OSStatus) }
}

// Without audio access, a tap can deliver silence and still report success.
// Muting Spotify on that evidence would stop the music, so an output kept
// ready for other apps waits for one real sound first. — Claude Opus 5.6
final class FirstSound: @unchecked Sendable {
    private let found=Atomic<Bool>(false)
    var heard:Bool {found.load(ordering:.acquiring)}
    func listen(_ input:UnsafePointer<AudioBufferList>,pair:StereoPair = .stereo) {
        guard !found.load(ordering:.relaxed),let (l,r,stride,n)=pair.view(input) else{return}
        for i in 0..<n where abs(l[i*stride])>0.0001 || abs(r[i*stride])>0.0001 { // −80 dB
            found.store(true,ordering:.releasing)
            return
        }
    }
}

// A private tap only. The owner supplies a callback after format and identity
// checks. The echo reference never constructs a playback unit. — GPT-6.3 Astra
final class TapDevice {
    private typealias CaptureError = SourceTap.CaptureError
    private var tap: AudioObjectID = 0, aggregate: AudioObjectID = 0
    private var io: AudioDeviceIOProcID?
    func start(_ desc:CATapDescription,channels:Int,beforeStart:() throws -> Void = {},
               prepare:(Double)throws->AudioDeviceIOBlock)throws {
        try check(AudioHardwareCreateProcessTap(desc,&tap))
        do {
            var format = AudioStreamBasicDescription()
            var addr = AudioObjectPropertyAddress(mSelector:kAudioTapPropertyFormat,mScope:kAudioObjectPropertyScopeGlobal,mElement:0)
            var size = UInt32(MemoryLayout.size(ofValue:format))
            try check(AudioObjectGetPropertyData(tap,&addr,0,nil,&size,&format))
            guard format.mFormatID == kAudioFormatLinearPCM, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  format.mBitsPerChannel == 32, format.mSampleRate >= 16000, Int(format.mChannelsPerFrame) == channels else { throw CaptureError.format }
            let config: [String:Any] = [
                kAudioAggregateDeviceNameKey:desc.name, kAudioAggregateDeviceUIDKey:UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey:1, kAudioAggregateDeviceTapAutoStartKey:1,
                kAudioAggregateDeviceTapListKey:[[kAudioSubTapUIDKey:desc.uuid.uuidString]]]
            try check(AudioHardwareCreateAggregateDevice(config as CFDictionary,&aggregate))
            guard aggregate != 0, tapMatches(aggregate, desc.uuid) else { throw CaptureError.changed }
            let callback=try prepare(format.mSampleRate)
            try check(AudioDeviceCreateIOProcIDWithBlock(&io,aggregate,nil,callback))
            // The last safe point to veto an expensive setup without muting the player.
            try beforeStart()
            try check(AudioDeviceStart(aggregate,io))
        } catch {stop();throw error}
    }
    func stop(released:()->Void = {}) {
        if let io {
            AudioDeviceStop(aggregate,io)
            released()
            AudioDeviceDestroyIOProcID(aggregate,io)
            self.io = nil
        }
    }
    func close() {
        stop()
        if aggregate != 0 { AudioHardwareDestroyAggregateDevice(aggregate); aggregate = 0 }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap); tap = 0 }
    }
    deinit { close() }
    private func tapMatches(_ device:AudioObjectID,_ id:UUID) -> Bool {
        var key = AudioObjectPropertyAddress(mSelector:kAudioAggregateDevicePropertyTapList,mScope:kAudioObjectPropertyScopeGlobal,mElement:0)
        var values:Unmanaged<CFArray>?, size = UInt32(MemoryLayout.size(ofValue:values))
        guard AudioObjectGetPropertyData(device,&key,0,nil,&size,&values) == noErr,
              let identifiers = values?.takeRetainedValue() as? [String], identifiers.count == 1 else { return false }
        return UUID(uuidString:identifiers[0]) == id
    }
    private func check(_ status: OSStatus) throws { if status != noErr { throw CaptureError.hal(status) } }
}
// Three streaming bands per channel. Keep the channels separate for energy.
final class Bands: @unchecked Sendable {
    private var bass = SIMD2<Double>.zero, body = SIMD2<Double>.zero
    private var low = 0.0, high = 0.0
    private var sum = SIMD3<Double>.zero, frames = 0, stamp:UInt64 = 0
    private let lock = NSLock()
    private var accepting=true
    // A bridge hint can mean "unknown". Throw away all earlier samples
    // and refuse the next buffer before examining it until native recheck.
    func acceptSamples(_ value:Bool){
        lock.lock();defer{lock.unlock()}
        accepting=value
        bass = .zero;body = .zero;sum = .zero;frames=0;stamp=0
    }
    func configure(rate:Double) {
        low = 1-exp(-2 * .pi * 165/rate)
        high = 1-exp(-2 * .pi * 2600/rate)
    }
    func consume(_ input: UnsafePointer<AudioBufferList>,host:UInt64,pair:StereoPair = .stereo) {
        guard lock.try() else{return}
        defer{lock.unlock()}
        guard accepting else{return}
        guard let (a,b,stride,n)=pair.view(input) else{return}
        var energy = SIMD3<Double>.zero
        for i in 0..<n {
            let x = SIMD2(Double(a[i*stride]),Double(b[i*stride]))
            guard x.x.isFinite && x.y.isFinite else { continue }
            bass += (x-bass)*low
            body += (x-body)*high
            let m = body-bass, t = x-body
            energy += SIMD3((bass*bass).sum(),(m*m).sum(),(t*t).sum())
        }
        sum += energy; frames += n; stamp = host
    }
    func take() -> [Double]? {
        lock.lock()
        let e = sum, count = frames, host = stamp
        sum = .zero; frames = 0
        lock.unlock()
        guard count > 0 else { return nil }
        let age = (Double(AudioGetCurrentHostTime()) - Double(host)) * Double(AudioConvertHostTimeToNanos(1000000))/1e12
        guard age.isFinite, age >= -100, age < 500 else { return nil }
        return [sqrt(e.x/Double(2*count)),sqrt(e.y/Double(2*count)),sqrt(e.z/Double(2*count)),max(0,age)]
    }
}

