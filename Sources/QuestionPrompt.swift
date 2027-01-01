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
    let draft:QuestionCardDraft
    let generation:UUID
    let submit:(String)->Void
    let submitForm:([String:String])->Void
    let open:()->Void
    let close:()->Void
    let measure:(CGFloat)->Void
    var body:some View {
        QuestionCard(question:row.question,enabled:row.enabled,busy:row.busy,error:row.status,
                     submit:submit,dismiss:close,openOriginal:open,maximumQuestionHeight:row.bodyLimit,
                     contentWidth:row.width-28,submitForm:submitForm,
                     sourceTitle:row.source,sourceDetail:row.detail,draft:draft)
            .frame(width:row.width).fixedSize(horizontal:false,vertical:true)
            .background(GeometryReader{proxy in
                Color.clear.preference(key:ConfirmationHeight.self,value:proxy.size.height)
            })
            .onPreferenceChange(ConfirmationHeight.self,perform:measure)
    }
}

// Keep editors stable across layout updates. Dismissed cards retain only draft data.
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
    private var interrupted=true
    // User-initiated replay is scoped to these cards, never future arrivals.
    private var replay=Set<Identity>()
    private var blocked:Bool { silenced && replay.isEmpty }
    var silenced=false {
        didSet {
            if silenced {
                replay.removeAll()
                interrupted=true
                swipeID=nil;swipeHost=nil;horizontal=false;pressedHost=nil
                panel.orderOut(nil);updateTimer()
            }
            else if oldValue {scheduleSync()}
        }
    }
    var canPresent:Bool {!blocked && !store.displaySleeping && !ids.isEmpty}
    private var observation:AnyCancellable?
    private var scheduled=false
    private var needsLayout=false
    private var reorderOnReveal=false
    private var cards:[String:HoverHost<ConfirmationCard>]=[:]
    private var heights:[String:CGFloat]=[:]
    private var region=NSRect.zero
    private var gutter:CGFloat=0
    private var cardWidth:CGFloat {max(1,region.width-gutter)}
    private(set) var ids:[String]=[]
    private struct Identity:Hashable {
        let thread:String
        let question:String
        init(_ q:IslandQuestion){thread=q.threadID;question=q.id}
    }
    // Presentation only. A transient empty snapshot must not undo dismissal.
    private var hidden=Set<Identity>()
    private var elapsed:[String:TimeInterval]=[:]
    private var timer:Timer?
    private var visibilityObservers:[NSObjectProtocol]=[]
    private var previousTick:TimeInterval=0
    private var monitor:Any?
    private var pauseUntil:[String:TimeInterval]=[:]
    private var pointer:NSPoint?
    private var holdingSpace=false
    private var replacementGuard:(point:NSPoint,until:TimeInterval)?
    private var retired:[Identity]=[]
    private var drafts:[Identity:QuestionCardDraft]=[:]
    private weak var pressedHost:NSView?
    private var swipeID:String?
    private weak var swipeHost:NSView?
    private var dx:CGFloat=0
    private var dy:CGFloat=0
    private var horizontal=false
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
        monitor=NSEvent.addLocalMonitorForEvents(matching:[.scrollWheel,.keyDown]){[weak self] event in
            if event.type == .keyDown {
                if let self,event.window === self.panel,let id=self.editorID {
                    self.protect(id,for:12)
                }
                return event
            }
            return self?.consumeSwipe(event)==true ? nil:event
        }
        observation=store.objectWillChange.sink{[weak self] _ in self?.scheduleSync()}
        visibilityObservers.append(NotificationCenter.default.addObserver(forName:NSWindow.didChangeOcclusionStateNotification,object:panel,queue:.main){[weak self] _ in self?.updateTimer()})
        visibilityObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName:NSWorkspace.activeSpaceDidChangeNotification,object:nil,queue:.main){[weak self] _ in self?.updateTimer()})
    }
    deinit {
        timer?.invalidate()
        for observer in visibilityObservers {NotificationCenter.default.removeObserver(observer);NSWorkspace.shared.notificationCenter.removeObserver(observer)}
        if let monitor {NSEvent.removeMonitor(monitor)}
        panel.orderOut(nil)
    }
    func revealPending(){
        beforePresent?()
        guard !store.displaySleeping else{return}
        replay.removeAll()
        elapsed.removeAll()
        for q in store.confirmationQuestions where eligible(q,includeBusy:true) {
            if silenced {replay.insert(Identity(q))}
            hidden.remove(Identity(q))
        }
        // Rebuild the visible order from the original arrival metadata.
        reorderOnReveal=true
        needsLayout=true
        synchronize(force:true,manualReveal:true)
        scroll.contentView.scroll(to:.zero)
        scroll.reflectScrolledClipView(scroll.contentView)
    }
    private var uptime:TimeInterval {ProcessInfo.processInfo.systemUptime}
    private func hit(_ point:NSPoint)->String? {
        let local=document.convert(point,from:nil)
        guard scroll.contentView.documentVisibleRect.contains(local) else{return nil}
        return ids.first{cards[$0]?.frame.contains(local)==true}
    }
    private var editorID:String? {
        guard panel.isKeyWindow,let editor=panel.firstResponder as? NSTextView,editor.isEditable else{return nil}
        return ids.first { id in
            guard let host=cards[id] else{return false}
            return editor.isDescendant(of:host) || (editor.isFieldEditor &&
                (editor.delegate as? NSView)?.isDescendant(of:host)==true)
        }
    }
    private func protect(_ id:String,for duration:TimeInterval){
        pauseUntil[id]=max(pauseUntil[id] ?? 0,uptime+duration)
    }
    private func protectedIDs()->Set<String> {
        let now=uptime
        let location=NSEvent.mouseLocation
        if pointer != location {
            pointer=location
            if let id=hit(panel.convertPoint(fromScreen:location)){protect(id,for:1.5)}
        }
        var result=Set(ids.filter{(pauseUntil[$0] ?? 0)>now})
        if let pressedHost,NSEvent.pressedMouseButtons & 1 != 0,
           let id=ids.first(where:{cards[$0] === pressedHost}) {result.insert(id)}
        if let id=editorID,(panel.firstResponder as? NSTextView)?.hasMarkedText()==true {result.insert(id)}
        return result
    }
    private func guardReplacement(){
        movedSincePress=true
        replacementGuard=(NSEvent.mouseLocation,uptime+NSEvent.doubleClickInterval)
    }
    private func hide(_ id:String,_ question:IslandQuestion){
        guard canPresent,ids.contains(id),let host=cards[id],host.rootView.row.question==question else{return}
        hidden.insert(Identity(question))
        guardReplacement()
        synchronize()
    }
    private func consumeSwipe(_ event:NSEvent)->Bool {
        if event.phase.contains(.began) || event.phase.contains(.mayBegin) {
            swipeID=nil;swipeHost=nil;horizontal=false;dx=0;dy=0
        }
        guard canPresent,event.window === panel else{
            swipeID=nil;swipeHost=nil;horizontal=false
            return false
        }
        if !event.momentumPhase.isEmpty {return horizontal}
        let target=hit(event.locationInWindow)
        if !event.hasPreciseScrollingDeltas || event.phase.isEmpty {
            swipeID=nil;swipeHost=nil;horizontal=false
            if let target {protect(target,for:0.7)}
            return false
        }
        if event.phase.contains(.began) {
            swipeID=target
            swipeHost=target.flatMap{cards[$0]}
        }
        if event.phase.contains(.cancelled) {swipeID=nil;return horizontal}
        if let id=swipeID,cards[id] === swipeHost {protect(id,for:0.7)}
        else if !horizontal,let target {protect(target,for:0.7)}
        if let id=swipeID {
            dx+=event.scrollingDeltaX;dy+=event.scrollingDeltaY
            if !horizontal && max(abs(dx),abs(dy))>=6 {
                guard abs(dx)>abs(dy)*1.8 else{swipeID=nil;return false}
                horizontal=true
            }
            if event.phase.contains(.ended) {
                swipeID=nil
                if let swipeHost,let host=cards[id],host === swipeHost,horizontal,
                   abs(dx)>=72,abs(dx)>abs(dy)*1.8 {hide(id,host.rootView.row.question)}
            }
        }
        return horizontal
    }
    private func updateTimer(){
        guard IslandIdlePowerPolicy.questionClock(ordersWindows:ordersWindows,canPresent:canPresent,panelVisible:panel.isVisible,onActiveSpace:panel.isOnActiveSpace,occluded:!panel.occlusionState.contains(.visible),hasTimedCard:holdingSpace || ids.contains(where:{cards[$0]?.rootView.row.busy==false})) else{
            timer?.invalidate();timer=nil;return
        }
        guard timer==nil else{return}
        pointer=NSEvent.mouseLocation
        previousTick=ProcessInfo.processInfo.systemUptime
        timer=Timer.scheduledTimer(withTimeInterval:0.2,repeats:true){[weak self] _ in self?.tick()}
    }
    private func tick(){
        let now=ProcessInfo.processInfo.systemUptime
        let delta=now-previousTick
        previousTick=now
        guard delta>0,delta<0.6,canPresent,panel.isVisible,
              panel.isOnActiveSpace,panel.occlusionState.contains(.visible) else{updateTimer();return}
        let protected=protectedIDs()
        let viewport=scroll.contentView.documentVisibleRect
        var expired=false
        for id in ids {
            guard !protected.contains(id),let host=cards[id],!host.isHidden,heights[id] != nil else{continue}
            let q=host.rootView.row.question
            let visible=viewport.intersection(host.frame)
            guard !visible.isEmpty,visible.height>=min(viewport.height,host.frame.height)*0.8,
                  !host.rootView.row.busy,!store.confirmationBusy(q) else{continue}
            elapsed[id,default:0]+=delta
            if elapsed[id,default:0]>=12 {hidden.insert(Identity(q));expired=true}
        }
        if expired {synchronize()}
        else if holdingSpace && protected.isEmpty {layoutCards();updateTimer()}
    }
    func presentPending(){scheduleSync()}
    func connectionLost(){scheduleSync()}
    func reposition(){synchronize()}
    func cardView(_ id:String)->NSView? {cards[id]}
    func interceptPress(_ event:NSEvent)->Bool {
        guard event.window === panel,event.type == .leftMouseDown else{return false}
        let point=panel.convertPoint(toScreen:event.locationInWindow)
        if let guardPoint=replacementGuard,uptime<guardPoint.until,
           hypot(point.x-guardPoint.point.x,point.y-guardPoint.point.y)<8 {return true}
        if let lastPress,movedSincePress,event.timestamp-lastPress.time<=NSEvent.doubleClickInterval,
           hypot(point.x-lastPress.point.x,point.y-lastPress.point.y)<8 {return true}
        pressedHost=nil
        if let id=hit(event.locationInWindow) {pressedHost=cards[id];protect(id,for:1.5)}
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
    private func eligible(_ q:IslandQuestion,includeBusy:Bool)->Bool {
        guard store.backendReady,!store.displaySleeping,!store.answeredQuestions.contains(q.id),
              store.asyncReceipts[q.id]==nil else{return false}
        // Read-only attention is counted independently of permission to answer.
        if q.readOnly {
            if store.runtimeAttention[q.threadID]==q {return true}
            guard let key=q.requestID,let request=store.liveRequests[key],
                  request.threadID==q.threadID,store.questionErrors[q.id]==nil,
                  request.connection==nil || request.connection==store.backend.connectionIdentity.uuidString else{return false}
            return request.questions.contains(q)
        }
        guard store.canAnswerConfirmation(q) else{return false}
        if !store.confirmationBusy(q) {return true}
        return includeBusy && store.answerOutboxItem(q)?.state != .confirmed
    }
    func synchronize(force:Bool=false){synchronize(force:force,manualReveal:false)}
    private func synchronize(force:Bool,manualReveal:Bool){
        defer {updateTimer()}
        let pending=store.confirmationQuestions
        let active=Set(pending.map{Identity($0)})
        // Keep a bounded history across temporary gaps, never evict a pending dismissal.
        let absent=hidden.subtracting(active)
        retired.removeAll{!absent.contains($0)}
        if absent.count>retired.count {
            retired.append(contentsOf:absent.subtracting(retired))
            while retired.count>256 {hidden.remove(retired.removeFirst())}
        }
        for identity in drafts.keys where !active.contains(identity) {
            drafts[identity]=nil
        }
        let editing=editorID
        var keys:[Identity:String]=[:]
        for (id,host) in cards {
            let identity=Identity(host.rootView.row.question)
            let dismissed=hidden.contains(identity)
            guard active.contains(identity),!dismissed else{
                if editing==id {panel.makeFirstResponder(nil)}
                if dismissed && active.contains(identity) {drafts[identity]=host.rootView.draft}
                pauseUntil[id]=nil
                if swipeHost === host {swipeID=nil;swipeHost=nil}
                host.removeFromSuperview()
                cards[id]=nil;heights[id]=nil;elapsed[id]=nil
                if !active.contains(identity),identity.question.hasPrefix("async:") {store.traceQuestion("card_removed",identity.question)}
                continue
            }
            keys[identity]=id
        }
        if store.displaySleeping || !store.backendReady {replay.removeAll()}
        replay.formIntersection(active)
        replay.subtract(hidden)
        if blocked || store.displaySleeping {
            interrupted=true
            swipeID=nil;swipeHost=nil;horizontal=false;pressedHost=nil
            let oldCount=ids.count
            ids.removeAll{cards[$0]==nil}
            if ids.count != oldCount {needsLayout=true;movedSincePress=true}
            if panel.isVisible {panel.orderOut(nil)}
            return
        }
        let mounted=Set(ids)
        var byID:[String:IslandQuestion]=[:]
        for q in pending where !hidden.contains(Identity(q)) && (!silenced || replay.contains(Identity(q))) {
            let identity=Identity(q)
            let id=keys[identity] ?? (cards[q.id]==nil && byID[q.id]==nil ? q.id:UUID().uuidString)
            // Keep an already displayed grouped answer locked until receipt.
            // Only explicit replay may mount a new in-flight status card.
            let continuing = !interrupted && mounted.contains(id)
            guard eligible(q,includeBusy:manualReveal || continuing) else{continue}
            keys[identity]=id
            byID[id]=q
        }
        for id in ids where byID[id]==nil {
            if editing==id {panel.makeFirstResponder(nil)}
            cards[id]?.isHidden=true
            pauseUntil[id]=nil
            if swipeID==id {swipeID=nil;swipeHost=nil}
        }
        let kept=ids.filter{byID[$0] != nil && cards[$0] != nil}
        if kept != ids {movedSincePress=true;needsLayout=true;ids=kept}
        if byID.isEmpty {
            holdingSpace=false
            document.frame = .zero;gutter=0
            if panel.isVisible {panel.orderOut(nil)}
            return
        }
        let order=ordersWindows && (force || !panel.isVisible || !panel.isOnActiveSpace)
        let inserting=panel.isVisible && byID.count>kept.count
        if !manualReveal && inserting {
            beforePresent?()
            guard !silenced,!store.displaySleeping else{return}
        }
        let bounds=area()
        guard !bounds.isEmpty else{return}
        let nextRegion=ConfirmationPlacement.available(in:bounds,anchor:anchor(),avoiding:avoiding())
        var dirty=region != nextRegion || needsLayout
        needsLayout=false
        region=nextRegion
        let retained=reorderOnReveal ? []:kept
        reorderOnReveal=false
        let arrivals=byID.filter{!retained.contains($0.key)}.sorted{leftEntry,rightEntry in
            let a=leftEntry.value,b=rightEntry.value
            if a.timestamp != b.timestamp {return a.timestamp<b.timestamp}
            let left=store.confirmationOrder[a.id] ?? a.rolloutOrdinal
            let right=store.confirmationOrder[b.id] ?? b.rolloutOrdinal
            if left != right {return left<right}
            if a.rolloutQuestionIndex != b.rolloutQuestionIndex {return a.rolloutQuestionIndex<b.rolloutQuestionIndex}
            return a.id==b.id ? a.threadID<b.threadID:a.id<b.id
        }
        ids=retained+arrivals.map(\.key)
        if !arrivals.isEmpty {dirty=true}
        for id in ids {
            guard let question=byID[id] else{continue}
            if cards[id]?.isHidden==true {cards[id]?.isHidden=false}
            let row=makeRow(question)
            if cards[id]?.rootView.row==row {continue}
            let draft=cards[id]?.rootView.draft ?? drafts.removeValue(forKey:Identity(question)) ?? QuestionCardDraft()
            let generation=UUID()
            let card=ConfirmationCard(row:row,draft:draft,generation:generation,submit:{[weak self] answer in
                guard let self,self.cards[id]?.rootView.generation==generation,self.maySubmit(id,question) else{return}
                self.store.answerQuestion(question,answer:answer)
            },submitForm:{[weak self] inputs in
                guard let self,self.cards[id]?.rootView.generation==generation,self.maySubmit(id,question) else{return}
                self.store.answerMcpForm(question,inputs:inputs)},
            open:{[weak self] in
                guard let self,self.canPresent,self.ids.contains(id),self.cards[id]?.rootView.generation==generation else{return}
                self.open(question)
            },close:{[weak self] in
                guard let self,self.cards[id]?.rootView.generation==generation else{return}
                self.hide(id,question)
            },measure:{[weak self] height in
                guard let self,self.cards[id]?.rootView.generation==generation,height.isFinite,height>0,self.heights[id] != ceil(height) else{return}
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
        interrupted=false
        if dirty || needsLayout {needsLayout=false;layoutCards()}
        if !canPresent {
            if panel.isVisible {panel.orderOut(nil)}
        } else if order {
            // Layout may be expensive. Recheck immediately before ordering a
            // hidden window, even when the menu was checked before restoration.
            if !panel.isVisible || (!manualReveal && !inserting) {beforePresent?()}
            if canPresent {panel.orderFrontRegardless()}
        }
    }
    private func maySubmit(_ id:String,_ q:IslandQuestion)->Bool {
        canPresent && ids.contains(id) && cards[id]?.rootView.row.question==q && !hidden.contains(Identity(q))
            && !store.confirmationBusy(q) && store.canAnswerConfirmation(q)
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
        // Leave temporary gaps above interacting cards, including at the bottom
        // scroll limit. Compact on the first idle tick.
        let protected=panel.isVisible ? protectedIDs():[]
        let offset=scroll.contentView.bounds.minY
        let mouse=panel.convertPoint(fromScreen:NSEvent.mouseLocation)
        let oldHit=hit(mouse)
        holdingSpace=false
        var y:CGFloat=0
        for id in ids {
            guard let card=cards[id] else{continue}
            if protected.contains(id),card.frame.minY>y {
                y=card.frame.minY
                holdingSpace=true
            }
            let frame=NSRect(x:0,y:y,width:cardWidth,height:heights[id] ?? 140)
            if card.frame != frame {
                if card.frame.minY != frame.minY {movedSincePress=true}
                card.frame=frame
            }
            y=frame.maxY+8
        }
        var total=max(1,y-8)
        if !protected.isEmpty,offset>0,total<offset+region.height {
            total=offset+region.height
            holdingSpace=true
        }
        let height=min(total,region.height)
        let frame=NSRect(x:region.minX,y:region.maxY-height,width:region.width,height:height)
        if panel.frame != frame {panel.setFrame(frame,display:ordersWindows)}
        document.setFrameSize(NSSize(width:cardWidth,height:total))
        scroll.layoutSubtreeIfNeeded()
        // When “Always show scroll bars” is set, AppKit may choose a legacy
        // scroller even if overlay was requested. Reflow to the real clip width.
        let inset=max(0,scroll.bounds.width-scroll.contentView.bounds.width)
        if gutter != inset {gutter=inset;needsLayout=true;scheduleSync()}
        scroll.contentView.scroll(to:NSPoint(x:0,y:min(max(0,offset),total-height)))
        scroll.reflectScrolledClipView(scroll.contentView)
        if panel.isVisible,let newHit=hit(panel.convertPoint(fromScreen:NSEvent.mouseLocation)),
           newHit != oldHit {guardReplacement()}
    }
}
