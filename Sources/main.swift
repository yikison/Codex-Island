import AppKit
import Combine
import SwiftUI
import QuartzCore

enum IslandWindowCommand {
    case gpt, codex
    case workspace, newChat, searchFiles, close, escape, toggleSidebar, previousTab, nextTab

    init?(event:NSEvent) {
        guard event.type == .keyDown else{return nil}
        let modifiers=event.modifierFlags.intersection([.command,.shift,.control,.option])
        switch (event.charactersIgnoringModifiers?.lowercased(),modifiers) {
        case ("1",[.command]):self = .gpt
        case ("2",[.command]):self = .codex
        case ("t",[.command]):self = .workspace
        case ("t",[.command,.shift]):self = .newChat
        case ("p",[.command]):self = .searchFiles
        case ("w",[.command]):self = .close
        case ("[",[.command,.shift]),("{",[.command,.shift]):self = .previousTab
        case ("]",[.command,.shift]),("}",[.command,.shift]):self = .nextTab
        case ("s",[.command,.shift]):self = .toggleSidebar
        default:
            guard event.keyCode==53,modifiers.isEmpty else{return nil}
            self = .escape
        }
    }
}

final class IslandPanel:NSPanel {
    var voiceKeyOwner:UUID?
    var voiceKeyHandler:((NSEvent)->Bool)?
    var windowCommandHandler:((IslandWindowCommand)->Bool)?
    static let overlayBehavior:NSWindow.CollectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary,.canJoinAllApplications,.transient]
    override var canBecomeKey:Bool{true}
    override var canBecomeMain:Bool{false}
    func handleWindowCommand(_ event:NSEvent)->Bool {
        routeWindowCommand(event,keyWindow:isKeyWindow)
    }
    func routeWindowCommand(_ event:NSEvent,keyWindow:Bool)->Bool {
        guard keyWindow,event.window == nil || event.window === self,
              let command=IslandWindowCommand(event:event),let handle=windowCommandHandler else{return false}
        if command == .escape,firstResponder is IslandTerminalView {return false}
        if let text=firstResponder as? NSTextView,text.hasMarkedText() {return false}
        return event.isARepeat || handle(command)
    }
    override func performKeyEquivalent(with event:NSEvent)->Bool {
        if voiceKeyHandler?(event)==true {return true}
        if handleWindowCommand(event) {return true}
        // Route editing commands inside this panel even while another app owns
        // the menu bar. Never send a copy/paste action to that other application.
        if IslandEditingShortcuts.handle(event,responder:firstResponder){return true}
        return super.performKeyEquivalent(with:event)
    }
}
final class HoverHost<Content:View>:NSHostingView<Content>{
    var enter:(()->Void)?;var leave:(()->Void)?;private var tracking:NSTrackingArea?
    override func acceptsFirstMouse(for event:NSEvent?)->Bool {true}
    override func updateTrackingAreas(){super.updateTrackingAreas();if let t=tracking{removeTrackingArea(t)};let t=NSTrackingArea(rect:bounds,options:[.mouseEnteredAndExited,.activeAlways,.inVisibleRect],owner:self,userInfo:nil);addTrackingArea(t);tracking=t}
    override func mouseEntered(with event:NSEvent){enter?()}
    override func mouseExited(with event:NSEvent){leave?()}
}
final class AppDelegate:NSObject,NSApplicationDelegate {
    let store:IslandStore;let layout:IslandLayout
    init(store:IslandStore=IslandStore(),layout:IslandLayout=IslandLayout()) {self.store=store;self.layout=layout;super.init()}
    var badge:IslandPanel!;var content:IslandPanel!;var hoverTimer:Timer?;var screen:NSScreen?
    var compactGeometry:CompactIslandGeometry = .single
    let surfaces=QuotaSurfaces()
    var hoverRegion=NSRect.zero
    var monitor:Any?;var globalMonitor:Any?;var motionMonitor:Any?;var globalMotionMonitor:Any?
    var transitionID=UUID();var closing=false
    let windowTransition=IslandWindowTransition()
    let windowCommands=PassthroughSubject<IslandWindowCommand,Never>()
    var dragStart:NSRect?
    var resizeArea:NSRect?
    var dragKind:IslandDragKind?
    var dragDelta=NSSize.zero
    var completionToast:CompletionToastController?
    var questionPrompt:QuestionPromptController?
    private lazy var focus=IslandFocusMonitor{[weak self] muted in self?.setAutomaticSilence(muted)}
    private var focusEpoch=0
    private let pendingMenu=PendingMenuState()
    func setAutomaticSilence(_ muted:Bool) {
        focusEpoch+=1
        pendingMenu.paused=true
        questionPrompt?.silenced=true
        store.onConfirmationSnapshot=nil
        if muted {
            completionToast?.silenced=true
            return
        }
        completionToast?.silenced=false
        // Never reopen the pre-Focus snapshot. A read already in flight may
        // predate an answer, cancellation, disconnect or another mode change.
        let epoch=focusEpoch
        store.onConfirmationSnapshot={ [weak self] in
            guard let self,self.focusEpoch==epoch,!self.store.displaySleeping else{return}
            self.store.onConfirmationSnapshot=nil
            self.pendingMenu.paused=false
            self.questionPrompt?.silenced=false
        }
        // Store captures this callback at read start. Its normal 15-second
        // refresh and wake path retry failed or superseded reads.
        store.requestRefresh()
    }
    @objc private func refreshFocus(){focus.refresh()}
    var liveVoice:LiveVoiceController?
    var compactLeaveAt:Date?
    var nextVisibilityCheck=Date.distantPast
    private var displaySleepState=IslandDisplaySleepState()
    private var visibilityEpoch=0
    func applicationDidFinishLaunching(_ notification:Notification){
        NSApp.setActivationPolicy(.accessory)
        if Bundle.main.object(forInfoDictionaryKey:"CodexIslandChecks") as? Bool != true,
           BackgroundConnection.desktopApp==nil {
            NSApp.terminate(nil);return
        }
        // Prevent duplicate instances without adding a launch agent.
        if NSRunningApplication.runningApplications(withBundleIdentifier:"local.mac.codexisland").count>1 {NSApp.terminate(nil);return}
        AppUpdater.shared.start()
        AutomaticInstall.shared.start()
        surfaces.start(store){ [weak self] in self?.expand(activate:true) }
        surfaces.changed={ [weak self] in self?.ensureVisibility(force:true) }
        badge=panel();badge.hasShadow=false
        content=panel(acceptsKeyboard:true);content.hasShadow=true
        let b=HoverHost(rootView:BadgeView(pendingMenu:pendingMenu,store:store,open:{[weak self] in self?.expand(activate:true)},revealPending:{[weak self] in self?.revealPendingQuestions()},revealVoice:{[weak self] in self?.revealOngoingVoice()}));b.sizingOptions=[]
        b.enter={[weak self]in self?.setCompactHover(true)};badge.contentView=b
        liveVoice=LiveVoiceController(store:store)
        liveVoice?.openChat={[weak self] id in self?.openCodex(id)}
        store.onRealtimeEvent={[weak self] event in self?.liveVoice?.receive(event)}
        store.onBackendLost={[weak self] in self?.liveVoice?.backendLost();self?.questionPrompt?.connectionLost()}
        let c=HoverHost(rootView:IslandView(store:store,layout:layout,collapse:{[weak self]in self?.collapse()},quit:{NSApp.terminate(nil)},drag:{[weak self]kind,phase,delta in self?.drag(kind,phase:phase,delta:delta)},startLiveVoice:{[weak self] id in self?.openLiveVoice(threadID:id)},windowCommands:windowCommands));content.contentView=c
        content.windowCommandHandler={[weak self] command in
            guard let self=self,self.store.expanded,!self.closing,!self.layout.interacting,
                  self.store.previewImage==nil,self.store.queueEditor==nil,!self.store.choosingImages,
                  !self.store.choosingModel,!self.store.choosingConnection else{return false}
            if self.store.showingGPT && command == .searchFiles {return false}
            self.windowCommands.send(command)
            return true
        }
        c.sizingOptions=[]
        completionToast=CompletionToastController(area:{[weak self] in guard let self=self,let screen=self.screen else{return .zero};return self.usableArea(screen)},
            centerX:{[weak self] in self?.screen?.frame.midX ?? 0},
            canPresent:{[weak self] in self?.store.displaySleeping == false && self?.store.confirmationQuestions.isEmpty==true},
            open:{[weak self] notice in self?.openCodex(notice.threadID)})
        store.onCompletion={ [weak self] notices in
            self?.focus.refresh()
            self?.completionToast?.enqueue(notices)
        }
        questionPrompt=QuestionPromptController(store:store,area:{[weak self] in
            guard let self,let screen=self.screen else{return .zero}
            return self.usableArea(screen)
        },anchor:{[weak self] in self?.compactGeometry.hoverFrame ?? .zero},avoiding:{[weak self] in
            guard let self else{return []}
            var occupied:[NSRect]=[]
            if self.store.expanded {occupied.append(self.content.frame)}
            if let voice=self.liveVoice?.panel,voice.isVisible {occupied.append(voice.frame)}
            return occupied
        },open:{[weak self] question in self?.store.openOriginal(threadID:question.threadID)})
        store.onQuestion={ [weak self] in self?.presentQuestion() }
        // Start closed. The monitor always delivers its first result, even
        // when the initial state is unreadable or already muted.
        questionPrompt?.silenced=true
        completionToast?.silenced=true
        questionPrompt?.beforePresent={ [weak self] in self?.focus.refresh() }
        completionToast?.beforePresent={ [weak self] in self?.focus.refresh() }
        focus.readabilityChanged={ [weak self] failed in self?.store.focusReadFailed=failed }
        focus.start()
        for name in [NSNotification.Name.NSSystemClockDidChange,NSNotification.Name.NSSystemTimeZoneDidChange] {
            NotificationCenter.default.addObserver(self,selector:#selector(refreshFocus),name:name,object:nil)
        }
        place()
        // Docking describes the saved expanded position, not whether the app is open.
        if !surfaces.hidden {badge.orderFrontRegardless()}
        recordVisibility(reason:"launched")
        startVisibilityWatchdog()
        NotificationCenter.default.addObserver(self,selector:#selector(quotaPreferenceChanged),name:UserDefaults.didChangeNotification,object:UserDefaults.standard)
        NotificationCenter.default.addObserver(self,selector:#selector(screenChanged),name:NSApplication.didChangeScreenParametersNotification,object:nil)
        let workspace=NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.activeSpaceDidChangeNotification,NSWorkspace.sessionDidBecomeActiveNotification,NSWorkspace.didWakeNotification,NSWorkspace.screensDidWakeNotification] {
            workspace.addObserver(self,selector:#selector(visibilityContextChanged(_:)),name:name,object:nil)
        }
        workspace.addObserver(self,selector:#selector(displaySlept(_:)),name:NSWorkspace.screensDidSleepNotification,object:nil)
        workspace.addObserver(self,selector:#selector(displaySlept(_:)),name:NSWorkspace.willSleepNotification,object:nil)
        workspace.addObserver(self,selector:#selector(desktopTerminated(_:)),name:NSWorkspace.didTerminateApplicationNotification,object:nil)
        DistributedNotificationCenter.default().addObserver(self,selector:#selector(reconnectRequested),name:NSNotification.Name("local.mac.codexisland.reconnect"),object:nil)
        DistributedNotificationCenter.default().addObserver(self,selector:#selector(visibilityContextChanged(_:)),name:NSNotification.Name("com.apple.screenIsUnlocked"),object:nil)
        monitor=NSEvent.addLocalMonitorForEvents(matching:[.keyDown,.leftMouseDown,.rightMouseDown,.otherMouseDown]){[weak self]e in
            if e.type == .keyDown {
                if e.keyCode==53,let editor=e.window?.firstResponder as? NSTextView,editor.hasMarkedText() {return e}
                if let panel=e.window as? IslandPanel,panel.voiceKeyHandler?(e)==true {return nil}
                if e.keyCode==53,let panel=self?.liveVoice?.panel,panel.isVisible,e.window===panel {self?.liveVoice?.hide();return nil}
                if e.keyCode==53,let panel=self?.questionPrompt?.panel,panel.isVisible,e.window===panel {panel.makeFirstResponder(nil);return nil}
                if self?.content.handleWindowCommand(e)==true {return nil}
                if e.keyCode==53 {
                    guard let self,e.window === self.content || e.window === self.badge else{return e}
                    if e.window?.firstResponder is IslandTerminalView {return e}
                    if self.store.choosingModel {return e};if self.store.previewImage != nil {self.store.previewImage=nil} else if self.store.queueEditor != nil {self.store.closeQueueEditor()} else {self.collapse()};return nil}
            } else if self?.questionPrompt?.interceptPress(e)==true || self?.handleLocalMouseDown(e)==true {return nil}
            return e
        }
        globalMonitor=NSEvent.addGlobalMonitorForEvents(matching:[.leftMouseDown,.rightMouseDown,.otherMouseDown]){[weak self] event in
            self?.handleGlobalMouseDown(event)
        }
        // Pointer movement drives hover immediately; the low-frequency watchdog
        // only recovers missed events and window visibility.
        motionMonitor=NSEvent.addLocalMonitorForEvents(matching:[.mouseMoved,.leftMouseDragged]){[weak self] event in self?.pointerMoved();return event}
        globalMotionMonitor=NSEvent.addGlobalMonitorForEvents(matching:.mouseMoved){[weak self] _ in self?.pointerMoved()}
    }
    // Pointer and workspace events drive the normal UI path. The low-frequency
    // watchdog only repairs missed notifications; it is canceled while asleep.
    private func startVisibilityWatchdog(){
        hoverTimer?.invalidate();hoverTimer=nil
        guard !store.displaySleeping else{return}
        let timer=Timer(timeInterval:12,repeats:true){[weak self] _ in
            guard let self,!self.store.displaySleeping else{return}
            self.completionToast?.presentNextIfPossible()
            let mouse=NSEvent.mouseLocation
            if self.store.compactHovered || self.hoverRegion.contains(mouse) || self.badge.frame.contains(mouse) {self.updateHover(mouse:mouse)}
            self.ensureVisibility()
        }
        timer.tolerance=3;RunLoop.main.add(timer,forMode:.common);hoverTimer=timer
    }
    // A missing mouse-up during an active drag needs a fast watchdog, not an
    // all-day heartbeat. No callback is scheduled while a drag is not active.
    private var dragRecovery:DispatchWorkItem?
    private func checkDragRecovery(){
        dragRecovery?.cancel();dragRecovery=nil
        guard !store.displaySleeping,layout.interacting else{return}
        let work=DispatchWorkItem{[weak self] in
            guard let self,!self.store.displaySleeping,self.layout.interacting else{return}
            if NSEvent.pressedMouseButtons & 1 == 0 {self.finishDrag()} else {self.checkDragRecovery()}
        }
        dragRecovery=work;DispatchQueue.main.asyncAfter(deadline:.now()+0.5,execute:work)
    }
    func panel(acceptsKeyboard:Bool=false)->IslandPanel{let style:NSWindow.StyleMask=acceptsKeyboard ? [.borderless]:[.borderless,.nonactivatingPanel];let p=IslandPanel(contentRect:.zero,styleMask:style,backing:.buffered,defer:false);p.acceptsMouseMovedEvents=true;p.isOpaque=false;p.backgroundColor = .clear;p.level = .statusBar;p.collectionBehavior=IslandPanel.overlayBehavior;p.hidesOnDeactivate=false;p.isReleasedWhenClosed=false;p.isMovable=false;p.animationBehavior = .none;return p}
    @objc func screenChanged(){guard !store.displaySleeping else{return};transitionID=UUID();windowTransition.cancel();closing=false;restoreContentLayer();dragStart=nil;layout.interacting=false;layout.snapReady=false;place();completionToast?.reposition();ensureVisibility(force:true,reason:"screenChanged")}
    // Do not treat a Space change, session activation or dark wake as proof that
    // the physical screen is awake. Query actual display state only on system wake.
    private func physicalDisplaysAsleep()->Bool? {
        let ids=NSScreen.screens.compactMap{($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value}
        guard !ids.isEmpty else{return nil}
        return ids.allSatisfy{CGDisplayIsAsleep($0) != 0}
    }
    @objc func visibilityContextChanged(_ note:Notification){
        let event:IslandDisplaySleepState.Event
        if note.name==NSWorkspace.didWakeNotification {event = .systemDidWake(displaysAsleep:physicalDisplaysAsleep())}
        else if note.name==NSWorkspace.screensDidWakeNotification {event = .screensDidWake}
        else if note.name==NSNotification.Name("com.apple.screenIsUnlocked") {event = .userUnlocked(displaysAsleep:physicalDisplaysAsleep())}
        else {event = .contextChanged}
        displaySleepState.apply(event)
        guard !displaySleepState.paused else{return}
        let wasSleeping=store.displaySleeping
        if wasSleeping {
            store.setDisplaySleeping(false);focus.start();startVisibilityWatchdog()
        } else {focus.refresh()}
        // A delayed Space callback must not reorder a panel after another sleep.
        visibilityEpoch+=1;let epoch=visibilityEpoch
        DispatchQueue.main.asyncAfter(deadline:.now()+0.2){[weak self] in
            guard let self,self.visibilityEpoch==epoch,!self.store.displaySleeping,!self.displaySleepState.paused else{return}
            self.ensureVisibility(force:true,reason:"desktopContextChanged")
        }
    }
    @objc func displaySlept(_ note:Notification){
        displaySleepState.apply(note.name==NSWorkspace.willSleepNotification ? .systemWillSleep:.screensDidSleep)
        visibilityEpoch+=1
        guard !store.displaySleeping else{return}
        hoverTimer?.invalidate();hoverTimer=nil;dragRecovery?.cancel();dragRecovery=nil
        focus.suspend()
        if liveVoice?.ongoing==true {liveVoice?.end()}
        store.setDisplaySleeping(true)
        questionPrompt?.synchronize()
        compactLeaveAt=nil;store.compactHovered=false
        if layout.interacting {layout.remember(frame:content.frame);layout.interacting=false;layout.snapReady=false;dragStart=nil;resizeArea=nil;dragKind=nil}
        transitionID=UUID();windowTransition.cancel();closing=false;restoreContentLayer()
    }
    @objc func desktopTerminated(_ notification:Notification){
        guard let desktop=notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              desktop.bundleIdentifier=="com.openai.codex",
              BackgroundConnection.desktopApp==nil else{return}
        NSApp.terminate(nil)
    }
    @objc func reconnectRequested(){
        guard !store.displaySleeping else{return}
        store.backend.reconnectNow();store.requestRefresh()
    }
    func pointerMoved(){
        guard !store.displaySleeping else{return}
        let mouse=NSEvent.mouseLocation
        // Ignore unrelated pointer motion outside the compact island.
        guard store.compactHovered || hoverRegion.contains(mouse) || badge.frame.contains(mouse) else{return}
        let previousLeave=compactLeaveAt
        updateHover(mouse:mouse)
        if previousLeave==nil,compactLeaveAt != nil {
            let leftAt=compactLeaveAt
            DispatchQueue.main.asyncAfter(deadline:.now()+0.2){[weak self] in
                guard let self=self,!self.store.displaySleeping,self.compactLeaveAt==leftAt else{return};self.updateHover(mouse:NSEvent.mouseLocation)
            }
        }
    }
    func ensureVisibility(force:Bool=false,reason:String="hiddenWindow"){
        guard !store.displaySleeping,!displaySleepState.paused,badge != nil,content != nil,!closing,!windowTransition.isRunning,!layout.interacting,!store.choosingImages,!store.choosingModel else{return}
        if !force,Date()<nextVisibilityCheck {return}
        nextVisibilityCheck=Date().addingTimeInterval(1)
        questionPrompt?.synchronize(force:force)
        if surfaces.hidden && !store.expanded {badge.orderOut(nil);return}
        let target=store.expanded ? content!:badge!
        guard force || NSApp.isHidden || !target.isVisible || !target.isOnActiveSpace else{return}
        if force {place()}
        if NSApp.isHidden {NSApp.unhideWithoutActivation()}
        target.level = .statusBar
        target.collectionBehavior=IslandPanel.overlayBehavior
        restoreContentLayer()
        if store.expanded {badge.orderOut(nil)} else {content.orderOut(nil)}
        target.orderFrontRegardless()
        recordVisibility(reason:reason)
    }
    func recordVisibility(reason:String){
        guard badge != nil,content != nil,!store.previewOnly,!CommandLine.arguments.contains("--layout-test") else{return}
        let value:[String:Any]=["at":Date().timeIntervalSince1970,"reason":reason,"expanded":store.expanded,"closing":closing,"transitioning":windowTransition.isRunning,
            "badgeVisible":badge.isVisible,"badgeOnActiveSpace":badge.isOnActiveSpace,"badgeFrame":NSStringFromRect(badge.frame),
            "cameraWidth":compactGeometry.cameraWidth,"wingWidth":CompactIslandGeometry.controlWidth,
            "contentVisible":content.isVisible,"contentOnActiveSpace":content.isOnActiveSpace,"contentFrame":NSStringFromRect(content.frame),
            "applicationHidden":NSApp.isHidden,"version":Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""]
        let file=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/CodexIsland/visibility.json")
        if let data=try? JSONSerialization.data(withJSONObject:value,options:.sortedKeys) {try? data.write(to:file,options:.atomic);try? FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)}
    }
    func usableArea(_ screen:NSScreen)->NSRect {
        let f=screen.frame
        let menu=screen.safeAreaInsets.top>0 ? screen.safeAreaInsets.top:max(f.maxY-screen.visibleFrame.maxY,25)
        return NSRect(x:screen.visibleFrame.minX+12,y:screen.visibleFrame.minY+8,
                      width:screen.visibleFrame.width-24,height:f.maxY-menu+1-screen.visibleFrame.minY-8)
    }
    func containingScreen(_ frame:NSRect)->NSScreen? {
        NSScreen.screens.max {a,b in
            let x=a.frame.intersection(frame),y=b.frame.intersection(frame)
            return (x.isNull ? 0:x.width*x.height)<(y.isNull ? 0:y.width*y.height)
        }
    }
    func dockFrame(size:NSSize)->NSRect {
        guard let s=screen else{return content.frame}
        return IslandGeometry.docked(size:size,badge:badge.frame,in:usableArea(s))
    }
    private var quotaEnabled:Bool {UserDefaults.standard.object(forKey:"islandQuotaVisible") as? Bool ?? true}
    private var priorQuotaVisibility:Bool?
    @objc private func quotaPreferenceChanged(){
        DispatchQueue.main.async { [weak self] in
            guard let self,!self.store.displaySleeping,self.priorQuotaVisibility != self.quotaEnabled else{return}
            self.place()
        }
    }
    func place(){
        priorQuotaVisibility=quotaEnabled
        screen=CompactIslandPlacement.primaryScreen
        guard let s=screen else{return}
        let geometry=CompactIslandGeometry(.layout(on:s),quotaVisible:quotaEnabled)
        if compactGeometry != geometry {
            compactGeometry=geometry
            if let host=badge.contentView as? HoverHost<BadgeView> {
                host.rootView=BadgeView(pendingMenu:pendingMenu,store:store,geometry:geometry,open:{[weak self] in self?.expand(activate:true)},revealPending:{[weak self] in self?.revealPendingQuestions()},revealVoice:{[weak self] in self?.revealOngoingVoice()})
            }
        }
        let badgeFrame=geometry.displayFrame(hovered:store.compactHovered)
        if badge.frame != badgeFrame {badge.setFrame(badgeFrame,display:badge.isVisible)}
        surfaces.layout(geometry.frame)
        hoverRegion=geometry.hoverFrame
        let frame:NSRect
        if !layout.saved.docked,let x=layout.saved.x,let y=layout.saved.y {
            let previous=NSRect(origin:NSPoint(x:x,y:y),size:layout.size)
            frame=IslandGeometry.clamped(previous,in:usableArea(containingScreen(previous) ?? s))
        } else {frame=dockFrame(size:layout.size)}
        if content.frame != frame {content.setFrame(frame,display:content.isVisible)}
        questionPrompt?.reposition()
    }
    func drag(_ kind:IslandDragKind,phase:IslandDragPhase,delta:NSSize){
        if phase == .began {
            dragKind=kind;dragDelta = .zero
            layout.interacting=true;layout.snapReady=false;dragStart=content.frame;checkDragRecovery()
            resizeArea=usableArea(containingScreen(content.frame) ?? screen!)
            // Finish any opening morph before changing the native window frame.
            transitionID=UUID();closing=false
            windowTransition.cancel();restoreContentLayer();content.hasShadow=true;badge.orderOut(nil)
            return
        }
        guard let original=dragStart else{return}
        defer {questionPrompt?.reposition()}
        dragDelta=delta
        switch kind {
        case .divider:break
        case .resize:
            guard let area=resizeArea else{return}
            content.setFrame(IslandGeometry.resized(original,delta:delta,in:area),display:true)
            layout.remember(frame:content.frame)
        case .move:
            layout.saved.docked=false
            var proposed=original.offsetBy(dx:delta.width,dy:delta.height)
            let target=dockFrame(size:proposed.size)
            layout.snapReady=IslandGeometry.shouldSnap(proposed,to:target)
            if phase == .ended {
                if layout.snapReady {proposed=target;layout.saved.docked=true}
                else if let s=containingScreen(proposed) {proposed=IslandGeometry.clamped(proposed,in:usableArea(s))}
            }
            content.setFrame(proposed,display:true)
        }
        if phase == .ended {
            layout.remember(frame:content.frame)
            layout.snapReady=false;layout.interacting=false;dragRecovery?.cancel();dragRecovery=nil;dragStart=nil;resizeArea=nil;dragKind=nil
        }
    }
    func finishDrag(){
        guard let kind=dragKind else{layout.interacting=false;return}
        drag(kind,phase:.ended,delta:dragDelta)
    }
    func restoreContentLayer(){
        guard let layer=content?.contentView?.layer else{return}
        CATransaction.begin();CATransaction.setDisableActions(true)
        layer.transform=CATransform3DIdentity;layer.opacity=1
        CATransaction.commit()
    }
    private func openCodex(_ thread:String) {
        store.chatMode = .codex
        store.choose(thread)
        expand(activate:true)
    }
    func expand(activate:Bool=false){
        liveVoice?.hide();compactLeaveAt=nil
        let wasExpanded=store.expanded
        // Repeated clicks focus the destination without restarting its animation.
        if wasExpanded && !closing {
            if !windowTransition.isRunning {restoreContentLayer()}
            content.orderFrontRegardless()
            if activate {NSApp.activate(ignoringOtherApps:true);content.makeKeyAndOrderFront(nil)}
            return
        }
        let token=UUID();transitionID=token
        store.expanded=true;closing=false
        if !store.backendReady || store.quota?.remaining(at:Date())==nil {store.refreshWidgetQuota()}
        if !windowTransition.isRunning {restoreContentLayer();content.hasShadow=true}
        let anchor=windowTransition.morphAnchor ?? badge.frame
        windowTransition.morph(window:content,anchor:anchor,
                               opening:true,reducedMotion:NSWorkspace.shared.accessibilityDisplayShouldReduceMotion){[weak self] in
            guard let self=self,self.transitionID==token,self.store.expanded else{return}
            self.badge.orderOut(nil)
            self.store.compactHovered=false
            self.badge.setFrame(self.compactGeometry.frame,display:false)
            self.recordVisibility(reason:"opened")
        }
        badge.orderOut(nil)
        if !content.isVisible {content.orderFrontRegardless()}
        if activate {NSApp.activate(ignoringOtherApps:true);content.makeKey()}
        store.requestRefresh(urgent:false)
    }
    func collapse(){
        guard store.expanded,store.previewImage==nil,!store.choosingImages,!store.choosingModel,!store.choosingConnection,!layout.interacting else{return}
        store.attentionQuestion=nil;layout.remember(frame:content.frame)
        // Keep the body mounted until the outline returns to the compact island.
        store.expanded=false;closing=true
        let token=UUID();transitionID=token
        let anchor=windowTransition.morphAnchor ?? compactGeometry.displayFrame(hovered:store.compactHovered)
        windowTransition.morph(window:content,anchor:anchor,
                               opening:false,reducedMotion:NSWorkspace.shared.accessibilityDisplayShouldReduceMotion){[weak self] in
            guard let self=self,self.transitionID==token,!self.store.expanded,self.closing else{return}
            self.content.orderOut(nil);self.restoreContentLayer()
            self.store.expanded=false;self.closing=false
            self.badge.setFrame(anchor,display:true)
            if !self.surfaces.hidden {self.badge.orderFrontRegardless()};self.recordVisibility(reason:"collapsed")
        }
    }
    func updateHover(mouse:NSPoint){
        guard !surfaces.hidden else{return}
        guard !store.expanded,!closing,!windowTransition.isRunning else{return}
        let inside=IslandGeometry.compactContains(mouse,in:hoverRegion) || IslandGeometry.compactContains(mouse,in:badge.frame)
        if inside {compactLeaveAt=nil;setCompactHover(true)}
        else if store.compactHovered {
            if compactLeaveAt==nil {compactLeaveAt=Date()}
            if Date().timeIntervalSince(compactLeaveAt!)>0.18 {setCompactHover(false)}
        }
    }
    func setCompactHover(_ hovered:Bool){
        guard !store.expanded,store.compactHovered != hovered else{return}
        store.compactHovered=hovered
        // Grow down only. Neither wing nor face moves under the pointer.
        badge?.setFrame(compactGeometry.displayFrame(hovered:hovered),display:true)
    }
    func openTasksAtCompactPoint(_ mouse:NSPoint)->Bool {
        guard !surfaces.hidden,(!store.expanded || closing),compactGeometry.target(at:mouse,hovered:store.compactHovered) == .tasks else{return false}
        expand(activate:true);return true
    }
    func handleCompactMouseDown(_ event:NSEvent)->Bool {
        // A local event already has an owning window. In particular, never
        // dismiss a question or steal its first press because the global cursor
        // still points at the island (or overlaps an animated window).
        guard event.type == .leftMouseDown,let window=event.window,window === badge else{return false}
        return openTasksAtCompactPoint(window.convertPoint(toScreen:event.locationInWindow))
    }
    func handleLocalMouseDown(_ event:NSEvent,fallbackMouse:NSPoint?=nil)->Bool {
        guard [.leftMouseDown,.rightMouseDown,.otherMouseDown].contains(event.type) else{return false}
        if let window=event.window,completionToast?.owns(window)==true {return false}
        if handleCompactMouseDown(event) {return true}
        guard !store.choosingModel else{return false}
        // A queued click owns its original window coordinates. The cursor may
        // already have moved outside by the time the main queue handles it.
        let mouse=event.window.map{$0.convertPoint(toScreen:event.locationInWindow)} ?? fallbackMouse ?? NSEvent.mouseLocation
        outsideClick(mouse:mouse,eventWindow:event.window)
        return false
    }
    static func globalEventPoint(_ event:NSEvent,fallback:NSPoint)->NSPoint {
        // A global monitor can run after the cursor has moved/restored. Quartz
        // preserves the coordinates of the actual click, with a top-left origin.
        guard let point=event.cgEvent?.location,let primary=NSScreen.screens.first else{return fallback}
        return NSPoint(x:point.x,y:primary.frame.maxY-point.y)
    }
    func handleGlobalMouseDown(_ event:NSEvent,fallbackMouse:NSPoint?=nil){
        guard !store.displaySleeping,[.leftMouseDown,.rightMouseDown,.otherMouseDown].contains(event.type) else{return}
        let mouse=Self.globalEventPoint(event,fallback:fallbackMouse ?? NSEvent.mouseLocation)
        if event.type == .leftMouseDown,openTasksAtCompactPoint(mouse) {return}
        outsideClick(mouse:mouse)
    }
    private func revealOngoingVoice(){
        guard !store.displaySleeping,liveVoice?.ongoing==true else{return}
        openLiveVoice()
    }
    func openLiveVoice(threadID:String?=nil){
        guard let screen=screen else{return}
        liveVoice?.show(anchor:compactGeometry.frame,area:usableArea(screen),threadID:threadID)
        questionPrompt?.reposition()
    }
    func presentQuestion(){questionPrompt?.presentPending()}
    private func revealPendingQuestions(){
        questionPrompt?.revealPending()
    }
    func outsideClick(mouse:NSPoint,eventWindow:NSWindow?=nil){
        if let panel=questionPrompt?.panel,eventWindow === panel || (panel.isVisible && panel.frame.contains(mouse)) {return}
        if let panel=liveVoice?.panel,panel.isVisible,!panel.frame.contains(mouse),!badge.frame.contains(mouse) {liveVoice?.hide()}
        guard store.expanded,IslandGeometry.shouldCollapseOnClick(mouse:mouse,window:content.frame,hover:hoverRegion,interacting:layout.interacting) else{return}
        // Native model menus and preview popovers can live outside the panel.
        if let window=eventWindow,window !== content,window !== badge,window.isVisible,window.frame.contains(mouse) {return}
        store.previewImage=nil;store.choosingConnection=false;store.choosingModel=false
        collapse()
    }
    func applicationShouldHandleReopen(_ sender:NSApplication,hasVisibleWindows flag:Bool)->Bool{expand(activate:true);return false}
    func applicationShouldTerminate(_ sender:NSApplication)->NSApplication.TerminateReply {
        if liveVoice?.prepareForTermination({sender.reply(toApplicationShouldTerminate:true)})==true {
            return .terminateLater
        }
        return .terminateNow
    }
    func applicationWillTerminate(_ notification:Notification){for terminal in store.workspace.terminals.values {terminal.close()};store.backend.close();hoverTimer?.invalidate();NSWorkspace.shared.notificationCenter.removeObserver(self);DistributedNotificationCenter.default().removeObserver(self);for m in [monitor,globalMonitor,motionMonitor,globalMotionMonitor].compactMap({$0}) {NSEvent.removeMonitor(m)}}
}
if CommandLine.arguments.count==2,CommandLine.arguments[1]=="--version" {
    let info=Bundle.main.infoDictionary ?? [:]
    print("CodexIsland \(info["CFBundleShortVersionString"] ?? "?") (\(info["CFBundleVersion"] ?? "?"))")
    exit(0)
}
if let code=ImageThumbnailWorker.commandLineExitCode() {exit(code)}
#if CODEX_ISLAND_CHECKS
runIslandCommandLineChecks()
#endif
let app=NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate=AppDelegate();app.delegate=delegate;app.run()
