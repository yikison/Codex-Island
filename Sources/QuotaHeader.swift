import SwiftUI
import QuartzCore
import Darwin

struct IslandQuotaWindow:Codable,Equatable {
    var usedPercent:Double?
    var windowDurationMins:Int?
    var resetsAt:Double?
    var remaining:Int? {guard let used=usedPercent,used.isFinite else{return nil};return Int(max(0,min(100,100-used)).rounded())}
    func expired(at date:Date)->Bool {resetsAt.map{!$0.isFinite || $0<=date.timeIntervalSince1970} ?? false}
    func timeFraction(at date:Date)->Double? {
        guard let reset=resetsAt,reset.isFinite,let minutes=windowDurationMins,minutes>0 else{return nil}
        return max(0,min(1,(reset-date.timeIntervalSince1970)/(Double(minutes)*60)))
    }
    var label:String {windowDurationMins==10080 ? "每周":windowDurationMins==300 ? "5 小时":"当前额度"}
}
struct IslandQuotaBucket:Codable,Equatable {
    var primary:IslandQuotaWindow?
    var secondary:IslandQuotaWindow?
    var windows:[IslandQuotaWindow] {[primary,secondary].compactMap{$0}.sorted{($0.windowDurationMins ?? Int.max)<($1.windowDurationMins ?? Int.max)}}
}
struct IslandQuotaSnapshot:Codable,Equatable {
    var bucket:IslandQuotaBucket
    var fetchedAt:Date
    var current:IslandQuotaWindow? {bucket.windows.first}
    static func decode(_ value:[String:Any],at date:Date=Date())->Self? {
        let buckets=value["rateLimitsByLimitId"] as? [String:Any]
        guard let raw=(buckets?["codex"] ?? value["rateLimits"]) as? [String:Any],
              let data=try? JSONSerialization.data(withJSONObject:raw),
              let bucket=try? JSONDecoder().decode(IslandQuotaBucket.self,from:data),!bucket.windows.isEmpty else{return nil}
        // Preserve the original fetch time when reading another widget's cache.
        // Restamping it here would let both widgets keep stale quota alive forever.
        let fetchedAt:Date
        if let source=value["_islandQuotaFetchedAt"] as? Double {
            let age=date.timeIntervalSince1970-source
            guard source.isFinite,(0...180).contains(age) else{return nil}
            fetchedAt=Date(timeIntervalSince1970:source)
        } else {fetchedAt=date}
        return Self(bucket:bucket,fetchedAt:fetchedAt)
    }
    func remaining(at date:Date)->Int? {
        guard (0...180).contains(date.timeIntervalSince(fetchedAt)),let current=current,!current.expired(at:date) else{return nil}
        return current.remaining
    }
    // The quota ring already reads Codex independently of desktop message routing.
    // Its Codable Date is an Apple reference date, while resetsAt is Unix time.
    static let widgetURL=FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/CodexQuotaWidget/last-usage.json")
    static func fromWidget(_ url:URL,at date:Date=Date())->Self? {
        let fd=Darwin.open(url.path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC)
        guard fd>=0 else{return nil}
        let file=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer {try? file.close()}
        var info=stat()
        guard fstat(fd,&info)==0,info.st_uid==getuid(),info.st_mode & S_IFMT == S_IFREG,
              info.st_size>0,info.st_size<=32768,
              let bytes=try? file.read(upToCount:32769),bytes.count==info.st_size,
              let value=try? JSONDecoder().decode(Self.self,from:bytes),
              (0...90).contains(date.timeIntervalSince(value.fetchedAt)),
              let used=value.current?.usedPercent,(0...100).contains(used),
              value.remaining(at:date) != nil else{return nil}
        return value
    }
    static func resetText(_ window:IslandQuotaWindow?)->String {
        guard let reset=window?.resetsAt,reset.isFinite else{return "重置时间待更新"}
        let format=DateFormatter();format.locale=Locale(identifier:"zh_CN");format.timeZone=TimeZone(identifier:"Asia/Shanghai");format.dateFormat="MM/dd HH:mm"
        return format.string(from:Date(timeIntervalSince1970:reset))+" 重置"
    }
    func help(at date:Date)->String {
        bucket.windows.map{window in
            guard !window.expired(at:date),(0...180).contains(date.timeIntervalSince(fetchedAt)),
                  let remaining=window.remaining else{return window.label+" · 等待更新"}
            return window.label+" · 剩余 \(remaining)% · "+Self.resetText(window)
        }.joined(separator:"\n")+"\n重置时间按北京时间显示"
    }
}
extension IslandStore {
    func refreshWidgetQuota(){
        guard !displaySleeping,!readingWidgetQuota else{return}
        #if CODEX_ISLAND_CHECKS
        guard !previewOnly || quotaWidgetForChecks != nil else{return}
        let url=quotaWidgetForChecks ?? IslandQuotaSnapshot.widgetURL
        #else
        guard !previewOnly else{return}
        let url=IslandQuotaSnapshot.widgetURL
        #endif
        readingWidgetQuota=true
        DispatchQueue.global(qos:.utility).async { [weak self] in
            let result=IslandQuotaSnapshot.fromWidget(url)
            DispatchQueue.main.async {
                guard let self else{return}
                self.readingWidgetQuota=false
                guard !self.displaySleeping else{return}
                let now=Date()
                guard let result,(0...90).contains(now.timeIntervalSince(result.fetchedAt)),result.remaining(at:now) != nil else{
                    if !self.backendReady {self.nextQuotaRead=now.addingTimeInterval(15)}
                    return
                }
                // Never overwrite a newer live response or export this cache back to its producer.
                if let current=self.quota,current.remaining(at:now) != nil,current.fetchedAt>=result.fetchedAt {return}
                self.quota=result
                self.quotaError=""
            }
        }
    }
    func refreshQuota(force:Bool=false){
        guard !displaySleeping,!readingQuota,force || Date()>=nextQuotaRead else{return}
        nextQuotaRead=Date().addingTimeInterval(60)
        guard backendReady else{refreshWidgetQuota();return}
        readingQuota=true
        backend.rpc("account/rateLimits/read",[:],timeout:30){[weak self] result in
            guard let self=self else{return};self.readingQuota=false
            guard !self.displaySleeping else{return}
            if case .success(let value)=result,let snapshot=IslandQuotaSnapshot.decode(value),snapshot.remaining(at:Date()) != nil {
                if let current=self.quota,current.remaining(at:Date()) != nil,current.fetchedAt>snapshot.fetchedAt {return}
                self.quota=snapshot;self.quotaError=""
                if !self.previewOnly {SharedQuotaExport.save(snapshot)}
            } else {
                if case .failure(let error)=result {self.quotaError=error.message}
                else {self.quotaError="额度数据待更新"}
                self.refreshWidgetQuota()
            }
        }
    }
}

enum SharedQuotaExport {
    private static let writer=DispatchQueue(label:"island.shared-quota",qos:.utility)
    static func save(_ snapshot:IslandQuotaSnapshot){
        writer.async {
            let file=BackgroundConnection.activationURL.deletingLastPathComponent().appendingPathComponent("shared-quota.json")
            guard let data=try? JSONEncoder().encode(snapshot) else{return}
            do {
                try data.write(to:file,options:.atomic)
                try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
                DistributedNotificationCenter.default().postNotificationName(NSNotification.Name("local.mac.codexisland.quota-updated"),object:nil,userInfo:nil,deliverImmediately:true)
            } catch {}
        }
    }
}

struct QuotaHeader:View,Equatable {
    var snapshot:IslandQuotaSnapshot?
    var active:Bool
    var expanded:Bool
    var error:String = ""
    var compact=false
    var sourceLabel:String?=nil
    var narrow=false
    private func remainingLabel(_ remaining:Int?)->String {
        let prefix=sourceLabel.map{$0+" "} ?? ""
        if narrow {return prefix+(remaining.map{"余 \($0)%"} ?? (error.isEmpty ? "待更新":"失败"))}
        guard let remaining else{return prefix+(error.isEmpty ? "额度待更新":"额度读取失败")}
        let scope=sourceLabel == nil ? "":"额度 · "
        return prefix+scope+"剩余 \(remaining)%"
    }
    private func details(at date:Date)->String {
        let prefix=sourceLabel.map{$0+" 额度\n"} ?? ""
        return prefix+(snapshot?.help(at:date) ?? (error.isEmpty ? "等待后台额度数据；不会估算剩余额度":error))
    }
    var body:some View {
        if expanded && snapshot != nil {
            TimelineView(.periodic(from:.now,by:30)){context in
                content(at:context.date)
            }
        } else {
            content(at:.now)
        }
    }
    private func content(at date:Date)->some View {
        let remaining=snapshot?.remaining(at:date)
        let color=remaining.map{$0<=10 ? Color.red:$0<=25 ? Color.orange:Color(red:0.12,green:0.66,blue:0.36)} ?? Color.gray
        return HStack(spacing:narrow ? 3:6){
            QuotaRing(remaining:remaining,timeFraction:remaining == nil ? nil:snapshot?.current?.timeFraction(at:date),color:color,active:active,expanded:expanded)
                .frame(width:22,height:22)
            Text(remainingLabel(remaining)).foregroundStyle(remaining==nil ? Color.gray:color)
                .accessibilityIdentifier("island-quota-remaining")
            if !compact,remaining != nil,snapshot?.current?.resetsAt != nil {
                Text(IslandQuotaSnapshot.resetText(snapshot?.current)).foregroundStyle(ChatAppearance.secondaryInk)
                    .accessibilityIdentifier("island-quota-reset")
            }
        }.font(.system(size:10)).monospacedDigit().lineLimit(1).fixedSize()
            .help(details(at:date))
            .padding(.leading,narrow ? 0:3)
    }
}
struct QuotaRing:View {
    var remaining:Int?
    var timeFraction:Double?
    var color:Color
    var active:Bool
    var expanded:Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    static func countdownRGB(_ stored:Any?)->Int {
        guard let value=stored as? NSNumber,(0...0xFFFFFF).contains(value.intValue) else{return 0}
        return value.intValue // Black (0) is a valid saved colour, not a missing preference.
    }
    private static var countdownColor:Color {
        let rgb=countdownRGB(UserDefaults(suiteName:"local.codex.quota-widget")?.object(forKey:"countdownRingRGB"))
        return Color(red:Double((rgb>>16)&255)/255,green:Double((rgb>>8)&255)/255,blue:Double(rgb&255)/255)
    }
    // Same 1.6-second rotate/pause/shrink/rebound curve as Codex 额度环.
    static func motion(at time:Double)->(angle:Double,scale:Double) {
        let t=time.truncatingRemainder(dividingBy:1.6)
        func smooth(_ x:Double)->Double {let x=max(0,min(1,x));return x*x*x*(x*(x*6-15)+10)}
        var scale=1.0
        if t>=1.03 && t<1.21 {scale=1-0.30*smooth((t-1.03)/0.18)}
        else if t>=1.21 && t<1.43 {scale=0.70+0.36*smooth((t-1.21)/0.22)}
        else if t>=1.43 {scale=1.06-0.06*smooth((t-1.43)/0.17)}
        return (smooth(t/0.85)*360,scale)
    }
    var body:some View {
        ZStack {
            Circle().stroke(Color.gray.opacity(0.12),lineWidth:1.2)
            Circle().trim(from:0,to:timeFraction ?? 0).stroke(Self.countdownColor,lineWidth:1.2).rotationEffect(.degrees(-90))
            Circle().stroke(color.opacity(0.15),lineWidth:1.6).padding(3.4)
            Circle().trim(from:0,to:Double(remaining ?? 0)/100).stroke(color,lineWidth:1.6).rotationEffect(.degrees(-90)).padding(3.4)
            if active {QuotaMotionLayer(color:NSColor(color),running:expanded && !reduceMotion).frame(width:7,height:7)}
            else {Circle().fill(color).frame(width:2.5,height:2.5)}
        }.padding(1).accessibilityHidden(true)
    }
}
// Core Animation owns the repeating motion. No per-frame SwiftUI publication or
// relayout of the transcript is needed to animate this seven-point indicator.
struct QuotaMotionLayer:NSViewRepresentable {
    var color:NSColor
    var running:Bool
    func makeNSView(context:Context)->QuotaMotionView {QuotaMotionView()}
    func updateNSView(_ view:QuotaMotionView,context:Context){view.update(color:color,running:running)}
}
final class QuotaMotionView:NSView {
    let triangle=CAShapeLayer()
    override init(frame:NSRect){super.init(frame:frame);wantsLayer=true;layer?.addSublayer(triangle)}
    required init?(coder:NSCoder){fatalError("init(coder:) has not been implemented")}
    override func layout(){
        super.layout();CATransaction.begin();CATransaction.setDisableActions(true)
        triangle.bounds=CGRect(origin:.zero,size:bounds.size);triangle.position=CGPoint(x:bounds.midX,y:bounds.midY)
        triangle.path=RoundedQuotaTriangle().path(in:triangle.bounds).cgPath;CATransaction.commit()
    }
    func update(color:NSColor,running:Bool){
        CATransaction.begin();CATransaction.setDisableActions(true);triangle.fillColor=color.cgColor;CATransaction.commit()
        if !running {triangle.removeAnimation(forKey:"activity");return}
        guard triangle.animation(forKey:"activity")==nil else{return}
        let steps=96
        let rotation=CAKeyframeAnimation(keyPath:"transform.rotation.z"),scale=CAKeyframeAnimation(keyPath:"transform.scale")
        rotation.values=(0...steps).map{index in (index==steps ? 360:QuotaRing.motion(at:Double(index)*1.6/Double(steps)).angle)*Double.pi/180}
        scale.values=(0...steps).map{index in index==steps ? 1:QuotaRing.motion(at:Double(index)*1.6/Double(steps)).scale}
        for animation in [rotation,scale] {animation.duration=1.6;animation.calculationMode = .linear}
        let group=CAAnimationGroup();group.animations=[rotation,scale];group.duration=1.6;group.repeatCount = .infinity
        group.beginTime=floor(CACurrentMediaTime()/1.6)*1.6
        triangle.add(group,forKey:"activity")
    }
}
struct RoundedQuotaTriangle:Shape {
    func path(in rect:CGRect)->Path {
        let radius=min(rect.width,rect.height)/2
        let vertices=(0..<3).map{i in CGPoint(x:rect.midX+cos(Double(i)*2*Double.pi/3)*radius,y:rect.midY+sin(Double(i)*2*Double.pi/3)*radius)}
        func mix(_ a:CGPoint,_ b:CGPoint,_ t:CGFloat)->CGPoint{CGPoint(x:a.x+(b.x-a.x)*t,y:a.y+(b.y-a.y)*t)}
        return Path{p in for i in 0..<3 {
            let v=vertices[i],entry=mix(v,vertices[(i+2)%3],0.16),exit=mix(v,vertices[(i+1)%3],0.16)
            if i==0 {p.move(to:entry)} else {p.addLine(to:entry)}
            p.addQuadCurve(to:exit,control:v)
        };p.closeSubpath()}
    }
}
