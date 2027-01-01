import AppKit
import SwiftUI
import Combine

struct QuotaSettingsButton:View {
    let compact:Bool
    @State private var showing=false
    @AppStorage("islandBadgeHidden") private var hidden=false
    @AppStorage("islandQuotaVisible") private var inside=false
    @AppStorage("islandQuotaFloating") private var floating=true
    @AppStorage("islandQuotaDesktop") private var desktop=false
    @AppStorage("islandQuotaSplit") private var split=false
    @AppStorage("islandQuotaColor") private var color="mint"
    var body:some View {
        Button { showing.toggle() } label:{
            HStack(spacing:4) {
                if !compact {Image(systemName:"slider.horizontal.3")}
                Text("自定义")
            }.font(.system(size:11,weight:.semibold)).fixedSize()
                .padding(.horizontal,compact ? 4:9).frame(height:26)
                .background(ChatAppearance.quietControl,in:Capsule())
        }.buttonStyle(IslandHoverStyle()).help("灵动岛与额度环").accessibilityLabel("灵动岛与额度环")
        .popover(isPresented:$showing,arrowEdge:.bottom){
            VStack(alignment:.leading,spacing:12) {
                QuotaControls(outside:$floating,inside:$inside,desktop:$desktop,split:$split,color:$color,
                              island:Binding(get:{!hidden},set:{hidden = !$0}))
            }.toggleStyle(.switch).controlSize(.small).padding(16).frame(width:398)
        }
    }
}

private struct QuotaDisplay:View {
    let snapshot:IslandQuotaSnapshot?
    let card:Bool
    @AppStorage("islandQuotaSplit") var split=false
    var body:some View {
        let windows=snapshot?.bucket.windows ?? []
        let week=windows.first{$0.windowDurationMins==10080}
        let short=windows.first{$0.windowDurationMins==300}
        let dual=week != nil && short != nil
        GeometryReader { proxy in
            let scale:CGFloat=card ? max(0.5,min((proxy.size.height-44)/24,(proxy.size.width-20)/(dual && split ? 52:24))):1
            VStack(spacing:6){
                HStack(spacing:2*scale) {
                    if let snapshot,let first=week ?? short ?? windows.first {
                        if split,let short,dual {CompactQuotaRing(window:short,fetchedAt:snapshot.fetchedAt,scale:scale)}
                        CompactQuotaRing(window:first,fetchedAt:snapshot.fetchedAt,inner:dual && !split ? short:nil,scale:scale)
                    } else {
                        Circle().stroke(Color.secondary.opacity(0.45),lineWidth:2).frame(width:18,height:18).overlay(Text("–"))
                    }
                }.frame(height:24*scale)
                if card {Text(dual ? (split ? "5 小时 · 每周":"内 5 小时 · 外每周"):(windows.first?.label ?? "等待额度")).font(.caption)}
            }.frame(width:proxy.size.width,height:proxy.size.height)
        }.background(ChatAppearance.canvas,in:RoundedRectangle(cornerRadius:card ? 20:12))
    }
}
private final class QuotaHost:NSHostingView<QuotaDisplay>{
    override func acceptsFirstMouse(for event:NSEvent?)->Bool{true}
    override func resetCursorRects(){if !rootView.card {addCursorRect(bounds,cursor:.pointingHand)}}
    var open:(()->Void)?
    override func rightMouseDown(with event:NSEvent){if let menu {NSMenu.popUpContextMenu(menu,with:event,for:self)}}
    override func mouseDown(with event:NSEvent){
        if rootView.card { window?.performDrag(with:event) } else {open?()}
    }
}
final class QuotaSurfaces:NSObject {
    private let details=NSPopover()
    private let ring=NSPanel(contentRect:.zero,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
    private let card=NSPanel(contentRect:.zero,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
    private var recovery:NSStatusItem?
    private var observation:AnyCancellable?
    private weak var store:IslandStore?
    private var displayedSnapshot:IslandQuotaSnapshot?
    private var previous:[Bool]=[]
    private var anchor=NSRect.zero
    private let defaults=UserDefaults.standard
    var hidden:Bool {defaults.bool(forKey:"islandBadgeHidden")}
    var changed:(()->Void)?
    private var openIsland:(()->Void)?
    @objc private func showIsland(){openIsland?()}
    @objc private func choose(_ sender:NSMenuItem){
        defaults.set(sender.tag==1,forKey:"islandQuotaSplit")
    }
    private func ringMenu()->NSMenu {
        let menu=NSMenu()
        for (index,title) in ["同心双圈","并排双圈"].enumerated(){
            let option=NSMenuItem(title:title,action:#selector(choose(_:)),keyEquivalent:"")
            option.target=self;option.tag=index
            option.state=defaults.bool(forKey:"islandQuotaSplit") == (index==1) ? .on:.off
            menu.addItem(option)
        }
        let help=NSMenuItem(title:"怎么看额度环？",action:nil,keyEquivalent:"")
        let guide=NSMenu()
        for text in ["只有周额度时显示单圈","同心 · 外圈和数字是每周，内圈是 5 小时","并排 · 左边是 5 小时，右边是每周"] {
            guide.addItem(withTitle:text,action:nil,keyEquivalent:"")
        }
        help.submenu=guide;menu.addItem(help)
        menu.addItem(.separator())
        menu.addItem(withTitle:"打开灵动岛",action:#selector(showIsland),keyEquivalent:"").target=self
        return menu
    }
    func start(_ store:IslandStore,open:@escaping ()->Void){
        self.store=store
        defaults.register(defaults:["islandQuotaFloating":true,"islandQuotaVisible":false])
        openIsland=open
        for p in [ring,card] {
            let large=p===card
            p.isOpaque=false;p.backgroundColor = .clear;p.hasShadow=false;p.hidesOnDeactivate=false
            p.level=large ? NSWindow.Level(rawValue:Int(CGWindowLevelForKey(.desktopIconWindow))+1):.statusBar
            p.collectionBehavior=large ? [.canJoinAllSpaces,.stationary,.ignoresCycle]:IslandPanel.overlayBehavior
            let host=QuotaHost(rootView:QuotaDisplay(snapshot:nil,card:large))
            host.sizingOptions=[];p.contentView=host
            if !large {
                details.behavior = .transient
                details.animates=false
                host.open={ [weak self,weak store,weak host] in
                    guard let self,let store,let host else{return}
                    if self.details.isShown {self.details.performClose(nil);return}
                    self.details.contentViewController=NSHostingController(rootView:RingDetails(store:store){[weak self] in self?.details.performClose(nil)})
                    self.details.show(relativeTo:host.bounds,of:host,preferredEdge:.minY)
                    store.refreshQuota()
                }
            }
            if large {
                p.setFrame(NSRect(x:60,y:100,width:174,height:174),display:false)
                _=p.setFrameUsingName("IslandQuotaDesktop")
                p.setFrameAutosaveName("IslandQuotaDesktop")
                let grip=DesktopCardResizeHandle(minimum:.init(width:150,height:150))
                grip.frame=NSRect(x:host.bounds.width-24,y:0,width:24,height:24)
                grip.onResize={ [weak p] rect in p?.setFrame(rect,display:true) }
                grip.onResizeEnd={ [weak p] in p?.saveFrame(usingName:"IslandQuotaDesktop") }
                host.addSubview(grip)
            }
        }
        observation=store.$quota.removeDuplicates().sink{[weak self] snapshot in
            guard let self,self.store?.displaySleeping != true else{return}
            self.presentSnapshot(snapshot)
        }
        NotificationCenter.default.addObserver(self,selector:#selector(refresh),name:UserDefaults.didChangeNotification,object:defaults)
    }
    private func presentSnapshot(_ snapshot:IslandQuotaSnapshot?){
        guard displayedSnapshot != snapshot else{return}
        displayedSnapshot=snapshot
        for panel in [ring,card] {(panel.contentView as? QuotaHost)?.rootView=QuotaDisplay(snapshot:snapshot,card:panel===card)}
    }
    @objc private func restore(){defaults.set(false,forKey:"islandBadgeHidden")}
    @objc private func refresh(){
        DispatchQueue.main.async { [weak self] in
            guard let self,self.store?.displaySleeping != true,self.previous != self.flags else{return}
            self.layout(self.anchor);self.changed?()
        }
    }
    private var flags:[Bool] { [hidden,defaults.bool(forKey:"islandQuotaFloating"),defaults.bool(forKey:"islandQuotaDesktop"),defaults.bool(forKey:"islandQuotaSplit")] }
    func layout(_ frame:NSRect){
        guard store?.displaySleeping != true,!frame.isEmpty else{return}
        if let store {presentSnapshot(store.quota)}
        if previous != flags {ring.contentView?.menu=ringMenu();card.contentView?.menu=ringMenu()}
        anchor=frame;previous=flags
        if hidden,recovery==nil {
            let item=NSStatusBar.system.statusItem(withLength:NSStatusItem.squareLength)
            item.button?.image=NSImage(systemSymbolName:"circle.circle",accessibilityDescription:"恢复灵动岛")
            item.button?.toolTip="恢复灵动岛";item.button?.target=self;item.button?.action=#selector(restore)
            recovery=item
        } else if !hidden,let item=recovery {NSStatusBar.system.removeStatusItem(item);recovery=nil}
        let w:CGFloat=previous[3] ? 52:26
        ring.setFrame(NSRect(x:frame.minX-w-5,y:frame.maxY-26,width:w,height:26),display:false)
        if previous[1] {ring.orderFrontRegardless()}else{details.performClose(nil);ring.orderOut(nil)}
        if previous[2] {card.orderFrontRegardless()}else{card.orderOut(nil)}
    }
}
