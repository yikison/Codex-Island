import AppKit
import SwiftUI

// Geometry matches the installed client's compact power control: 24 pt track,
// 28 pt white thumb and 4 pt detents. Motion runs only during a short transition.
final class ReasoningSliderControl:NSControl {
    var options:[ReasoningOption]=[]
    private(set) var selectedIndex=0
    private(set) var previewIndex:Int?
    private(set) var tracking=false
    private var hoveringIndex:Int?
    private var trackingArea:NSTrackingArea?
    private var thumbIndex:CGFloat?
    private var thumbTarget:CGFloat?
    private var motion:Timer?
    var onPreview:((String?)->Void)?
    var onCommit:((String)->Void)?
    var onConfirm:(()->Void)?
    var acceptSelection:((String)->String?)?
    override var acceptsFirstResponder:Bool {isEnabled && options.count>1}
    override func acceptsFirstMouse(for event:NSEvent?)->Bool {
        (acceptSelection != nil && isEnabled) || super.acceptsFirstMouse(for:event)
    }
    override var isFlipped:Bool {true}
    override var intrinsicContentSize:NSSize {NSSize(width:230,height:32)}
    var visibleIndex:Int {previewIndex ?? selectedIndex}
    var travel:CGFloat {max(1,bounds.width-28)}
    func position(_ index:Int)->CGFloat {14+CGFloat(index)*travel/CGFloat(max(1,options.count-1))}
    func index(at x:CGFloat)->Int {max(0,min(options.count-1,Int(((x-14)/travel*CGFloat(max(0,options.count-1))).rounded())))}
    func configure(options:[ReasoningOption],selected:String?,enabled:Bool){
        let changedOptions=self.options != options
        if changedOptions {cancelTracking();self.options=options;hoveringIndex=nil}
        let next=options.firstIndex{$0.id==selected} ?? 0
        if selectedIndex != next {
            if acceptSelection != nil && tracking {cancelTracking()}
            selectedIndex=next;needsDisplay=true
        }
        isEnabled=enabled && options.count>1
        if !isEnabled {cancelTracking()}
        moveThumb(animated:!changedOptions && isEnabled)
        setAccessibilityIdentifier("island-reasoning-slider")
        setAccessibilityElement(true);setAccessibilityRole(.slider)
        setAccessibilityLabel("推理强度")
        setAccessibilityHelp("左右拖动切换档位；也可按左右方向键，回车完成")
        needsDisplay=true
    }
    override func accessibilityValue()->Any? {NSNumber(value:visibleIndex)}
    override func accessibilityMinValue()->Any? {0}
    override func accessibilityMaxValue()->Any? {max(0,options.count-1)}
    override func accessibilityValueDescription()->String? {options.indices.contains(visibleIndex) ? options[visibleIndex].name:nil}
    override func setAccessibilityValue(_ value:Any?){
        guard isEnabled,let number=value as? NSNumber else{return}
        commit(max(0,min(options.count-1,number.intValue)))
    }
    override func accessibilityPerformIncrement()->Bool {guard isEnabled else{return false};commit(min(options.count-1,selectedIndex+1));return true}
    override func accessibilityPerformDecrement()->Bool {guard isEnabled else{return false};commit(max(0,selectedIndex-1));return true}
    override func updateTrackingAreas(){
        super.updateTrackingAreas();if let area=trackingArea {removeTrackingArea(area)}
        let area=NSTrackingArea(rect:.zero,options:[.activeInKeyWindow,.inVisibleRect,.mouseMoved,.mouseEnteredAndExited],owner:self,userInfo:nil)
        addTrackingArea(area);trackingArea=area
    }
    override func mouseMoved(with event:NSEvent){
        guard isEnabled,!options.isEmpty else{return}
        let next=index(at:convert(event.locationInWindow,from:nil).x)
        if hoveringIndex != next {hoveringIndex=next;toolTip=options[next].name;needsDisplay=true}
    }
    override func mouseExited(with event:NSEvent){hoveringIndex=nil;needsDisplay=true}
    override func mouseDown(with event:NSEvent){
        guard isEnabled,!options.isEmpty else{return}
        if acceptSelection != nil {
            guard window?.isVisible==true,!isHiddenOrHasHiddenAncestor else{return}
            if NSApp.isActive,window?.isKeyWindow==true {window?.makeFirstResponder(self)}
        } else {window?.makeFirstResponder(self)}
        tracking=true
        preview(at:convert(event.locationInWindow,from:nil).x)
    }
    override func mouseDragged(with event:NSEvent){guard tracking else{return};preview(at:convert(event.locationInWindow,from:nil).x)}
    override func mouseUp(with event:NSEvent){
        guard tracking else{return}
        if acceptSelection != nil && (window?.isVisible != true || isHiddenOrHasHiddenAncestor) {
            cancelTracking();return
        }
        let next=index(at:convert(event.locationInWindow,from:nil).x)
        tracking=false;commit(next)
    }
    func preview(at x:CGFloat){
        guard !options.isEmpty else{return};let next=index(at:x)
        if previewIndex != next {
            previewIndex=next;moveThumb(animated:acceptSelection==nil);onPreview?(options[next].id);needsDisplay=true
        }
    }
    func cancelTracking(){
        let hadPreview=previewIndex != nil
        tracking=false;previewIndex=nil;needsDisplay=true
        moveThumb()
        if hadPreview {onPreview?(nil)}
    }
    func commit(_ index:Int){
        guard isEnabled,options.indices.contains(index) else{return}
        let previous=selectedIndex
        tracking=false;previewIndex=nil;needsDisplay=true
        if let acceptSelection {
            if index != previous,let accepted=acceptSelection(options[index].id),
               let actual=options.firstIndex(where:{$0.id==accepted}) {selectedIndex=actual}
            moveThumb(animated:false)
            onPreview?(options[selectedIndex].id)
            if previous != selectedIndex {NSAccessibility.post(element:self,notification:.valueChanged)}
            return
        }
        selectedIndex=index;onPreview?(nil)
        moveThumb()
        if previous != index {onCommit?(options[index].id);NSAccessibility.post(element:self,notification:.valueChanged)}
    }
    override func keyDown(with event:NSEvent){
        guard isEnabled else{super.keyDown(with:event);return}
        switch event.keyCode {
        case 123,125:commit(max(0,visibleIndex-1))
        case 124,126:commit(min(options.count-1,visibleIndex+1))
        case 115:commit(0)
        case 119:commit(options.count-1)
        case 36,76:onConfirm?()
        case 53:
            if tracking {cancelTracking()}
            else if acceptSelection != nil {onConfirm?()}
            else {super.keyDown(with:event)}
        default:super.keyDown(with:event)
        }
    }
    private func moveThumb(animated:Bool=true){
        let target=CGFloat(visibleIndex)
        guard thumbTarget != target || !animated else{return}
        motion?.invalidate();motion=nil;thumbTarget=target
        guard animated,window != nil,!NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let start=thumbIndex,abs(start-target)>0.001 else{thumbIndex=target;needsDisplay=true;return}
        let began=ProcessInfo.processInfo.systemUptime,duration=tracking ? 0.15:0.25
        let timer=Timer(timeInterval:1.0/60.0,repeats:true){[weak self] timer in
            guard let self=self else{timer.invalidate();return}
            let fraction=min(1,(ProcessInfo.processInfo.systemUptime-began)/duration)
            let eased=1-pow(1-fraction,3)
            self.thumbIndex=start+(target-start)*eased;self.needsDisplay=true
            if fraction>=1 {timer.invalidate();self.motion=nil}
        }
        motion=timer;RunLoop.main.add(timer,forMode:.common)
    }
    deinit {motion?.invalidate()}
    override func viewDidMoveToWindow(){super.viewDidMoveToWindow();if window==nil {cancelTracking();moveThumb(animated:false)}}
    override func resignFirstResponder()->Bool {
        if acceptSelection==nil {cancelTracking()}
        return super.resignFirstResponder()
    }
    override func viewDidChangeEffectiveAppearance(){
        super.viewDidChangeEffectiveAppearance()
        needsDisplay=true
    }
    private static let trackColor=ChatAppearance.adaptive(0.90,0.29)
    private static let thumbColor=ChatAppearance.adaptive(1,0.79)
    override func draw(_ dirtyRect:NSRect){
        if acceptSelection==nil {super.draw(dirtyRect)}
        let track=NSRect(x:2,y:(bounds.height-24)/2,width:max(1,bounds.width-4),height:24)
        let shape=NSBezierPath(roundedRect:track,xRadius:12,yRadius:12)
        Self.trackColor.setFill();shape.fill()
        guard !options.isEmpty else{return}
        let x=14+(thumbIndex ?? CGFloat(visibleIndex))*travel/CGFloat(max(1,options.count-1)),maximum=["max","ultra"].contains(options[visibleIndex].id)
        NSGraphicsContext.saveGraphicsState();shape.addClip()
        let filled=NSRect(x:track.minX,y:track.minY,width:max(0,x-track.minX),height:24)
        if maximum {
            NSGradient(colors:[NSColor(calibratedRed:0.59,green:0.39,blue:0.95,alpha:1),NSColor(calibratedRed:0.73,green:0.58,blue:1,alpha:1),NSColor(calibratedRed:0.48,green:0.20,blue:0.86,alpha:1)])?.draw(in:filled,angle:0)
        } else {NSColor.systemBlue.setFill();filled.fill()}
        for index in options.indices {
            let size:CGFloat=hoveringIndex==index && index != visibleIndex ? 7:4
            let point=NSRect(x:position(index)-size/2,y:bounds.midY-size/2,width:size,height:size)
            (index<=visibleIndex ? NSColor.white.withAlphaComponent(0.35):NSColor(calibratedWhite:0.55,alpha:0.65)).setFill()
            NSBezierPath(ovalIn:point).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        NSColor.black.withAlphaComponent(0.08).setStroke();shape.lineWidth=0.5;shape.stroke()
        let diameter:CGFloat=tracking || hoveringIndex==visibleIndex ? 30:28
        let thumb=NSBezierPath(ovalIn:NSRect(x:x-diameter/2,y:bounds.midY-diameter/2,width:diameter,height:diameter))
        NSGraphicsContext.saveGraphicsState()
        let shadow=NSShadow();shadow.shadowColor=NSColor.black.withAlphaComponent(0.12);shadow.shadowBlurRadius=2;shadow.shadowOffset=NSSize(width:0,height:-0.5);shadow.set()
        Self.thumbColor.setFill();thumb.fill();NSGraphicsContext.restoreGraphicsState()
        NSColor.black.withAlphaComponent(0.16).setStroke();thumb.lineWidth=0.5;thumb.stroke()
        if window?.firstResponder === self && !tracking {NSColor.keyboardFocusIndicatorColor.withAlphaComponent(0.55).setStroke();thumb.lineWidth=1.5;thumb.stroke()}
    }
}

struct ReasoningSlider:NSViewRepresentable {
    var options:[ReasoningOption]
    var selected:String?
    var enabled:Bool
    var preview:(String?)->Void
    var commit:(String)->Void
    var confirm:()->Void
    func makeNSView(context:Context)->ReasoningSliderControl {ReasoningSliderControl()}
    func updateNSView(_ view:ReasoningSliderControl,context:Context){
        view.onPreview=preview;view.onCommit=commit;view.onConfirm=confirm
        view.configure(options:options,selected:selected,enabled:enabled)
    }
}

// Keep all drag feedback in AppKit. Only a completed gesture needs a plan update.
struct GPTEffortSlider:NSViewRepresentable {
    var options:[ReasoningOption]
    var selected:String?
    var enabled:Bool
    var commit:(String)->String?
    var confirm:()->Void

    func makeNSView(context:Context)->Container {Container()}
    func updateNSView(_ view:Container,context:Context) {
        view.slider.acceptSelection=commit
        view.slider.onConfirm=confirm
        view.slider.onPreview={[weak view] effort in view?.show(effort ?? selected)}
        view.slider.configure(options:options,selected:selected,enabled:enabled)
        if !view.slider.tracking {view.show(selected)}
    }

    final class Container:NSView {
        let slider=ReasoningSliderControl()
        let label=NSTextField(labelWithString:"")

        init() {
            super.init(frame:.zero)
            slider.cell=NSActionCell()
            label.alignment = .center
            label.font = .systemFont(ofSize:16,weight:.medium)
            label.textColor = .systemBlue
            addSubview(label)
            addSubview(slider)
        }
        required init?(coder:NSCoder) {nil}
        override var intrinsicContentSize:NSSize {NSSize(width:230,height:57)}
        override func layout() {
            super.layout()
            slider.frame=NSRect(x:0,y:0,width:bounds.width,height:32)
            label.frame=NSRect(x:0,y:38,width:bounds.width,height:19)
        }
        func show(_ effort:String?) {
            let text=effort.map(ReasoningOption.name) ?? "默认"
            if label.stringValue != text {label.stringValue=text}
        }
    }
}
