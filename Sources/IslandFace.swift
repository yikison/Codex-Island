import AppKit
import SwiftUI
import QuartzCore

enum IslandFaceState:String,CaseIterable {
    case sleeping,working,waiting,loading
    var label:String {
        switch self {
        case .sleeping:return "待机休息"
        case .working:return "正在努力工作"
        case .waiting:return "等待你的回答"
        case .loading:return "正在读取任务状态"
        }
    }
}

struct IslandFace:NSViewRepresentable {
    var state:IslandFaceState
    var animated:Bool
    func makeNSView(context:Context)->IslandFaceView {IslandFaceView()}
    func updateNSView(_ view:IslandFaceView,context:Context){view.setState(state,animated:animated)}
    static func dismantleNSView(_ view:IslandFaceView,coordinator:()){view.setState(view.state,animated:false)}
}

// Vector layers animate in the compositor. Task refreshes never drive frames or
// restart a loop; the same native view survives thinking, tools and reply output.
final class IslandFaceView:NSView {
    let face=CALayer(),body=CALayer(),eyes=CALayer()
    let eyeShapes=(0..<2).map{_ in CAShapeLayer()}
    let brow=CAShapeLayer(),mouth=CAShapeLayer(),keyboard=CAShapeLayer()
    let hands=(0..<2).map{_ in CAShapeLayer()}
    let dots=(0..<3).map{_ in CAShapeLayer()}
    let sleepMarks=(0..<3).map{_ in CAShapeLayer()}
    let spark=CAShapeLayer(),sweat=CAShapeLayer(),question=CAShapeLayer()
    private(set) var state:IslandFaceState = .loading
    private(set) var animating=false
    private(set) var animationStarts=0
    private var requestedAnimation=false
    private var visibilityObservers:[NSObjectProtocol]=[]
    var animatedLayers:[CALayer] {
        var layers:[CALayer]=[face,body,eyes,brow,mouth,keyboard,spark,sweat,question]
        layers.append(contentsOf:eyeShapes);layers.append(contentsOf:hands)
        layers.append(contentsOf:dots);layers.append(contentsOf:sleepMarks)
        return layers
    }
    var hasAnimations:Bool {animatedLayers.contains{!($0.animationKeys() ?? []).isEmpty}}
    override var isFlipped:Bool {true}
    override func hitTest(_ point:NSPoint)->NSView? {nil}
    override init(frame:NSRect){
        super.init(frame:frame);wantsLayer=true
        layer?.addSublayer(face);face.bounds=CGRect(x:0,y:0,width:24,height:38)
        body.frame=face.bounds;face.addSublayer(body)
        eyes.frame=face.bounds;body.addSublayer(eyes)
        for eye in eyeShapes {eyes.addSublayer(eye)}
        for part in [brow,mouth,keyboard,question] {
            part.frame=face.bounds;part.fillColor=nil
            part.lineWidth=1.25;part.lineCap = .round;part.lineJoin = .round
        }
        body.addSublayer(brow);body.addSublayer(mouth)
        face.addSublayer(keyboard);face.addSublayer(question)
        let keys=CGMutablePath()
        keys.addRoundedRect(in:CGRect(x:5.2,y:31,width:13.6,height:3),cornerWidth:0.8,cornerHeight:0.8)
        for x:CGFloat in [9,12,15] {keys.move(to:CGPoint(x:x,y:31.9));keys.addLine(to:CGPoint(x:x,y:33))}
        keyboard.path=keys;keyboard.lineWidth=0.85
        for (i,hand) in hands.enumerated() {
            hand.bounds=CGRect(x:0,y:0,width:3.1,height:2.3);hand.position=CGPoint(x:i==0 ? 8.2:15.8,y:29.7)
            hand.path=CGPath(roundedRect:hand.bounds,cornerWidth:1.1,cornerHeight:1.1,transform:nil)
            face.addSublayer(hand)
        }
        for (i,dot) in dots.enumerated() {
            let size=CGFloat(1.5)+CGFloat(i)*0.35
            dot.bounds=CGRect(x:0,y:0,width:size,height:size);dot.path=CGPath(ellipseIn:dot.bounds,transform:nil)
            face.addSublayer(dot)
        }
        for (i,mark) in sleepMarks.enumerated() {
            let width=CGFloat(3.0)+CGFloat(i)*0.5,height=CGFloat(3.7)+CGFloat(i)*0.6
            mark.bounds=CGRect(x:0,y:0,width:width,height:height)
            mark.position=CGPoint(x:15.2+CGFloat(i)*2.6,y:12.1-CGFloat(i)*3.8)
            let z=CGMutablePath();z.move(to:.zero);z.addLine(to:CGPoint(x:width,y:0));z.addLine(to:CGPoint(x:0,y:height));z.addLine(to:CGPoint(x:width,y:height))
            mark.path=z;mark.fillColor=nil
            mark.lineWidth=0.85;mark.lineCap = .round;mark.lineJoin = .round;face.addSublayer(mark)
        }
        spark.bounds=CGRect(x:0,y:0,width:4,height:4);spark.position=CGPoint(x:18.8,y:7)
        let glint=CGMutablePath();glint.move(to:CGPoint(x:2,y:0));glint.addLine(to:CGPoint(x:2,y:4));glint.move(to:CGPoint(x:0,y:2));glint.addLine(to:CGPoint(x:4,y:2))
        spark.path=glint;spark.fillColor=nil;spark.lineWidth=1;spark.lineCap = .round;face.addSublayer(spark)
        sweat.bounds=CGRect(x:0,y:0,width:2.7,height:4);sweat.position=CGPoint(x:20.6,y:16)
        let drop=CGMutablePath();drop.move(to:CGPoint(x:1.35,y:0));drop.addCurve(to:CGPoint(x:1.35,y:4),control1:CGPoint(x:4,y:3),control2:CGPoint(x:2.8,y:4));drop.addCurve(to:CGPoint(x:1.35,y:0),control1:CGPoint(x:-0.8,y:4),control2:CGPoint(x:-0.8,y:3))
        sweat.path=drop;face.addSublayer(sweat)
        let ask=CGMutablePath();ask.move(to:CGPoint(x:16.7,y:7.8));ask.addCurve(to:CGPoint(x:18.5,y:11),control1:CGPoint(x:18,y:4.5),control2:CGPoint(x:23,y:7.3));ask.addLine(to:CGPoint(x:18.5,y:12));ask.move(to:CGPoint(x:18.5,y:14));ask.addLine(to:CGPoint(x:18.5,y:14.15));question.path=ask
        applyState();setAccessibilityElement(false)
    }
    required init?(coder:NSCoder){fatalError("init(coder:) has not been implemented")}
    override func layout(){
        super.layout();CATransaction.begin();CATransaction.setDisableActions(true)
        face.position=CGPoint(x:bounds.midX,y:bounds.midY)
        let scale=min(bounds.width/24,bounds.height/38)
        face.setAffineTransform(CGAffineTransform(scaleX:scale,y:scale))
        let pixels=window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        for part in animatedLayers {part.contentsScale=pixels}
        CATransaction.commit()
    }
    override func viewDidMoveToWindow(){
        super.viewDidMoveToWindow()
        for observer in visibilityObservers {NotificationCenter.default.removeObserver(observer)}
        visibilityObservers=[]
        if let window=window {
            for name in [NSWindow.didChangeOcclusionStateNotification,NSWindow.didMiniaturizeNotification,NSWindow.didDeminiaturizeNotification] {
                visibilityObservers.append(NotificationCenter.default.addObserver(forName:name,object:window,queue:.main){[weak self] _ in self?.reconcileAnimation()})
            }
            for name in [NSApplication.didHideNotification,NSApplication.didUnhideNotification] {
                visibilityObservers.append(NotificationCenter.default.addObserver(forName:name,object:NSApp,queue:.main){[weak self] _ in self?.reconcileAnimation()})
            }
        }
        reconcileAnimation()
    }
    override func viewDidHide(){super.viewDidHide();reconcileAnimation()}
    override func viewDidUnhide(){super.viewDidUnhide();reconcileAnimation()}
    deinit{for observer in visibilityObservers {NotificationCenter.default.removeObserver(observer)}}
    func setState(_ value:IslandFaceState,animated:Bool){
        if state != value {
            stopAnimations();state=value;applyState()
        }
        requestedAnimation=animated;reconcileAnimation()
    }
    private func applyState(){
        CATransaction.begin();CATransaction.setDisableActions(true)
        for part in [keyboard,spark,sweat,question]+hands+dots+sleepMarks {part.opacity=0}
        brow.opacity=0;mouth.fillColor=nil;mouth.lineWidth=1.25
        for (i,eye) in eyeShapes.enumerated() {
            eye.frame=face.bounds
            let x:CGFloat=i==0 ? 8.2:15.8
            if state == .sleeping {
                let closed=CGMutablePath();closed.move(to:CGPoint(x:x-2,y:19));closed.addQuadCurve(to:CGPoint(x:x+2,y:19),control:CGPoint(x:x,y:21.2))
                eye.path=closed;eye.lineWidth=1.35;eye.lineCap = .round
            } else {
                let height:CGFloat=state == .loading ? 2.7:3.7
                eye.path=CGPath(ellipseIn:CGRect(x:x-1.35,y:18-height/2,width:2.7,height:height),transform:nil)
            }
        }
        let lips=CGMutablePath()
        switch state {
        case .working:
            let focus=CGMutablePath();focus.move(to:CGPoint(x:5.8,y:12.7));focus.addLine(to:CGPoint(x:10.3,y:14.4));focus.move(to:CGPoint(x:13.7,y:14.4));focus.addLine(to:CGPoint(x:18.2,y:12.7));brow.path=focus;brow.opacity=1
            lips.move(to:CGPoint(x:9.5,y:24.5));lips.addQuadCurve(to:CGPoint(x:14.5,y:24.5),control:CGPoint(x:12,y:23.3))
            keyboard.opacity=1;hands.forEach{$0.opacity=1};spark.opacity=0.65;sweat.opacity=0.35
            for (i,dot) in dots.enumerated(){dot.position=CGPoint(x:4.8+CGFloat(i)*2.6,y:11.1-CGFloat(i)*2.7);dot.opacity=0.35}
        case .sleeping:
            lips.addEllipse(in:CGRect(x:10.8,y:25,width:2.4,height:1.9));mouth.lineWidth=1
            sleepMarks.forEach{$0.opacity=0.70}
        case .waiting:
            lips.addEllipse(in:CGRect(x:10.7,y:24,width:2.6,height:2.8));question.opacity=0.85
            let raised=CGMutablePath();raised.move(to:CGPoint(x:5.7,y:13.6));raised.addQuadCurve(to:CGPoint(x:10.3,y:13),control:CGPoint(x:8,y:11.5));brow.path=raised;brow.opacity=1
        case .loading:
            lips.move(to:CGPoint(x:10,y:24.6));lips.addLine(to:CGPoint(x:14,y:24.6))
            for (i,dot) in dots.enumerated(){dot.position=CGPoint(x:8+CGFloat(i)*4,y:9);dot.opacity=0.4}
        }
        mouth.path=lips;updateFaceColors();CATransaction.commit()
    }
    override func viewDidChangeEffectiveAppearance(){
        super.viewDidChangeEffectiveAppearance()
        updateFaceColors()
    }
    private static let detailColor=ChatAppearance.adaptive(0.25,0.87)
    private func updateFaceColors(){
        CATransaction.begin();CATransaction.setDisableActions(true)
        let ink=ChatAppearance.resolved(Self.detailColor,in:effectiveAppearance)
        let secondary=ChatAppearance.resolved(ChatAppearance.secondaryColor,in:effectiveAppearance)
        for part in [brow,mouth,question,spark] {part.strokeColor=ink}
        for part in [keyboard]+sleepMarks {part.strokeColor=secondary}
        for part in [sweat]+dots {part.fillColor=secondary}
        hands.forEach{$0.fillColor=ink}
        for eye in eyeShapes {
            eye.fillColor=state == .sleeping ? nil:ink
            eye.strokeColor=state == .sleeping ? ink:nil
        }
        CATransaction.commit()
    }
    private func stopAnimations(){
        animatedLayers.forEach{$0.removeAllAnimations()};animating=false
    }
    private func reconcileAnimation(){
        let shouldAnimate=requestedAnimation && window?.isVisible == true
            && window?.occlusionState.contains(.visible) == true
            && !isHiddenOrHasHiddenAncestor && !NSApp.isHidden
        guard shouldAnimate != animating else{return}
        guard shouldAnimate else{stopAnimations();return}
        animating=true;animationStarts+=1
        switch state {
        case .working:
            animate(body,"transform.translation.y",[0,-0.8,0,0.45,0],duration:1.12,key:"workBob")
            animate(body,"transform.rotation.z",[-0.045,0.035,-0.025,0.04,-0.045],duration:1.12,key:"workTilt")
            animate(eyes,"transform.translation.x",[-0.5,0.7,-0.2,0.4,-0.5],duration:1.12,key:"workGaze")
            animate(eyes,"transform.scale.y",[1,1,0.2,1,1],times:[0,0.42,0.46,0.50,1],duration:2.24,key:"workBlink")
            for (i,hand) in hands.enumerated(){animate(hand,"transform.translation.y",[0,-1.9,0,-0.8,0],duration:0.56,phase:Double(i)*0.28,key:"typing")}
            for (i,dot) in dots.enumerated(){animate(dot,"opacity",[0.15,0.8,0.15,0.15],duration:1.68,phase:Double(i)*0.22,key:"thought")}
            animate(spark,"opacity",[0.15,0.15,0.95,0.15],duration:1.68,key:"idea")
            animate(spark,"transform.scale",[0.65,0.65,1.2,0.65],duration:1.68,key:"ideaScale")
            animate(sweat,"opacity",[0,0.7,0.45,0],duration:1.68,key:"effort")
            animate(sweat,"transform.translation.y",[-0.8,0,1.7,1.7],duration:1.68,key:"effortDrop")
        case .sleeping:
            animate(body,"transform.scale.y",[0.98,1.045,0.98],duration:3.4,key:"breathing")
            animate(body,"transform.translation.y",[0,0.65,0],duration:3.4,key:"sleepBob")
            for (i,mark) in sleepMarks.enumerated(){
                animate(mark,"opacity",[0.1,0.75,0.45,0.1],duration:3.4,phase:Double(i)*0.5,key:"sleepZ")
                animate(mark,"transform.translation.y",[1,0,-1.8,1],duration:3.4,phase:Double(i)*0.5,key:"sleepFloat")
            }
        case .waiting:
            animate(question,"opacity",[0.45,1,0.45],duration:2.4,key:"waitingQuestion")
        case .loading:
            for (i,dot) in dots.enumerated(){animate(dot,"opacity",[0.2,0.8,0.2,0.2],duration:1.8,phase:Double(i)*0.2,key:"loadingDot")}
        }
    }
    private func animate(_ layer:CALayer,_ path:String,_ values:[Double],times:[Double]?=nil,duration:Double,phase:Double=0,key:String){
        let animation=CAKeyframeAnimation(keyPath:path);animation.values=values
        animation.keyTimes=(times ?? values.indices.map{Double($0)/Double(values.count-1)}).map{NSNumber(value:$0)}
        animation.duration=duration;animation.repeatCount = .infinity
        // A tiny expression does not need to request the display's full 120 Hz.
        // Keep its motion in the compositor, with a modest frame-rate budget.
        animation.preferredFrameRateRange=CAFrameRateRange(minimum:15,maximum:30,preferred:30)
        animation.beginTime=layer.convertTime(CACurrentMediaTime(),from:nil)+phase
        animation.fillMode = .both
        animation.timingFunctions=Array(repeating:CAMediaTimingFunction(name:.easeInEaseOut),count:values.count-1)
        layer.add(animation,forKey:key)
    }
}
