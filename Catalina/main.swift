import Cocoa

let prefs = UserDefaults.standard
prefs.register(defaults:["island":true,"inside":true,"width":174,"height":174])
let accents:[NSColor] = [.systemTeal,.systemBlue,.systemOrange,.systemPink,.labelColor]
let labels = ["薄荷","蓝","橙","粉","跟随系统"]

final class Surface:NSView {
    var kind = ""
    var model:Snapshot?
    var openMenu:((NSEvent)->Void)?
    override var mouseDownCanMoveWindow:Bool { kind == "card" }
    override func rightMouseDown(with event:NSEvent){ openMenu?(event) }
    override func mouseDown(with event:NSEvent){
        if kind == "card" {window?.performDrag(with:event)}
        else if kind == "island" {NSWorkspace.shared.open(URL(string:"https://chatgpt.com/")!)}
        else {openMenu?(event)}
    }
    override func draw(_ dirtyRect:NSRect){
        let card = kind == "card"
        let island = kind == "island"
        let center = NSPoint(x:bounds.midX,y:bounds.midY)
        if kind != "ring" {
            NSColor.windowBackgroundColor.setFill()
            NSBezierPath(roundedRect:bounds,xRadius:card ? 20:12,yRadius:card ? 20:12).fill()
        }
        func text(_ s:String,_ x:CGFloat,_ y:CGFloat,_ size:CGFloat){
            let attr:[NSAttributedString.Key:Any] = [.foregroundColor:NSColor.labelColor,.font:NSFont.monospacedDigitSystemFont(ofSize:size,weight:.semibold)]
            let d=s.size(withAttributes:attr)
            s.draw(at:.init(x:x-d.width/2,y:y-d.height/2),withAttributes:attr)
        }
        if island {
            text("GPT",bounds.maxX-25,center.y,12)
            if !prefs.bool(forKey:"inside"){return}
        }
        let date=Date()
        let list=model?.bucket.windows ?? []
        let weekly=list.first{$0.windowDurationMins==10080}
        let short=list.first{$0.windowDurationMins==300}
        let dual=weekly != nil && short != nil
        let split=dual && prefs.bool(forKey:"split")
        let radius:CGFloat=card ? min(bounds.height-48,(bounds.width-24)/(split ? 2.25:1))/2:10
        let x=island ? CGFloat(16):center.x
        let y=card ? center.y+8:center.y
        let accent=accents.indices.contains(prefs.integer(forKey:"color")) ? accents[prefs.integer(forKey:"color")]:.systemTeal
        func ring(_ w:QuotaWindow?,_ cx:CGFloat,_ r:CGFloat,_ tint:NSColor,_ number:Bool){
            let point=NSPoint(x:cx,y:y)
            let stroke:CGFloat=card ? max(3,r*0.09):1.65
            let track=NSBezierPath(ovalIn:NSRect(x:cx-r,y:y-r,width:r*2,height:r*2))
            track.lineWidth=stroke
            NSColor.labelColor.withAlphaComponent(0.16).setStroke()
            track.stroke()
            var value:Int?
            if let w,let model,(0...180).contains(date.timeIntervalSince(model.fetchedAt)),!w.expired(at:date){value=w.remaining}
            if let v=value,v>0 {
                let arc=NSBezierPath()
                arc.appendArc(withCenter:point,radius:r,startAngle:90,endAngle:90-CGFloat(v)*3.6,clockwise:true)
                arc.lineWidth=stroke;arc.lineCapStyle = .round;tint.setStroke();arc.stroke()
            }
            if number {text(value.map(String.init) ?? "–",cx,y,card ? r*0.45:(value==100 ? 6:8))}
        }
        let gap=card ? radius*1.12:CGFloat(13)
        if split {
            ring(short,island ? x:x-gap,radius,.systemPurple,true)
            ring(weekly,island ? x+2*gap:x+gap,radius,accent,true)
        } else {
            ring(weekly ?? short ?? list.first,x,radius,accent,true)
            if dual {ring(short,x,radius*0.71,.systemPurple,false)}
        }
        if card {text(dual ? (split ? "5 小时  ·  每周":"内 5 小时 · 外每周"):(list.first?.label ?? "等待额度"),center.x,16,11)}
    }
}

final class Controller:NSObject,NSApplicationDelegate,NSMenuDelegate {
    let status=NSStatusBar.system.statusItem(withLength:NSStatusItem.variableLength)
    let menu=NSMenu()
    var panels=[String:NSPanel]()
    var fetching=false
    var message="正在读取额度"
    func applicationDidFinishLaunching(_ n:Notification){
        status.button?.title="岛"
        menu.delegate=self;status.menu=menu
        for name in ["island","ring","card"] {
            let p=NSPanel(contentRect:.zero,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
            p.level=name=="card" ? NSWindow.Level(rawValue:Int(CGWindowLevelForKey(.desktopIconWindow))+1):.statusBar
            p.collectionBehavior=[.canJoinAllSpaces,.stationary,.ignoresCycle]
            p.hidesOnDeactivate=false;p.isOpaque=false;p.backgroundColor = .clear;p.hasShadow=false
            let v=Surface();v.kind=name
            v.openMenu={ [weak self,weak v] e in if let self,let v { NSMenu.popUpContextMenu(self.menu,with:e,for:v) } }
            p.contentView=v;panels[name]=p
            if name=="card" {
                let grip=DesktopCardResizeHandle(minimum:.init(width:150,height:150))
                grip.setFrameSize(.init(width:24,height:24))
                grip.autoresizingMask=[.minXMargin,.maxYMargin]
                grip.onResize={ [weak p] rect in p?.setFrame(rect,display:true) }
                grip.onResizeEnd={ [weak p] in p?.saveFrame(usingName:"QuotaDesktop") }
                v.addSubview(grip)
                p.setFrame(.init(x:60,y:100,width:174,height:174),display:false)
                _=p.setFrameUsingName("QuotaDesktop")
                p.setFrameAutosaveName("QuotaDesktop")
                grip.setFrameOrigin(.init(x:v.bounds.width-grip.frame.width,y:0))
            }
        }
        layout();refresh()
        Timer.scheduledTimer(withTimeInterval:90,repeats:true){[weak self] _ in self?.refresh()}
    }
    func applicationDidChangeScreenParameters(_ n:Notification){layout()}
    func layout(){
        guard let screen=NSScreen.screens.first else{return}
        let width:CGFloat=prefs.bool(forKey:"inside") ? 108:50
        let left=screen.frame.midX-width/2
        for (name,p) in panels{
            if name != "card" {
                let x=name=="island" ? left:(prefs.bool(forKey:"island") ? left-width/2-32:screen.frame.midX-28)
                p.setFrame(.init(x:x,y:screen.frame.maxY-26,width:name=="island" ? width:56,height:26),display:true)
            }
            p.contentView?.needsDisplay=true
            if prefs.bool(forKey:name){p.orderFrontRegardless()}else{p.orderOut(nil)}
        }
    }
    @objc func refresh(){
        guard !fetching else{return}
        fetching=true
        DispatchQueue.global(qos:.utility).async {
            let result=try? QuotaReader.fetch()
            DispatchQueue.main.async {
                self.fetching=false
                self.message=result?.bucket.windows.map{w in
                    w.label+" "+((w.expired(at:Date()) ? nil:w.remaining).map{"\($0)%"} ?? "–")
                }.joined(separator:"  ·  ") ?? "额度不可用，请检查 Codex CLI 登录"
                for panel in self.panels.values {
                    (panel.contentView as? Surface)?.model=result
                    panel.contentView?.toolTip=self.message
                    panel.contentView?.needsDisplay=true
                }
            }
        }
    }
    func menuNeedsUpdate(_ menu:NSMenu){
        menu.removeAllItems()
        func item(_ title:String,_ action:Selector?=nil)->NSMenuItem {
            let m=NSMenuItem(title:title,action:action,keyEquivalent:"")
            m.target=self;menu.addItem(m);return m
        }
        _=item(message)
        if !fetching {_=item("刷新额度",#selector(refresh))}
        menu.addItem(.separator())
        for (key,title) in [("island","灵动岛"),("inside","岛内额度环"),("ring","独立额度环"),("card","桌面卡片"),("split","并排双圈（关闭为同心）")] {
            let m=item(title,#selector(toggle(_:)));m.representedObject=key;m.state=prefs.bool(forKey:key) ? .on:.off
        }
        let colors=NSMenu()
        for (i,title) in labels.enumerated(){
            let m=NSMenuItem(title:title,action:#selector(color(_:)),keyEquivalent:"")
            m.target=self;m.tag=i;m.state=prefs.integer(forKey:"color")==i ? .on:.off;colors.addItem(m)
        }
        item("额度环颜色").submenu=colors
        menu.addItem(.separator())
        _=item("兼容预览 0.1.0 · 更新日志",#selector(notes))
        _=item("退出",#selector(quit))
    }
    @objc func notes(){if let url=Bundle.main.url(forResource:"更新日志",withExtension:"txt"){NSWorkspace.shared.open(url)}}
    @objc func toggle(_ sender:NSMenuItem){if let key=sender.representedObject as? String{prefs.set(!prefs.bool(forKey:key),forKey:key);layout()}}
    @objc func color(_ sender:NSMenuItem){prefs.set(sender.tag,forKey:"color");layout()}
    @objc func quit(){NSApp.terminate(nil)}
}
signal(SIGPIPE,SIG_IGN)
let app=NSApplication.shared
let controller=Controller()
app.delegate=controller
app.run()
