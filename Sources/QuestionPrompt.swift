import AppKit
import SwiftUI
import Combine

enum ConfirmationPlacement {
    static func available(in area:NSRect,anchor:NSRect,avoiding windows:[NSRect])->NSRect {
        let top=min(area.maxY,anchor.isEmpty ? area.maxY:anchor.minY)-5
        let bounds=NSRect(x:area.minX,y:area.minY,width:area.width,height:max(1,top-area.minY))
        let target=anchor.isEmpty ? bounds.midX:anchor.midX
        func aligned(_ region:NSRect)->NSRect {
            let width=min(440,region.width)
            let x=min(max(region.minX,(target-width/2).rounded()),region.maxX-width)
            return NSRect(x:x,y:region.minY,width:width,height:region.height)
        }
        var regions=[bounds]
        for window in windows where window.intersects(bounds) {
            let obstacle=window.insetBy(dx:-8,dy:-8)
            regions=regions.flatMap{region -> [NSRect] in
                let blocked=region.intersection(obstacle)
                if blocked.isNull {return [region]}
                return [
                    NSRect(x:blocked.maxX,y:region.minY,width:region.maxX-blocked.maxX,height:region.height),
                    NSRect(x:region.minX,y:region.minY,width:blocked.minX-region.minX,height:region.height),
                    NSRect(x:region.minX,y:region.minY,width:region.width,height:blocked.minY-region.minY),
                    NSRect(x:region.minX,y:blocked.maxY,width:region.width,height:region.maxY-blocked.maxY)
                ].filter{$0.width>=min(274,bounds.width) && $0.height>=110}
            }
        }
        func score(_ rect:NSRect)->CGFloat {
            min(rect.width,440)*min(rect.height,720)-abs(rect.midX-target)*12
        }
        if let best=regions.map(aligned).max(by:{score($0)<score($1)}) {return best}
        // A maximized chat can occupy the entire display. Leave the composer
        // clear and limit overlap to a scrollable strip at the upper edge.
        let size=NSSize(width:min(340,bounds.width),height:min(182,bounds.height))
        return NSRect(x:bounds.maxX-size.width,y:bounds.maxY-size.height,width:size.width,height:size.height)
    }
}

private final class ConfirmationDocument:NSView {
    override var isFlipped:Bool {true}
    override func acceptsFirstMouse(for event:NSEvent?)->Bool {true}
}

private struct ConfirmationHeight:PreferenceKey {
    static let defaultValue:CGFloat=0
    static func reduce(value:inout CGFloat,nextValue:()->CGFloat){value=max(value,nextValue())}
}

private struct ConfirmationRow:Equatable {
    let question:IslandQuestion
    let source:String
    let detail:String
    let enabled:Bool
    let busy:Bool
    let status:String
    let width:CGFloat
    let bodyLimit:CGFloat
}

private struct ConfirmationCard:View {
    let row:ConfirmationRow
    let submit:(String)->Void
    let submitForm:([String:String])->Void
    let open:()->Void
    let measure:(CGFloat)->Void
    var body:some View {
        QuestionCard(question:row.question,enabled:row.enabled,busy:row.busy,error:row.status,
                     submit:submit,dismiss:nil,openOriginal:open,maximumQuestionHeight:row.bodyLimit,
                     contentWidth:row.width-28,submitForm:submitForm,
                     sourceTitle:row.source,sourceDetail:row.detail)
            .frame(width:row.width).fixedSize(horizontal:false,vertical:true)
            .background(GeometryReader{proxy in
                Color.clear.preference(key:ConfirmationHeight.self,value:proxy.size.height)
            })
            .onPreferenceChange(ConfirmationHeight.self,perform:measure)
    }
}

// A card owns the same NSHostingView (including its field editor and SwiftUI
// state) until that specific request retires. Order and scrolling are native.
final class QuestionPromptController {
    let panel:IslandPanel
    let scroll=NSScrollView()
    private let document=ConfirmationDocument()
    private let store:IslandStore
    private let area:()->NSRect
    private let anchor:()->NSRect
    private let avoiding:()->[NSRect]
    private let open:(IslandQuestion)->Void
    private let ordersWindows:Bool
    var beforePresent:(()->Void)?
    var silenced=false {
        didSet {
            if silenced {panel.orderOut(nil)}
            else if oldValue {scheduleSync()}
        }
    }
    var canPresent:Bool {!silenced && !store.displaySleeping && !ids.isEmpty}
    private var observation:AnyCancellable?
    private var scheduled=false
    private var needsLayout=false
    private var cards:[String:HoverHost<ConfirmationCard>]=[:]
    private var heights:[String:CGFloat]=[:]
    private var region=NSRect.zero
    private var gutter:CGFloat=0
    private var cardWidth:CGFloat {max(1,region.width-gutter)}
    private(set) var ids:[String]=[]
    private var lastPress:(point:NSPoint,time:TimeInterval)?
    private var movedSincePress=false

    init(store:IslandStore,area:@escaping()->NSRect,anchor:@escaping()->NSRect,
         avoiding:@escaping()->[NSRect]={[]},ordersWindows:Bool=true,open:@escaping(IslandQuestion)->Void) {
        self.store=store;self.area=area;self.anchor=anchor;self.avoiding=avoiding
        self.open=open;self.ordersWindows=ordersWindows
        panel=IslandPanel(contentRect:.zero,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        panel.title="Codex 待确认";panel.isOpaque=false;panel.backgroundColor = .clear
        panel.level=NSWindow.Level(rawValue:NSWindow.Level.statusBar.rawValue+1)
        panel.collectionBehavior=IslandPanel.overlayBehavior;panel.hidesOnDeactivate=false
        panel.isReleasedWhenClosed=false;panel.becomesKeyOnlyIfNeeded=true
        panel.animationBehavior = .none;panel.hasShadow=true;panel.isMovable=false
        scroll.hasVerticalScroller=true;scroll.scrollerStyle = .overlay;scroll.autohidesScrollers=true
        scroll.drawsBackground=false;scroll.documentView=document
        scroll.verticalScrollElasticity = .none
        panel.contentView=scroll
        observation=store.objectWillChange.sink{[weak self] _ in self?.scheduleSync()}
    }
    deinit {panel.orderOut(nil)}
    func presentPending(){scheduleSync()}
    func connectionLost(){scheduleSync()}
    func reposition(){synchronize()}
    func cardView(_ id:String)->NSView? {cards[id]}
    func interceptPress(_ event:NSEvent)->Bool {
        guard event.window === panel,event.type == .leftMouseDown else{return false}
        let point=panel.convertPoint(toScreen:event.locationInWindow)
        if let lastPress,movedSincePress,event.timestamp-lastPress.time<=NSEvent.doubleClickInterval,
           hypot(point.x-lastPress.point.x,point.y-lastPress.point.y)<8 {return true}
        lastPress=(point,event.timestamp);movedSincePress=false
        return false
    }
    private func scheduleSync(){
        guard !scheduled else{return}
        scheduled=true
        DispatchQueue.main.async{[weak self] in
            guard let self else{return}
            self.scheduled=false;self.synchronize()
        }
    }
    func synchronize(force:Bool=false){
        let pending=store.confirmationQuestions
        if pending.isEmpty {
            if !ids.isEmpty {
                movedSincePress=true
                cards.values.forEach{$0.removeFromSuperview()}
                for id in ids where id.hasPrefix("async:") {store.traceQuestion("card_removed",id)}
                cards=[:];heights=[:];ids=[]
                document.frame = .zero;gutter=0
                panel.orderOut(nil)
            }
            return
        }
        let bounds=area()
        guard !bounds.isEmpty else{return}
        let nextRegion=ConfirmationPlacement.available(in:bounds,anchor:anchor(),avoiding:avoiding())
        var dirty=region != nextRegion || needsLayout
        needsLayout=false
        region=nextRegion
        let byID=Dictionary(pending.map{($0.id,$0)},uniquingKeysWith:{first,_ in first})
        let kept=ids.filter{byID[$0] != nil}
        for id in ids where byID[id]==nil {
            cards.removeValue(forKey:id)?.removeFromSuperview();heights[id]=nil
            if id.hasPrefix("async:") {store.traceQuestion("card_removed",id)}
            movedSincePress=true;dirty=true
        }
        let arrivals=byID.values.filter{cards[$0.id]==nil}.sorted{a,b in
            if a.timestamp != b.timestamp {return a.timestamp<b.timestamp}
            let left=store.confirmationOrder[a.id] ?? a.rolloutOrdinal
            let right=store.confirmationOrder[b.id] ?? b.rolloutOrdinal
            if left != right {return left<right}
            if a.rolloutQuestionIndex != b.rolloutQuestionIndex {return a.rolloutQuestionIndex<b.rolloutQuestionIndex}
            return a.id<b.id
        }
        ids=kept+arrivals.map(\.id)
        for id in ids {
            guard let question=byID[id] else{continue}
            let row=makeRow(question)
            if cards[id]?.rootView.row==row {continue}
            let card=ConfirmationCard(row:row,submit:{[weak self] answer in
                guard let self,self.store.canAnswerConfirmation(question) else{return}
                self.store.answerQuestion(question,answer:answer)
            },submitForm:{[weak self] inputs in self?.store.answerMcpForm(question,inputs:inputs)},
            open:{[weak self] in self?.open(question)},measure:{[weak self] height in
                guard let self,self.cards[id] != nil,height.isFinite,height>0,self.heights[id] != ceil(height) else{return}
                self.heights[id]=ceil(height)
                // setFrame can synchronously deliver another preference.
                // Coalesce on the next run-loop turn, never recurse into sizing.
                self.needsLayout=true
                self.scheduleSync()
            })
            let host:HoverHost<ConfirmationCard>
            if let existing=cards[id] {host=existing;host.rootView=card}
            else {
                host=HoverHost(rootView:card);host.sizingOptions=[]
                cards[id]=host;document.addSubview(host)
            }
            host.setFrameSize(NSSize(width:row.width,height:heights[id] ?? 140))
            host.layoutSubtreeIfNeeded()
            dirty=true
        }
        if dirty || needsLayout {needsLayout=false;layoutCards()}
        if !canPresent {
            if panel.isVisible {panel.orderOut(nil)}
        } else if ordersWindows && (force || !panel.isVisible || !panel.isOnActiveSpace) {
            beforePresent?()
            if canPresent {panel.orderFrontRegardless()}
        }
    }
    private func makeRow(_ question:IslandQuestion)->ConfirmationRow {
        let chat=store.chats.first{$0.id==question.threadID}
        let request=question.requestID.flatMap{store.liveRequests[$0] ?? store.parkedRequests.values.first(where:{$0.questions.contains(question)})}
        let kind:String
        switch request?.method {
        case "item/commandExecution/requestApproval":kind="命令确认"
        case "item/fileChange/requestApproval":kind="文件更改"
        case "item/permissions/requestApproval":kind="权限确认"
        case "mcpServer/elicitation/request":kind="工具请求"
        default:kind=question.readOnly ? "请在 Codex 处理":"需要回复"
        }
        let detail=[chat?.project,kind].compactMap{$0}.filter{!$0.isEmpty}.joined(separator:" · ")
        let busy=store.confirmationBusy(question)
        return ConfirmationRow(question:question,source:chat?.title ?? "Codex · "+String(question.threadID.suffix(12)),
                               detail:detail,enabled:store.canAnswerConfirmation(question) && !busy,
                               busy:busy,status:store.confirmationStatus(question),width:cardWidth,
                               bodyLimit:min(360,max(124,region.height-154)))
    }
    private func layoutCards(){
        guard !ids.isEmpty,!region.isEmpty else{return}
        var y:CGFloat=0
        for id in ids {
            guard let card=cards[id] else{continue}
            let frame=NSRect(x:0,y:y,width:cardWidth,height:heights[id] ?? 140)
            if card.frame != frame {
                if card.frame.minY != frame.minY {movedSincePress=true}
                card.frame=frame
            }
            y=frame.maxY+8
        }
        let total=max(1,y-8),height=min(total,region.height)
        let frame=NSRect(x:region.minX,y:region.maxY-height,width:region.width,height:height)
        let offset=scroll.contentView.bounds.minY
        if panel.frame != frame {panel.setFrame(frame,display:ordersWindows)}
        document.setFrameSize(NSSize(width:cardWidth,height:total))
        scroll.layoutSubtreeIfNeeded()
        // When “Always show scroll bars” is set, AppKit may choose a legacy
        // scroller even if overlay was requested. Reflow to the real clip width.
        let inset=max(0,scroll.bounds.width-scroll.contentView.bounds.width)
        if gutter != inset {gutter=inset;needsLayout=true;scheduleSync()}
        scroll.contentView.scroll(to:NSPoint(x:0,y:min(max(0,offset),total-height)))
        scroll.reflectScrolledClipView(scroll.contentView)
    }
}
