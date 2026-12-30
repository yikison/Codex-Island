import AppKit
import QuartzCore

final class IslandWindowTransition {
    private(set) var isRunning=false
    private(set) var generation=0
    private weak var fadingLayer:CALayer?
    private var completionWork:DispatchWorkItem?
    private var morphSurface:IslandMorphSurface?
    private var restingSurface:IslandMorphSurface?
    private static let key="islandWindowFade"

    static func frameRateRange(for window:NSWindow)->CAFrameRateRange {
        guard let screen=window.screen ?? NSScreen.main else{return .default}
        let interval=screen.minimumRefreshInterval
        let screenMaximum=Float(screen.maximumFramesPerSecond)
        let modeMaximum=interval.isFinite && interval>0 ? Float((1/interval).rounded()):screenMaximum
        let maximum=min(screenMaximum,modeMaximum)
        guard maximum>0 else{return .default}
        // Request the active screen mode's cadence for short window motion.
        // Core Animation still coordinates the actual rate with the compositor.
        return CAFrameRateRange(minimum:min(60,maximum),maximum:maximum,preferred:maximum)
    }

    // The native frame and hit regions stay put. Begin each reversal from the
    // currently rendered opacity so a quick click cannot flash the full panel.
    func fade(window:NSWindow,opening:Bool,reducedMotion:Bool,completion:@escaping()->Void){
        let view=window.contentView
        view?.wantsLayer=true
        let layer=view?.layer
        let continuing=isRunning && fadingLayer === layer
        let from=continuing ? (layer?.presentation()?.opacity ?? layer?.opacity ?? 1):(opening ? 0:1)
        cancel()
        guard !reducedMotion,let layer else{completion();return}
        let to:Float=opening ? 1:0
        let duration=opening ? 0.15:0.11
        let token=generation
        isRunning=true;fadingLayer=layer
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity=to
        let animation=CABasicAnimation(keyPath:"opacity")
        animation.fromValue=from;animation.toValue=to
        animation.duration=duration
        animation.timingFunction=CAMediaTimingFunction(name:.easeOut)
        animation.preferredFrameRateRange=Self.frameRateRange(for:window)
        layer.add(animation,forKey:Self.key)
        CATransaction.commit()
        finish(after:duration,generation:token) {
            completion()
            Self.reset(layer)
        }
    }

    func morph(window:NSWindow,anchor:NSRect,opening:Bool,reducedMotion:Bool,
               completion:@escaping()->Void) {
        guard !reducedMotion,let view=window.contentView,
              !anchor.isEmpty,!window.frame.isEmpty else {
            cancel();completion();return
        }
        view.wantsLayer=true
        guard let content=view.layer else{cancel();completion();return}
        let geometry=IslandMorphGeometry(anchor:anchor,destination:window.frame)
        let continuing=morphSurface?.matches(window:window,content:content,geometry:geometry)==true
        let surface:IslandMorphSurface
        if continuing,let existing=morphSurface {
            surface=existing
            invalidateCompletion()
        } else if let reused=restingSurface,reused.matches(window:window,content:content,geometry:geometry) {
            invalidateCompletion()
            restingSurface=nil
            surface=reused
        } else {
            cancel()
            surface=IslandMorphSurface(window:window,content:content,geometry:geometry)
        }
        morphSurface=surface;isRunning=true
        let token=generation
        let duration=opening ? 0.36:0.30
        surface.animate(opening:opening,continuing:continuing,duration:duration)
        finish(after:duration,generation:token) { [weak self] in
            completion()
            if let self,self.generation==token {
                surface.clear()
                self.morphSurface=nil
                self.restingSurface=surface
            }
        }
    }

    private func finish(after duration:TimeInterval,generation token:Int,_ completion:@escaping()->Void) {
        let work=DispatchWorkItem{[weak self] in
            guard let self,self.generation==token else{return}
            self.isRunning=false;self.completionWork=nil;self.fadingLayer=nil
            completion()
        }
        completionWork=work
        DispatchQueue.main.asyncAfter(deadline:.now()+duration,execute:work)
    }

    private func invalidateCompletion(){
        generation+=1;isRunning=false
        completionWork?.cancel();completionWork=nil
    }

    func cancel(){
        invalidateCompletion()
        if let fadingLayer {Self.reset(fadingLayer)}
        fadingLayer=nil
        morphSurface?.clear();morphSurface=nil
        restingSurface=nil
    }

    // Both paths remain in screen coordinates. Only the outline expands; the
    // chat view stays at its final window size and renders live behind the mask.
    var morphPanel:NSPanel? {morphSurface?.panel}
    var morphAnchor:NSRect? {morphSurface?.origin}
    private static func reset(_ layer:CALayer){
        CATransaction.begin();CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey:key);layer.opacity=1
        CATransaction.commit()
    }
}


struct IslandMorphGeometry:Equatable {
    let origin:NSRect
    let destination:NSRect
    var envelope:NSRect {origin.union(destination).insetBy(dx:-3,dy:-3).integral}

    init(anchor:NSRect,destination:NSRect) {
        origin=anchor
        self.destination=destination
    }

    func path(progress:CGFloat,in windowFrame:NSRect)->CGPath {
        func between(_ start:CGFloat,_ end:CGFloat)->CGFloat {start+(end-start)*progress}
        func rect(_ start:NSRect,_ end:NSRect)->NSRect {
            NSRect(x:between(start.minX,end.minX)-windowFrame.minX,
                   y:between(start.minY,end.minY)-windowFrame.minY,
                   width:between(start.width,end.width),height:between(start.height,end.height))
        }
        let shell=rect(origin,destination)
        let path=CGMutablePath()
        let radius=DesktopGlassPalette.radius
        Self.addOutline(to:path,rect:shell,top:between(6,radius),bottom:between(13,radius))
        return path
    }

    private static func addOutline(to path:CGMutablePath,rect:CGRect,top:CGFloat,bottom:CGFloat) {
        let limit=min(rect.width,rect.height)/2
        let a=min(top,limit),b=min(bottom,limit)
        let x=rect.minX,y=rect.minY,r=rect.maxX,t=rect.maxY
        let ca=a*0.55228475,cb=b*0.55228475
        path.move(to:CGPoint(x:x+b,y:y))
        path.addLine(to:CGPoint(x:r-b,y:y))
        path.addCurve(to:CGPoint(x:r,y:y+b),control1:CGPoint(x:r-b+cb,y:y),control2:CGPoint(x:r,y:y+b-cb))
        path.addLine(to:CGPoint(x:r,y:t-a))
        path.addCurve(to:CGPoint(x:r-a,y:t),control1:CGPoint(x:r,y:t-a+ca),control2:CGPoint(x:r-a+ca,y:t))
        path.addLine(to:CGPoint(x:x+a,y:t))
        path.addCurve(to:CGPoint(x:x,y:t-a),control1:CGPoint(x:x+a-ca,y:t),control2:CGPoint(x:x,y:t-a+ca))
        path.addLine(to:CGPoint(x:x,y:y+b))
        path.addCurve(to:CGPoint(x:x+b,y:y),control1:CGPoint(x:x,y:y+b-cb),control2:CGPoint(x:x+b-cb,y:y))
        path.closeSubpath()
    }
}

private final class IslandMorphSurface {
    let panel:NSPanel
    private weak var window:NSWindow?
    private let content:CALayer
    private let geometry:IslandMorphGeometry
    var origin:NSRect {geometry.origin}
    private let chrome:CAShapeLayer
    private let mask=CAShapeLayer()
    private let originalShadow:Bool
    private var appearanceObservation:NSKeyValueObservation?
    private var lastChromeStart:CGPath?
    private var lastMaskStart:CGPath?
    private var lastContentStart:Float?
    private static let pathKey="islandOutline"
    private static let opacityKey="islandReveal"

    init(window:NSWindow,content:CALayer,geometry:IslandMorphGeometry) {
        self.window=window;self.content=content;self.geometry=geometry;originalShadow=window.hasShadow
        panel=NSPanel(contentRect:geometry.envelope,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        panel.isReleasedWhenClosed=false;panel.isOpaque=false;panel.backgroundColor = .clear
        panel.hasShadow=false;panel.ignoresMouseEvents=true;panel.hidesOnDeactivate=false
        panel.level=window.level;panel.collectionBehavior=window.collectionBehavior;panel.animationBehavior = .none
        let backing=IslandMorphBackdrop(frame:NSRect(origin:.zero,size:geometry.envelope.size))
        chrome=backing.shape
        chrome.contentsScale=window.backingScaleFactor
        mask.frame=content.bounds;mask.fillColor=NSColor.black.cgColor
        panel.contentView=backing
        // AppKit propagates both manual and scheduled system appearance changes
        // to the source window. Resolve the layer color again on that change.
        appearanceObservation=window.observe(\.effectiveAppearance,options:[.initial,.new]) { [weak self] window,_ in
            CATransaction.begin();CATransaction.setDisableActions(true)
            self?.chrome.fillColor=ChatAppearance.resolved(ChatAppearance.canvasColor,in:window.effectiveAppearance)
            CATransaction.commit()
        }
    }

    func matches(window:NSWindow,content:CALayer,geometry:IslandMorphGeometry)->Bool {
        self.window === window && self.content === content && self.geometry==geometry
    }

    func animate(opening:Bool,continuing:Bool,duration:TimeInterval) {
        guard let window else{return}
        let frameRateRange=IslandWindowTransition.frameRateRange(for:window)
        let chromeStart=(continuing ? chrome.presentation()?.path ?? lastChromeStart:nil)
            ?? geometry.path(progress:opening ? 0:1,in:geometry.envelope)
        let maskStart=(continuing ? mask.presentation()?.path ?? lastMaskStart:nil)
            ?? geometry.path(progress:opening ? 0:1,in:geometry.destination)
        let restingOpacity:Float=opening ? 0:1
        let from=(continuing ? content.presentation()?.opacity ?? lastContentStart:nil) ?? restingOpacity
        lastChromeStart=chromeStart;lastMaskStart=maskStart;lastContentStart=from

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if content.mask !== mask {content.mask=mask}
        let timing=opening ? CAMediaTimingFunction(controlPoints:0.22,0.82,0.33,1):
            CAMediaTimingFunction(controlPoints:0.42,0,0.73,0.65)
        animatePath(chrome,from:chromeStart,to:geometry.path(progress:opening ? 1:0,in:geometry.envelope),duration:duration,timing:timing,frameRateRange:frameRateRange)
        animatePath(mask,from:maskStart,to:geometry.path(progress:opening ? 1:0,in:geometry.destination),duration:duration,timing:timing,frameRateRange:frameRateRange)
        let reveal=CAKeyframeAnimation(keyPath:"opacity")
        let target:Float=opening ? 1:0
        content.opacity=target
        reveal.values=[from,from,target,target]
        // Let the closing mask carry the readable content before fading it
        // near the compact island. An early fade leaves a bare moving card.
        reveal.keyTimes=opening ? [0,0.20,0.90,1]:[0,0.40,0.97,1]
        reveal.duration=duration
        reveal.preferredFrameRateRange=frameRateRange
        reveal.timingFunctions=[CAMediaTimingFunction(name:.linear),CAMediaTimingFunction(name:.easeInEaseOut),CAMediaTimingFunction(name:.linear)]
        content.add(reveal,forKey:Self.opacityKey)
        CATransaction.commit()
        window.hasShadow=false
        if !window.isVisible {window.orderFrontRegardless()}
        panel.order(.below,relativeTo:window.windowNumber)
    }

    private func animatePath(_ layer:CAShapeLayer,from:CGPath,to:CGPath,duration:TimeInterval,
                             timing:CAMediaTimingFunction,frameRateRange:CAFrameRateRange) {
        layer.path=to
        let animation=CABasicAnimation(keyPath:"path")
        animation.fromValue=from;animation.toValue=to;animation.duration=duration;animation.timingFunction=timing
        animation.preferredFrameRateRange=frameRateRange
        layer.add(animation,forKey:Self.pathKey)
    }

    func clear(){
        panel.orderOut(nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.removeAnimation(forKey:Self.opacityKey);content.opacity=1
        if content.mask === mask {content.mask=nil}
        CATransaction.commit()
        window?.hasShadow=originalShadow
        window?.invalidateShadow()
    }
}


private final class IslandMorphBackdrop:NSView {
    let shape=CAShapeLayer()
    override init(frame:NSRect){
        super.init(frame:frame)
        wantsLayer=true
        layer?.addSublayer(shape)
        shape.frame=bounds
    }
    required init?(coder:NSCoder){fatalError("init(coder:) is not used")}
}
