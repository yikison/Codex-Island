import Foundation

// Screen and system notifications are independent; only a verified display wake
// can restart work after dark wake. Context-only events do not clear sleep.
struct IslandDisplaySleepState {
    enum Event {case systemWillSleep,systemDidWake(displaysAsleep:Bool?),screensDidSleep,screensDidWake,userUnlocked(displaysAsleep:Bool?),contextChanged}
    private(set) var systemSleeping=false
    private(set) var screensSleeping=false
    var paused:Bool {systemSleeping || screensSleeping}
    @discardableResult mutating func apply(_ event:Event)->Bool {
        let before=paused
        switch event {
        case .systemWillSleep:systemSleeping=true;screensSleeping=true
        case .systemDidWake(let asleep):systemSleeping=false;if let asleep {screensSleeping=asleep}
        case .screensDidSleep:screensSleeping=true
        case .screensDidWake:screensSleeping=false
        case .userUnlocked(let asleep):if asleep==false {systemSleeping=false;screensSleeping=false}
        case .contextChanged:break
        }
        return before != paused
    }
}

// A missing/partial Focus file is always silent. Only timed failures increase
// the backoff; a real file change or a display wake gets one immediate retry.
struct IslandFocusFallbackPolicy {
    private(set) var failures=0
    mutating func reset(){failures=0}
    mutating func delay(readable:Bool,timerFired:Bool=false,fileChanged:Bool=false)->TimeInterval {
        if readable {reset();return 60}
        if fileChanged || failures==0 {failures=1}
        else if timerFired {failures=min(5,failures+1)}
        return [0.5,5,15,30,60][failures-1]
    }
}

// One native timer for the fallback, preserving an already scheduled deadline
// until its interval truly changes. Event-driven refreshes never postpone it.
final class IslandFallbackClock {
    private var alarm:Timer?
    private(set) var interval:TimeInterval?
    var nextFire:Date? {alarm?.isValid==true ? alarm?.fireDate:nil}
    func stop(){alarm?.invalidate();alarm=nil;interval=nil}
    deinit{stop()}
    func schedule(interval:TimeInterval,action:@escaping()->Void){
        guard interval>0,interval.isFinite else{stop();return}
        if alarm?.isValid==true,self.interval==interval {return}
        stop();self.interval=interval
        let timer=Timer(timeInterval:interval,repeats:false){[weak self] _ in
            guard let self else{return};self.alarm=nil;self.interval=nil;action()
        }
        timer.tolerance=interval*0.2
        RunLoop.main.add(timer,forMode:.common);alarm=timer
    }
}

// One read token spans queueing and delivery. Sleep/wake invalidates it even
// when a disk reader was already running; the actual reader never touches UI.
final class IslandRefreshEpoch {
    private let lock=NSLock()
    private var value:UInt64=0
    func capture()->UInt64 {lock.lock();defer{lock.unlock()};return value}
    func advance(){lock.lock();value &+= 1;lock.unlock()}
    func matches(_ token:UInt64)->Bool {lock.lock();defer{lock.unlock()};return value==token}
}

enum IslandIdlePowerPolicy {
    static func storeFallbackInterval(active:Bool)->TimeInterval {active ? 15:60}
    static func sharedRecoveryDelay(now:Date,notBefore:Date,knownPrivate:Bool,starting:Bool)->TimeInterval {
        // Avoid 0.5s probes while an 8s / 45s owner verification cooldown is in force.
        let minimum:TimeInterval=knownPrivate ? 30:(starting ? 0.35:8)
        return max(minimum,notBefore.timeIntervalSince(now)+0.02)
    }
    static func questionClock(ordersWindows:Bool,canPresent:Bool,panelVisible:Bool,onActiveSpace:Bool,occluded:Bool,hasTimedCard:Bool)->Bool {
        ordersWindows && canPresent && panelVisible && onActiveSpace && !occluded && hasTimedCard
    }
    static func compactAnimation(working:Bool,hovered:Bool,continuousWorking:Bool,expanded:Bool,sleeping:Bool,reducedMotion:Bool,smiling:Bool)->Bool {
        !smiling && (hovered || (working && continuousWorking)) && !expanded && !sleeping && !reducedMotion
    }
}
