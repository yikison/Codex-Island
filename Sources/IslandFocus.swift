import Foundation
import Darwin

// INFocusStatus cannot distinguish Do Not Disturb from other Focus modes.
// Never persist the user's settings or use localized names to identify modes.
struct IslandFocus {
    let muted:Bool
    let nextChange:Date?
    private static let dnd="com.apple.donotdisturb.mode.default"
    private struct File<T:Decodable>:Decodable {let data:[T]}
    private struct Assertions:Decodable {
        struct Record:Decodable {
            struct Details:Decodable {
                struct Lifetime:Decodable {let assertionDetailsDateLifetimeEndDateTimestamp:Double?}
                let assertionDetailsModeIdentifier:String
                let assertionDetailsLifetime:Lifetime?
                let assertionDetailsUserVisibleEndDate:Double?
            }
            let assertionUUID:String?
            let assertionStartDateTimestamp:Double
            let assertionDetails:Details
        }
        struct Request:Decodable {
            struct Predicate:Decodable {let invalidationPredicateType:String}
            let invalidationRequestPredicate:Predicate
            let invalidationRequestDateTimestamp:Double
        }
        struct Ended:Decodable {
            struct Reference:Decodable {let assertionUUID:String?}
            let invalidationAssertion:Reference?
        }
        let storeAssertionRecords:[Record]
        let storeInvalidationRequestRecords:[Request]?
        let storeInvalidationRecords:[Ended]?

        private enum CodingKeys:String,CodingKey {
            case storeAssertionRecords,storeInvalidationRequestRecords,storeInvalidationRecords
        }

        init(from decoder:Decoder)throws {
            let fields=try decoder.container(keyedBy:CodingKeys.self)
            storeInvalidationRequestRecords=fields.contains(.storeInvalidationRequestRecords)
                ? try fields.decode([Request].self,forKey:.storeInvalidationRequestRecords) : nil
            storeInvalidationRecords=fields.contains(.storeInvalidationRecords)
                ? try fields.decode([Ended].self,forKey:.storeInvalidationRecords) : nil
            if fields.contains(.storeAssertionRecords) {
                storeAssertionRecords=try fields.decode([Record].self,forKey:.storeAssertionRecords)
                return
            }
            // macOS can omit the active array after ending Focus. Require a
            // recognizable invalidation before treating that omission as empty.
            guard storeInvalidationRequestRecords?.contains(where:{$0.invalidationRequestPredicate.invalidationPredicateType=="any"}) == true
                || storeInvalidationRecords?.contains(where:{$0.invalidationAssertion?.assertionUUID?.isEmpty == false}) == true else {
                throw DecodingError.keyNotFound(CodingKeys.storeAssertionRecords,
                    .init(codingPath:decoder.codingPath,debugDescription:"Missing active assertions without a recognized invalidation"))
            }
            storeAssertionRecords=[]
        }
    }
    private struct Config:Decodable {
        struct Item:Decodable {
            struct Mode:Decodable {let modeIdentifier:String?}
            struct Triggers:Decodable {let triggers:[Trigger]?}
            let mode:Mode?
            let triggers:Triggers?
        }
        let modeConfigurations:[String:Item]
    }
    private struct Trigger:Decodable {
        let `class`:String?
        let enabledSetting:Int?
        let timePeriodStartTimeHour,timePeriodStartTimeMinute,timePeriodEndTimeHour,timePeriodEndTimeMinute,timePeriodWeekdays:Int?
    }
    static func resolve(_ assertions:Data,_ configurations:Data,now:Date=Date(),calendar:Calendar = .current)->IslandFocus? {
        let decoder=JSONDecoder()
        guard let stores=try? decoder.decode(File<Assertions>.self,from:assertions).data,
              stores.count==1,let store=stores.first,
              let configs=try? decoder.decode(File<Config>.self,from:configurations).data,
              configs.count==1,let config=configs.first else{return nil}
        let off=store.storeInvalidationRequestRecords?.filter{$0.invalidationRequestPredicate.invalidationPredicateType=="any"}
            .map(\.invalidationRequestDateTimestamp).max() ?? -.infinity
        let ended=Set(store.storeInvalidationRecords?.compactMap{$0.invalidationAssertion?.assertionUUID} ?? [])
        let time=now.timeIntervalSinceReferenceDate
        var latest = -Double.infinity,muted=false,next=Double.infinity
        func consider(_ id:String,_ start:Double,_ end:Double) {
            guard start<end,end>time else{return}
            if start>time {next=min(next,start);return}
            next=min(next,end)
            if start>latest || (start==latest && id==dnd) {latest=start;muted=id==dnd}
        }
        for record in store.storeAssertionRecords {
            // One transaction can end the old mode and begin another at the same instant.
            guard record.assertionStartDateTimestamp>=off,
                  record.assertionUUID.map(ended.contains) != true else{continue}
            let details=record.assertionDetails
            guard !details.assertionDetailsModeIdentifier.isEmpty else{return nil}
            let end=details.assertionDetailsLifetime?.assertionDetailsDateLifetimeEndDateTimestamp
                ?? details.assertionDetailsUserVisibleEndDate ?? .infinity
            guard end>record.assertionStartDateTimestamp else{return nil}
            consider(details.assertionDetailsModeIdentifier,record.assertionStartDateTimestamp,end)
        }
        // Scheduled modes need not have an assertion. Cross-midnight windows
        // belong to their start day. Weekdays are a Monday-first bit mask.
        for (key,item) in config.modeConfigurations {
            for rule in item.triggers?.triggers ?? [] where rule.class=="DNDModeConfigurationScheduleTrigger" && rule.enabledSetting==2 {
                let startH=rule.timePeriodStartTimeHour ?? 0,startM=rule.timePeriodStartTimeMinute ?? 0
                let endH=rule.timePeriodEndTimeHour ?? 0,endM=rule.timePeriodEndTimeMinute ?? 0
                guard let days=rule.timePeriodWeekdays,(1...127).contains(days),
                      (0...23).contains(startH),(0...23).contains(endH),(0...59).contains(startM),(0...59).contains(endM) else{return nil}
                let crosses=startH*60+startM>=endH*60+endM
                for offset in -1...7 {
                    guard let day=calendar.date(byAdding:.day,value:offset,to:now),
                          days & (1 << ((calendar.component(.weekday,from:day)+5)%7)) != 0,
                          let start=calendar.date(bySettingHour:startH,minute:startM,second:0,of:day),
                          start.timeIntervalSinceReferenceDate>off,
                          let last=calendar.date(byAdding:.day,value:crosses ? 1:0,to:day),
                          let end=calendar.date(bySettingHour:endH,minute:endM,second:0,of:last) else{continue}
                    consider(item.mode?.modeIdentifier ?? key,start.timeIntervalSinceReferenceDate,end.timeIntervalSinceReferenceDate)
                }
            }
        }
        return IslandFocus(muted:muted,nextChange:next.isFinite ? Date(timeIntervalSinceReferenceDate:next):nil)
    }
}

// Main queue, like LocalFileMonitor. Re-read on file replacement, wake, clock
// changes and scheduled boundaries. A bounded fallback covers lost vnode events.
final class IslandFocusMonitor {
    private let folder:URL
    private let watch=LocalFileMonitor()
    private var timer:Timer?
    private var retry=false
    private var fallbackPolicy=IslandFocusFallbackPolicy()
    private var suspended=false
    var readabilityChanged:((Bool)->Void)?
    private var delivered=false
    private(set) var muted=true
    private let changed:(Bool)->Void
    init(folder:URL=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/DoNotDisturb/DB"),
         changed:@escaping(Bool)->Void) {
        self.folder=folder;self.changed=changed
    }
    deinit {timer?.invalidate()}
    func suspend(){suspended=true;timer?.invalidate();timer=nil;watch.stop()}
    func start(){
        suspended=false;fallbackPolicy.reset()
        // LocalFileMonitor already delivers on main. Withdraw visible panels
        // in this callback, before another queued presentation can run.
        watch.onChange={ [weak self] _ in self?.refresh(fileChanged:true) }
        refresh()
    }
    private func read(_ path:String)->Data? {
        let fd=open(path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC)
        guard fd>=0 else{return nil}
        let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        var info=stat()
        guard fstat(fd,&info)==0,info.st_mode & S_IFMT == S_IFREG,
              info.st_size>0,info.st_size<=524288,
              let data=try? handle.read(upToCount:Int(info.st_size)+1),data.count==info.st_size else{return nil}
        // Reject a same-size rewrite or atomic replacement during the read.
        var current=stat()
        guard lstat(path,&current)==0,current.st_dev==info.st_dev,current.st_ino==info.st_ino,
              current.st_size==info.st_size,current.st_mtimespec.tv_sec==info.st_mtimespec.tv_sec,
              current.st_mtimespec.tv_nsec==info.st_mtimespec.tv_nsec else{return nil}
        return data
    }
    func refresh(){refresh(fileChanged:false,timerFired:false)}
    private func refresh(fileChanged:Bool=false,timerFired:Bool=false){
        guard !suspended else{return}
        let records=folder.appendingPathComponent("Assertions.json").path
        let modes=folder.appendingPathComponent("ModeConfigurations.json").path
        watch.update([folder.path,records,modes])
        // Read the live assertion last so a manual switch during the larger
        // configuration read is included in the pre-presentation check.
        let state=read(modes).flatMap{config in read(records).flatMap{IslandFocus.resolve($0,config)}}
        // A partial write or missing permission is not proof that Focus ended.
        // Retry promptly on partial writes, then back off. Even an indefinite
        // mode needs a recovery path if a watched directory was replaced.
        let delay=fallbackPolicy.delay(readable:state != nil,timerFired:timerFired,fileChanged:fileChanged)
        let fallback=Date().addingTimeInterval(delay)
        let next=min(state?.nextChange ?? fallback,fallback)
        // A presentation check must never postpone the existing fallback.
        if timer?.isValid != true || next < (timer?.fireDate ?? .distantFuture) {
            timer?.invalidate()
            let alarm=Timer(fire:next,interval:0,repeats:false){[weak self] _ in
                self?.timer=nil
                self?.refresh(timerFired:true)
            }
            // Exact scheduled boundaries retain their original accuracy.
            if next==fallback {alarm.tolerance=state != nil ? 10:(delay>0.5 ? min(3,delay*0.1):0)}
            RunLoop.main.add(alarm,forMode:.common)
            timer=alarm
        }
        let value=state?.muted ?? true
        if !delivered || value != muted {
            delivered=true;muted=value;changed(value)
        }
        if retry != (state==nil) {retry=state==nil;readabilityChanged?(retry)}
    }
}
