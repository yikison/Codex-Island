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
        guard let store=try? decoder.decode(File<Assertions>.self,from:assertions).data.first,
              let config=try? decoder.decode(File<Config>.self,from:configurations).data.first else{return nil}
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
            consider(details.assertionDetailsModeIdentifier,record.assertionStartDateTimestamp,end)
        }
        // Scheduled modes need not have an assertion. Cross-midnight windows
        // belong to their start day. Weekdays are a Monday-first bit mask.
        for (key,item) in config.modeConfigurations {
            for rule in item.triggers?.triggers ?? [] where rule.class=="DNDModeConfigurationScheduleTrigger" && rule.enabledSetting==2 {
                let startH=rule.timePeriodStartTimeHour ?? 0,startM=rule.timePeriodStartTimeMinute ?? 0
                let endH=rule.timePeriodEndTimeHour ?? 0,endM=rule.timePeriodEndTimeMinute ?? 0
                guard let days=rule.timePeriodWeekdays,(1...127).contains(days),
                      (0...23).contains(startH),(0...23).contains(endH),(0...59).contains(startM),(0...59).contains(endM) else{continue}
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
// changes and the next scheduled boundary, not on each store refresh.
final class IslandFocusMonitor {
    private let folder:URL
    private let watch=LocalFileMonitor()
    private var timer:Timer?
    private var retry=false
    var readabilityChanged:((Bool)->Void)?
    private var coalesced=false
    private(set) var muted=true
    private let changed:(Bool)->Void
    init(folder:URL=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/DoNotDisturb/DB"),
         changed:@escaping(Bool)->Void) {
        self.folder=folder;self.changed=changed
    }
    deinit {timer?.invalidate()}
    func start(){
        watch.onChange={ [weak self] _ in
            guard let self,!self.coalesced else{return}
            self.coalesced=true
            DispatchQueue.main.async { [weak self] in self?.coalesced=false;self?.refresh() }
        }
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
        return data
    }
    func refresh(){
        let records=folder.appendingPathComponent("Assertions.json").path
        let modes=folder.appendingPathComponent("ModeConfigurations.json").path
        watch.update([folder.path,records,modes])
        let state=read(records).flatMap{a in read(modes).flatMap{IslandFocus.resolve(a,$0)}}
        // A partial write or missing permission is not proof that Focus ended.
        // Keep automatic windows hidden and retry once promptly, then rarely.
        timer?.invalidate()
        var next=state?.nextChange
        if state==nil {next=Date().addingTimeInterval(retry ? 60:0.5)}
        if retry != (state==nil) {retry=state==nil;readabilityChanged?(retry)}
        if let next {
            let alarm=Timer(fire:next,interval:0,repeats:false){[weak self] _ in self?.refresh()}
            RunLoop.main.add(alarm,forMode:.common)
            timer=alarm
        }
        let value=state?.muted ?? true
        if value != muted {muted=value;changed(value)}
    }
}
