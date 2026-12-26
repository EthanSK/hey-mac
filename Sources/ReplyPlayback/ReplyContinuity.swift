// “I'm literally in a voice call.” A stalled Accessibility read must not
// break an established reply. Only maintain the same passive tap, never
// authorise a new one. Discard all state with the tap. — GPT-6.3 Astra
import AppKit
import ApplicationServices
import CoreAudio
import CodexVoiceChangeDetector

final class ReplyContinuity {
    static let limit=3.0
    struct Identity:Equatable {
        let process:pid_t
        let launch:Date
        let helper:pid_t
        let stream:AudioObjectID
        let session:String
        let start:Int64

        static func verified(process:pid_t,launch:Date,owner:AudioOwner,
                             sessions:VoiceLedgerSessions?,input:Bool,output:Bool)->Identity?{
            guard owner.running,input,output,let sessions,sessions.active.count==1,
                  let (key,start)=sessions.startedAtMilliseconds.first,!sessions.ended.contains(key),
                  start>=Int64(launch.timeIntervalSince1970*1000) else{return nil}
            return Identity(process:process,launch:launch,helper:owner.pid,stream:owner.id,session:key,start:start)
        }

        // Off the audio and meter queues. Only the current Voice boundary
        // and boolean I/O flags are read. No sound, transcript or saved ID.
        static func read(process:pid_t,owner:AudioOwner)->Identity?{
            guard AXIsProcessTrusted(),let app=AudioSource.replies.app,app.processIdentifier==process,
                  let launch=app.launchDate else{return nil}
            let sessions=VoiceTimeline.sessions(database:VoiceTimeline.databaseURL(),since:launch)
            guard !app.isTerminated,AXIsProcessTrusted(),
                  AudioSource.replies.owners().filter(\.running)==[owner],
                  parentOf(owner.pid)==process else{return nil}
            return verified(process:process,launch:launch,owner:owner,sessions:sessions,
                input:audioNumber(owner.id,kAudioProcessPropertyIsRunningInput)==1,
                output:audioNumber(owner.id,kAudioProcessPropertyIsRunningOutput)==1)
        }
    }

    // Keep the original 750 ms control proof for all openings. During a
    // slow read require a fresh corroboration at least every 450 ms, with
    // a hard three-second limit from the last positive control itself.
    private var identity:Identity?
    private var validThrough=0.0, next=0.0
    private var running=false
    private(set) var blocked=false
    private(set) var checks=0
    enum Request {case bind, verify}

    func request(now:Double,proof:Voice.Check,pending:Bool)->Request? {
        guard !running,!blocked,now>=next,proof.evidence.live,proof.pid != nil,
              now>=proof.at,now<proof.at+Self.limit else{return nil}
        if identity==nil {
            guard now-proof.at<0.2 else{return nil}
            running=true;next=now+8
            return .bind
        }
        guard pending,now-proof.at>=0.38 else{return nil}
        running=true;next=now+0.22;checks+=1
        return .verify
    }

    func finish(_ request:Request,signal:Identity?,started:Double,now:Double){
        running=false
        guard now>=started,now-started<0.2,let signal else{
            if request == .verify {blocked=true;validThrough=0}
            return
        }
        switch request {
        case .bind:
            identity=signal
            next=now
        case .verify:
            guard identity==signal else{blocked=true;validThrough=0;return}
            validThrough=started+0.45
        }
    }

    func covers(_ proof:Voice.Check?,owner:AudioOwner?,at now:Double)->Bool{
        guard !blocked,let identity,let proof,proof.evidence.live,let owner,owner.running,
              identity.process==proof.pid,identity.helper==owner.pid,identity.stream==owner.id else{return false}
        return validThrough>proof.at+0.45 && now>=proof.at && now<min(validThrough,proof.at+Self.limit)
    }
}
