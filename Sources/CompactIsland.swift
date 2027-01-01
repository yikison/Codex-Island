import AppKit
import SwiftUI

extension IslandStore {
    var workingCount:Int {
        let waiting=Set((backendReady ? automaticQuestions:confirmationQuestions).map(\.threadID))
        // Activity text describes a phase, not whether the task is still active.
        return chats.filter{$0.active && SessionReader.visibleRecently($0) && !waiting.contains($0.id)}.count
    }
    var compactFaceState:IslandFaceState {
        if questionCount>0 {return .waiting}
        if workingCount>0 || sending || creatingChat {return .working}
        if loadingChats || chatReadFailureVisible {return .loading}
        return .sleeping
    }
}

enum CompactSignal:Equatable {
    case pending(Int),running(Int),failed,offline,completed,loading,idle
    var code:String {
        switch self {
        case .pending:return "pending"
        case .running:return "running"
        case .failed:return "failed"
        case .offline:return "offline"
        case .completed:return "completed"
        case .loading:return "loading"
        case .idle:return "idle"
        }
    }
    var label:String {
        switch self {
        case .pending(let count):return "待确认 · \(count)"
        case .running(let count):return "运行中 · \(count)"
        case .failed:return "任务或读取异常"
        case .offline:return "Codex 只读，暂时无法发送或回复确认"
        case .completed:return "任务已完成"
        case .loading:return "正在读取任务"
        case .idle:return "空闲"
        }
    }
}

extension IslandStore {
    var compactFailureSources:[String] {
        var sources:[String]=[]
        if compactThreadFailures.values.contains(where:{$0.contains(.system)}) {sources.append("thread_system_error")}
        if compactThreadFailures.values.contains(where:{$0.contains(.turn)}) {sources.append("turn_failed")}
        if chatReadFailureVisible {sources.append("chat_read")}
        if confirmationReceiptError {sources.append("confirmation_receipt")}
        if confirmationTrackingError {sources.append("confirmation_tracking")}
        return sources
    }
    var compactSignal:CompactSignal {
        let count=questionCount
        if count>0 {return .pending(count)}
        if chatReadFailureVisible || !compactThreadFailures.isEmpty || confirmationTrackingNotice != nil {return .failed}
        if loadingChats {return .loading}
        let running=workingCount
        if running>0 || sending || creatingChat {return .running(max(running,1))}
        if !backendReady {return .offline}
        if let notice=confirmationCompletion,
           chats.contains(where:{$0.id==notice.threadID && !$0.active && $0.finishedAt==notice.finishedAt && $0.state=="已完成"}) {
            return .completed
        }
        return .idle
    }
}

private struct CompactSignalView:View {
    let signal:CompactSignal
    var body:some View {
        switch signal {
        case .pending(let count):lamp(.yellow,String(count))
        case .running(let count):lamp(.green,String(count))
        case .failed:Image(systemName:"exclamationmark.circle.fill").foregroundStyle(.red)
        case .offline:Image(systemName:"exclamationmark.bubble").font(.system(size:13,weight:.medium)).foregroundStyle(ChatAppearance.secondaryInk)
        case .loading:Text("…").foregroundStyle(ChatAppearance.secondaryInk)
        case .completed,.idle:lamp(ChatAppearance.tertiaryInk,"0")
        }
    }
    private func lamp(_ color:Color,_ text:String)->some View {
        VStack(spacing:2) {
            Circle().fill(color).frame(width:7,height:7)
            Text(text).font(.system(size:10,weight:.semibold,design:.rounded)).monospacedDigit()
                .foregroundStyle(ChatAppearance.ink).lineLimit(1).minimumScaleFactor(0.75)
        }
    }
}

struct CompactIslandGeometry:Equatable {
    enum Target {case tasks,face}
    let frame:NSRect
    let controlHeight:CGFloat
    let cameraWidth:CGFloat
    static let controlWidth=CompactIslandPlacement.controlWidth
    static let single=CompactIslandGeometry(frame:NSRect(x:0,y:0,width:96,height:24),controlHeight:24,cameraWidth:0)

    init(frame:NSRect,controlHeight:CGFloat,cameraWidth:CGFloat) {
        self.frame=frame;self.controlHeight=controlHeight;self.cameraWidth=cameraWidth
    }

    init(_ placement:CompactIslandPlacement,quotaVisible:Bool=false) {
        // Keep the camera centered and reserve a separate slot on each side.
        let extra:CGFloat = quotaVisible && placement.cameraWidth>0 ? Self.controlWidth:0
        self.init(frame:placement.frame.insetBy(dx:-extra,dy:0),controlHeight:placement.controlHeight,cameraWidth:placement.cameraWidth)
    }

    func displayFrame(hovered:Bool)->NSRect {
        hovered ? NSRect(x:frame.minX,y:frame.minY-6,width:frame.width,height:frame.height+6):frame
    }

    var hoverFrame:NSRect {
        guard cameraWidth>0 else{return frame}
        let camera=NSRect(x:frame.midX-cameraWidth/2,y:frame.maxY-controlHeight-6,width:cameraWidth,height:controlHeight+6)
        return frame.union(camera)
    }
    func target(at point:NSPoint,hovered:Bool)->Target? {
        guard IslandGeometry.compactContains(point,in:displayFrame(hovered:hovered)) else{return nil}
        let width=Self.controlWidth
        let face=NSRect(x:frame.maxX-width,y:frame.maxY-controlHeight,width:width,height:controlHeight)
        return IslandGeometry.compactContains(point,in:face) ? .face:.tasks
    }
}

extension IslandGeometry {
    static func compact(screen:NSRect,visible:NSRect,safeTop:CGFloat,leftArea:NSRect?,rightArea:NSRect?)->CompactIslandGeometry {
        CompactIslandGeometry(.layout(screen:screen,visible:visible,safeTop:safeTop,leftArea:leftArea,rightArea:rightArea))
    }
}

struct CompactIslandShape:Shape {
    func path(in rect:CGRect)->Path {
        let geometry=IslandMorphGeometry(anchor:rect,destination:rect)
        let flip=CGAffineTransform(a:1,b:0,c:0,d:-1,tx:0,ty:rect.minY+rect.maxY)
        return Path(geometry.path(progress:0,in:.zero)).applying(flip)
    }
}

final class PendingMenuState:ObservableObject {
    @Published var paused=true
}

struct CompactQuotaRing:View {
    let window:IslandQuotaWindow
    let fetchedAt:Date
    @AppStorage("islandQuotaColor") private var palette="mint"
    @Environment(\.colorScheme) private var scheme
    private var tint:Color {
        let light=scheme == .light
        switch palette {
        case "sky":return light ? .blue:.cyan
        case "amber":return light ? Color(red:0.74,green:0.42,blue:0):.yellow
        case "rose":return light ? .pink:Color(red:1,green:0.52,blue:0.65)
        case "white":return light ? .black:.white
        default:return light ? Color(red:0,green:0.52,blue:0.41):.mint
        }
    }
    var inner:IslandQuotaWindow? = nil
    var scale:CGFloat = 1
    private var updates:[Date] {
        let expiry=fetchedAt.addingTimeInterval(181)
        let resets=[window.resetsAt,inner?.resetsAt].compactMap{$0}.filter{$0.isFinite}
            .map(Date.init(timeIntervalSince1970:)).filter{$0>fetchedAt && $0<expiry}
        return [fetchedAt]+resets.sorted()+[expiry]
    }
    private func remaining(_ item:IslandQuotaWindow?,at now:Date)->Int? {
        guard let item,(0...180).contains(now.timeIntervalSince(fetchedAt)),!item.expired(at:now),
              (0...100).contains(item.usedPercent ?? -1) else{return nil}
        return item.remaining
    }
    private func description(_ item:IslandQuotaWindow,_ value:Int?)->String {
        item.label+(value.map{"剩余 \($0)%"} ?? "额度暂不可用")
    }
    private func ring(_ value:Int?,diameter:CGFloat,color:Color)->some View {
        ZStack {
            Circle().stroke(ChatAppearance.ink.opacity(0.16),lineWidth:1.8*scale)
            if let value,value>0 {
                Circle().trim(from:0,to:CGFloat(value)/100)
                    .stroke(color,style:StrokeStyle(lineWidth:1.8*scale,lineCap:.round))
                    .rotationEffect(.degrees(-90))
            }
        }.frame(width:diameter*scale,height:diameter*scale)
    }
    var body:some View {
        TimelineView(.explicit(updates)) { context in
            let now=max(context.date,Date())
            let value=remaining(window,at:now)
            let second=remaining(inner,at:now)
            let label=description(window,value)+(inner.map{"，"+description($0,second)} ?? "")
            ZStack {
                ring(value,diameter:inner == nil ? 18:21,color:tint)
                if inner != nil {ring(second,diameter:15,color:scheme == .dark ? .white.opacity(0.82):.black.opacity(0.62))}
                Text(value.map{String($0)} ?? "–")
                    .font(.system(size:(inner == nil ? 10:8)*scale,weight:.semibold,design:.rounded))
                    .monospacedDigit().foregroundStyle(ChatAppearance.ink)
                    .lineLimit(1).minimumScaleFactor(0.68).frame(width:(inner == nil ? 16:12)*scale)
            }.frame(width:24*scale,height:24*scale)
                .accessibilityElement(children:.ignore).accessibilityLabel(label).help(label)
        }
    }
}

struct BadgeView:View {
    @AppStorage("islandQuotaVisible") private var quotaVisible=false
    @AppStorage("islandQuotaSplit") private var quotaSplit=false
    @AppStorage("islandContinuousWorkingAnimation") private var continuousWorkingAnimation=false
    @ObservedObject var pendingMenu=PendingMenuState()
    @ObservedObject var store:IslandStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var geometry:CompactIslandGeometry = .single
    var open:()->Void={}
    var revealPending:()->Void={}
    var revealVoice:()->Void={}
    @State private var greeting=0
    @State private var reaction=Reaction.wink
    @State private var sequence=0
    @State private var nextReaction=[String:Int]()
    private func greet(_ signal:CompactSignal){
        let choices=Reaction.choices(signal)
        guard !choices.isEmpty else{return}
        let index=nextReaction[signal.code,default:0]
        reaction=choices[index]
        nextReaction[signal.code]=(index+1)%choices.count
        sequence &+= 1
        greeting=1
    }
    var body:some View {
        let signal=store.compactSignal
        let failureLabel=[store.compactThreadFailures.isEmpty ? nil:"Codex 任务异常",
                          store.chatReadFailureVisible ? "对话读取异常":nil].compactMap{$0}.joined(separator:"，")
        let label=signal == .failed ? (failureLabel.isEmpty ? "确认记录异常":failureLabel):signal.label
        let signalLabel=label+(store.confirmationTrackingNotice.map{"，"+$0} ?? "") +
            (!store.backendReady && signal != .offline ? "，Codex 发送未连接":"")
        let face=store.compactFaceState
        let activeVoice=store.liveVoiceActive && face != .waiting
        let fits=geometry.frame.width-geometry.cameraWidth >= CompactIslandGeometry.controlWidth*4
        let quota=quotaVisible && fits ? store.quota:nil
        let weekly=quota?.bucket.windows.first{$0.windowDurationMins==10080}
        let short=quota?.bucket.windows.first{$0.windowDurationMins==300}
        ZStack(alignment:.topLeading) {
                CompactIslandShape().fill(ChatAppearance.canvas).allowsHitTesting(false)
                // The entire body opens the full panel. The
                // independent face button above it handles greetings and pending questions.
                Button(action:open){Color.clear.frame(maxWidth:.infinity,maxHeight:.infinity).contentShape(Rectangle())}.buttonStyle(.plain).accessibilityLabel("打开任务与聊天，整个灵动岛主体")
                HStack(spacing:0) {
                    Button(action:open) {
                        CompactSignalView(signal:signal)
                            .frame(width:CompactIslandGeometry.controlWidth,height:geometry.controlHeight)
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityIdentifier("island-open-tasks")
                        .accessibilityLabel("打开任务与聊天，"+signalLabel)
                        .help(store.confirmationQuestions.isEmpty ? signalLabel : signalLabel+"，点击右侧小人重看待确认")
                        .contextMenu {
                            if !store.confirmationQuestions.isEmpty {
                                Button("重看待确认",action:revealPending)

                            }
                        }
                    if geometry.cameraWidth==0 {Spacer(minLength:0).allowsHitTesting(false)}
                    if let quota,let first=(quotaSplit ? short ?? weekly : weekly ?? short) {
                        CompactQuotaRing(window:first,fetchedAt:quota.fetchedAt,inner:quotaSplit || weekly == nil ? nil:short).onTapGesture(perform:open)
                    }
                    if geometry.cameraWidth>0 {Spacer(minLength:geometry.cameraWidth).allowsHitTesting(false)}
                    if quotaSplit,let quota,short != nil,let weekly {
                        CompactQuotaRing(window:weekly,fetchedAt:quota.fetchedAt).onTapGesture(perform:open)
                    }
                    if geometry.cameraWidth==0 {Spacer(minLength:0).allowsHitTesting(false)}
                    Button {
                        if face == .waiting { revealPending() }
                        else if activeVoice { revealVoice() }
                        else { greet(signal) }
                    } label: {
                        ZStack {
                            if activeVoice {
                                // Existing voice has its own panel; a static return glyph
                                // avoids running unrelated face/reaction layers behind it.
                                Image(systemName:"waveform").font(.system(size:14,weight:.medium)).foregroundStyle(ChatAppearance.ink)
                            } else {
                                let smiling = greeting != 0 && face != .waiting && !store.liveVoiceActive
                                IslandFace(state:face,animated:IslandIdlePowerPolicy.compactAnimation(working:face == .working,hovered:store.compactHovered,continuousWorking:continuousWorkingAnimation,expanded:store.expanded,sleeping:store.displaySleeping || store.liveVoiceActive,reducedMotion:reduceMotion,smiling:smiling))
                                    .opacity(smiling ? 0:1)
                                if smiling {
                                    ReactionFace(kind:reaction,phase:greeting,still:reduceMotion)
                                        .scaleEffect(min(1,geometry.controlHeight/36))
                                        .transition(.opacity)
                                }
                            }
                        }
                        .frame(width:CompactIslandGeometry.controlWidth,height:geometry.controlHeight)
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    .accessibilityLabel(face == .waiting ? "查看未回答的问题":activeVoice ? "返回正在进行的语音":"打个招呼")
                    .help(face == .waiting ? "查看未回答的问题":activeVoice ? "返回正在进行的语音":"点一下打招呼")
                    .onChange(of:signal.code){ _ in greeting=0;sequence &+= 1 }
                    .onChange(of:store.displaySleeping){ sleeping in if sleeping {greeting=0;sequence &+= 1} }
                    .onChange(of:store.liveVoiceActive){ _ in greeting=0;sequence &+= 1 }
                    .task(id:sequence) {
                        guard greeting != 0 else{return}
                        do {
                            for (delay,next) in [(100,2),(185,3),(170,4),(160,5),(120,0)] {
                                try await Task.sleep(nanoseconds:UInt64(delay)*1_000_000)
                                try Task.checkCancellation()
                                greeting=next
                            }
                        } catch { }
                    }
                }
            }.frame(width:geometry.frame.width,height:geometry.displayFrame(hovered:store.compactHovered).height,alignment:.top)

    }
}


private enum Reaction:Int,CaseIterable {
    case wink,yawn,wave,typing,idea,scan,ponder,stars,cheer,listen,search,puzzle,concern
    static func choices(_ signal:CompactSignal)->[Reaction] {
        switch signal {
        case .idle:return [.yawn,.wave,.wink]
        case .running:return [.typing,.idea]
        case .loading:return [.scan,.ponder]
        case .completed:return [.stars,.cheer]
        case .offline:return [.listen,.search]
        case .failed:return [.puzzle,.concern]
        case .pending:return []
        }
    }
    var icon:String {
        ["heart.fill","zzz","hand.wave.fill","keyboard","lightbulb.fill","ellipsis","bubble.left","sparkles","star.fill","ear","magnifyingglass","puzzlepiece.fill","exclamationmark"][rawValue]
    }
    var tint:Color {
        switch self {
        case .wink,.wave:return .pink
        case .stars,.cheer,.idea:return .yellow
        case .concern,.puzzle:return .orange
        default:return .cyan
        }
    }
}

private struct ReactionFace:View {
    let kind:Reaction
    let phase:Int
    let still:Bool
    private var beat:Int {still ? 2:phase}
    private var pose:(x:CGFloat,y:CGFloat,tilt:Double) {
        guard !still else{return (0,0,0)}
        let n:CGFloat=[0,0,1,-1,1,0][beat]
        let lift:CGFloat=[0,0,1,0.7,0.4,0][beat]
        switch kind {
        case .wave:return (0,-lift,Double(n)*10)
        case .wink:return (0,-lift,-10*Double(lift))
        case .yawn:return (0,2*lift,8*Double(lift))
        case .typing:return (0,n,0)
        case .idea:return (0,-2*lift,0)
        case .scan,.search:return (2*n,0,0)
        case .ponder,.listen:return (-lift,0,-13*Double(lift))
        case .stars,.cheer:return (0,-2*n,Double(n)*5)
        case .puzzle:return (0,0,Double(n)*12)
        case .concern:return (n,1,0)
        }
    }
    var body:some View {
        let happy = [.wave,.stars,.cheer,.wink,.idea].contains(kind)
        let round = [.yawn,.idea,.search,.puzzle].contains(kind)
        let down = kind == .concern || kind == .puzzle
        let below = kind == .typing
        ZStack {
            HStack(spacing:4) {
                ForEach(0..<2,id:\.self){i in
                    let closed = (kind == .wink && i==0 && beat==2) || (kind == .yawn && beat<4) || (kind == .cheer && beat==3)
                    if kind == .stars && beat != 1 && beat != 5 {
                        Image(systemName:"star.fill").font(.system(size:6)).foregroundStyle(.yellow)
                    } else {
                        Capsule().frame(width:closed ? 4.5:2.8,height:closed ? 1.4:3.8)
                            .rotationEffect(.degrees(down ? (i==0 ? 20:-20):0))
                    }
                }
            }
            if round {
                Circle().stroke(lineWidth:1.3).frame(width:kind == .yawn && beat==3 ? 5:3).offset(y:6)
            } else {
                Path { p in
                    p.move(to:CGPoint(x:8.5,y:13))
                    p.addQuadCurve(to:CGPoint(x:15.5,y:13),control:CGPoint(x:12,y:happy ? 18:down ? 10:13))
                }.stroke(style:StrokeStyle(lineWidth:1.4,lineCap:.round)).frame(width:24,height:16)
            }
        }.foregroundStyle(ChatAppearance.ink)
        .rotationEffect(.degrees(pose.tilt)).offset(x:pose.x,y:pose.y-(below ? 4:0))
        .overlay {
            Image(systemName:kind.icon).font(.system(size:below ? 10:8,weight:.bold))
                .foregroundStyle(kind.tint)
                .scaleEffect(beat==1 ? 0.5:beat==5 ? 0.65:1)
                .rotationEffect(.degrees(kind == .wave ? pose.tilt * -2.5:0))
                .offset(x:below ? 0:kind == .scan ? pose.x:5,
                        y:below ? 10:beat==1 ? -7:beat==4 ? -12:-10)
                .opacity(beat==5 ? 0.2:1)
        }
        .frame(width:24,height:36)
        .animation(still ? nil:.easeInOut(duration:0.105),value:phase)
        .allowsHitTesting(false)
    }
}
