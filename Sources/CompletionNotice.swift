import AppKit
import SwiftUI

struct TaskCompletionNotice:Identifiable,Equatable {
    var threadID:String
    var title:String
    var project:String
    var finishedAt:Double
    var seconds:Int?
    var id:String {threadID+":"+String(finishedAt)}
    init(_ chat:Conversation) {
        threadID=chat.id;title=chat.title;project=chat.project
        finishedAt=chat.lastCompletedAt
        seconds=chat.lastCompletedStartedAt>0 ? max(0,Int(finishedAt-chat.lastCompletedStartedAt)):nil
    }
}

// The first successful read is a baseline, never a burst of old notifications.
// Keep a completion watermark per thread even when it temporarily leaves the list.
struct CompletionTracker {
    private var baseline:Double?
    private var seen:[String:Double]=[:]
    mutating func observe(_ chats:[Conversation],now:Double=Date().timeIntervalSince1970)->[TaskCompletionNotice] {
        guard let floor=baseline else {
            baseline=now
            for chat in chats {seen[chat.id]=chat.lastCompletedAt}
            return []
        }
        var result:[TaskCompletionNotice]=[]
        for chat in chats {
            let previous=max(seen[chat.id] ?? 0,floor)
            if chat.lastCompletedAt>0 && chat.lastCompletedAt>previous {result.append(TaskCompletionNotice(chat))}
            seen[chat.id]=max(previous,chat.lastCompletedAt)
        }
        return result.sorted{$0.finishedAt<$1.finishedAt}
    }
}

struct CompletionToastView:View {
    let notice:TaskCompletionNotice
    var open:()->Void
    var dismiss:()->Void
    @GestureState private var dragOffset:CGFloat=0
    var body:some View {
        Button(action:open) {
            HStack(alignment:.center,spacing:10) {
                Image(systemName:"checkmark.circle.fill")
                    .font(.system(size:20,weight:.regular)).foregroundStyle(Color(red:0.13,green:0.65,blue:0.36))
                VStack(alignment:.leading,spacing:3) {
                    Text("任务已完成").font(.system(size:10.5,weight:.medium))
                        .foregroundStyle(ChatAppearance.secondaryInk)
                    Text(notice.title).font(.system(size:12.5,weight:.semibold)).foregroundStyle(ChatAppearance.ink)
                        .lineLimit(2).multilineTextAlignment(.leading).fixedSize(horizontal:false,vertical:true)
                }.frame(maxWidth:.infinity,alignment:.leading)
            }.padding(.horizontal,13).padding(.vertical,6)
                .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.leading)
                .background(ChatAppearance.canvas)
                .clipShape(RoundedRectangle(cornerRadius:16,style:.continuous))
                .overlay(RoundedRectangle(cornerRadius:16,style:.continuous).stroke(ChatAppearance.cardBorder,lineWidth:0.6))
                .contentShape(RoundedRectangle(cornerRadius:16,style:.continuous))
        }.buttonStyle(.plain)
            .accessibilityLabel("任务已完成：\(notice.title)。点击查看对话")
            .accessibilityAction(named:Text("收起提醒"),dismiss)
            .offset(y:dragOffset)
            .simultaneousGesture(DragGesture(minimumDistance:8)
                .updating($dragOffset) {value,offset,_ in offset=min(0,value.translation.height)}
                .onEnded {value in
                    if value.translation.height < -18 && abs(value.translation.width)<abs(value.translation.height) {dismiss()}
                })
    }
}

enum CompletionGeometry {
    static func destination(size:NSSize,area:NSRect,centerX:CGFloat)->NSRect {
        NSRect(x:max(area.minX,min(centerX-size.width/2,area.maxX-size.width)),
               y:area.maxY-size.height-5,width:size.width,height:size.height)
    }
}

final class CompletionToastPanel:NSPanel {
    var swipeUp:(()->Void)?
    private var upwardDistance:CGFloat=0
    override var canBecomeKey:Bool {false}
    override var canBecomeMain:Bool {false}
    func consumeScroll(delta:CGFloat,inverted:Bool,phase:NSEvent.Phase,momentum:NSEvent.Phase)->Bool {
        if phase.contains(.began) || phase.contains(.ended) || phase.contains(.cancelled) {upwardDistance=0}
        guard momentum.isEmpty else{return false}
        upwardDistance=max(0,upwardDistance+(inverted ? -delta:delta))
        guard upwardDistance>=22 else{return false}
        upwardDistance=0
        swipeUp?()
        return true
    }
    override func sendEvent(_ event:NSEvent) {
        if event.type == .scrollWheel,event.hasPreciseScrollingDeltas,
           abs(event.scrollingDeltaY)>abs(event.scrollingDeltaX),
           consumeScroll(delta:event.scrollingDeltaY,inverted:event.isDirectionInvertedFromDevice,
                         phase:event.phase,momentum:event.momentumPhase) {return}
        super.sendEvent(event)
    }
}

final class CompletionToastController {
    static let dwell:TimeInterval=5
    static let toastSize=NSSize(width:300,height:62)
    static let spacing:CGFloat=8
    private(set) var visible:[Card]=[]
    private let area:()->NSRect
    private let centerX:()->CGFloat
    private let canPresent:()->Bool
    private let open:(TaskCompletionNotice)->Void
    private var pending:[TaskCompletionNotice]=[]
    private var accepted=Set<String>()
    private var closing=[Card]()
    private let ordersWindows:Bool
    var beforePresent:(()->Void)?
    private var resumeAfter = -Double.infinity
    var silenced=false {
        didSet {
            if silenced {
                pending.removeAll()
                for card in visible+closing {
                    card.expiry?.cancel()
                    card.transition.cancel()
                    card.panel.orderOut(nil)
                }
                visible.removeAll();closing.removeAll()
            } else if oldValue {
                resumeAfter=Date().timeIntervalSince1970
            }
        }
    }

    final class Card {
        let notice:TaskCompletionNotice
        let panel=CompletionToastPanel(contentRect:.zero,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        var expiry:DispatchWorkItem?
        let transition=IslandWindowTransition()
        init(_ notice:TaskCompletionNotice) {
            self.notice=notice
            panel.isOpaque=false;panel.backgroundColor = .clear;panel.level = .popUpMenu
            panel.collectionBehavior=[.canJoinAllSpaces,.fullScreenAuxiliary,.stationary]
            panel.hidesOnDeactivate=false;panel.isReleasedWhenClosed=false;panel.animationBehavior = .none
            panel.hasShadow=true
        }
        deinit {expiry?.cancel();panel.orderOut(nil)}
    }

    init(area:@escaping()->NSRect,centerX:@escaping()->CGFloat,canPresent:@escaping()->Bool,ordersWindows:Bool=true,open:@escaping(TaskCompletionNotice)->Void) {
        self.ordersWindows=ordersWindows
        self.area=area;self.centerX=centerX;self.canPresent=canPresent;self.open=open
    }
    func enqueue(_ notices:[TaskCompletionNotice]) {
        guard !silenced else{return}
        for notice in notices where notice.finishedAt>resumeAfter && accepted.insert(notice.id).inserted {pending.append(notice)}
        presentNextIfPossible()
    }
    func presentNextIfPossible() {
        guard !silenced,!pending.isEmpty else{return}
        let bounds=area()
        let rect=CompletionGeometry.destination(size:Self.toastSize,area:bounds,centerX:centerX())
        guard canPresent(),bounds.width>=rect.width,rect.minY>=bounds.minY else{return}
        let capacity=rect.minY-Self.toastSize.height-Self.spacing>=bounds.minY ? 2:1
        guard visible.count<capacity else{return}
        beforePresent?()
        while !silenced,visible.count<capacity,!pending.isEmpty {
            let notice=pending.removeFirst(),card=Card(notice),id=notice.id
            let dismiss:()->Void={ [weak self] in self?.dismiss(id,upward:true) }
            card.panel.swipeUp=dismiss
            let host=HoverHost(rootView:CompletionToastView(notice:notice,open:{[weak self] in
                self?.dismiss(id);self?.open(notice)
            },dismiss:dismiss))
            host.sizingOptions=[]
            card.panel.contentView=host
            card.panel.setFrame(frame(for:visible.count),display:false)
            visible.append(card)
            card.transition.fade(window:card.panel,opening:true,reducedMotion:NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) { [weak self,weak card] in
                guard let card else{return}
                let work=DispatchWorkItem{[weak self] in self?.dismiss(id)}
                card.expiry=work
                DispatchQueue.main.asyncAfter(deadline:.now()+Self.dwell,execute:work)
            }
            if ordersWindows {card.panel.orderFrontRegardless()}
        }
    }
    func owns(_ window:NSWindow)->Bool {visible.contains{$0.panel === window}}
    func reposition() {
        guard area().width>=Self.toastSize.width else{return}
        for (index,card) in visible.enumerated() {card.panel.setFrame(frame(for:index),display:true)}
    }
    private func frame(for index:Int)->NSRect {
        CompletionGeometry.destination(size:Self.toastSize,area:area(),centerX:centerX())
            .offsetBy(dx:0,dy:-CGFloat(index)*(Self.toastSize.height+Self.spacing))
    }
    private func dismiss(_ id:String,upward:Bool=false) {
        guard let index=visible.firstIndex(where:{$0.notice.id==id}) else{return}
        let card=visible.remove(at:index)
        card.expiry?.cancel()
        card.panel.ignoresMouseEvents=true
        let reduced=NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        closing.append(card)
        card.transition.fade(window:card.panel,opening:false,reducedMotion:reduced) { [weak self] in
            card.panel.orderOut(nil)
            self?.closing.removeAll{$0 === card}
        }
        if upward && !reduced {
            NSAnimationContext.runAnimationGroup {context in
                context.duration=0.11
                card.panel.animator().setFrameOrigin(NSPoint(x:card.panel.frame.minX,y:card.panel.frame.minY+20))
            }
        }
        reposition()
        presentNextIfPossible()
    }
}
