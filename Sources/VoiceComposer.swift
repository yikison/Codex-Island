import AppKit
import SwiftUI

// Read on the main thread by the waveform, independently of SwiftUI updates.
final class VoiceWaveformSignal {
    var running=false
    private(set) var level:CGFloat=0
    func receive(rms:CGFloat){level=rms.isFinite && rms>=0.0025 ? min(1,max(0,rms*8)):0}
    func reset(){running=false;level=0}
}

struct VoiceWaveform: NSViewRepresentable {
    let signal:VoiceWaveformSignal
    func makeNSView(context:Context)->VoiceWaveformView {VoiceWaveformView(signal:signal)}
    func updateNSView(_ view:VoiceWaveformView,context:Context){view.signal=signal;view.updateTimer()}
    static func dismantleNSView(_ view:VoiceWaveformView,coordinator:()){view.stop()}
}

final class VoiceWaveformView:NSView {
    var signal:VoiceWaveformSignal
    private var timer:Timer?
    private var history:[CGFloat]=Array(repeating:0,count:85)
    private var phase:CGFloat=0
    private var lastFrame:TimeInterval=0
    private(set) var frameCount=0
    var animating:Bool {timer != nil}
    init(signal:VoiceWaveformSignal){self.signal=signal;super.init(frame:.zero);setAccessibilityElement(false)}
    required init?(coder:NSCoder){fatalError("init(coder:) has not been implemented")}
    deinit {timer?.invalidate()}
    override func viewDidMoveToWindow(){super.viewDidMoveToWindow();updateTimer()}
    func stop(){timer?.invalidate();timer=nil}
    func updateTimer(){
        guard signal.running,let window=window,window.isVisible else{stop();needsDisplay=true;return}
        guard timer==nil else{return}
        lastFrame=ProcessInfo.processInfo.systemUptime
        let timer=Timer(timeInterval:NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 1/15:1/60,repeats:true){[weak self]_ in
            guard let self=self,self.signal.running,self.window?.isVisible==true else{self?.stop();return}
            let now=ProcessInfo.processInfo.systemUptime
            self.advance(seconds:min(0.1,max(0,now-self.lastFrame)));self.lastFrame=now
            self.needsDisplay=true
        }
        timer.tolerance=0.002;self.timer=timer;RunLoop.main.add(timer,forMode:.common)
    }
    func advance(seconds:Double){
        frameCount+=1
        let needed=max(85,Int(ceil(bounds.width/5))+2)
        if history.count<needed {history.insert(contentsOf:repeatElement(0,count:needed-history.count),at:0)}
        phase+=CGFloat(seconds)*60
        while phase>=5 {history.append(signal.level);history.removeFirst();phase-=5}
    }
    struct Bar {let rect:NSRect;let opacity:CGFloat}
    func bars()->[Bar] {
        let reduced=NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let envelope:[CGFloat]=[0.3,0.5,1,0.7,0.4,0.7]
        let scale=window?.backingScaleFactor ?? 2
        return history.indices.compactMap { index in
            let x=bounds.width-2-CGFloat(index)*5-(reduced ? 0:phase)
            guard x>0 else{return nil}
            let level=reduced ? signal.level*envelope[index%envelope.count]:history[history.count-1-index]
            let height=2+level*(bounds.height*0.88-2)
            let edge=min(1,max(0,min(x,bounds.width-x-2))/20)
            return Bar(rect:NSRect(x:(x*scale).rounded()/scale,y:(bounds.height-height)/2,width:2,height:height),opacity:0.45*(level==0 ? 0.5:1)*edge*edge*(3-2*edge))
        }
    }
    override func viewDidChangeEffectiveAppearance(){super.viewDidChangeEffectiveAppearance();needsDisplay=true}
    override func draw(_ dirtyRect:NSRect){
        for bar in bars() {
            NSColor.labelColor.withAlphaComponent(bar.opacity).setFill()
            NSBezierPath(roundedRect:bar.rect,xRadius:1,yRadius:1).fill()
        }
    }
}

struct VoiceComposer:View {
    let session:VoiceSession
    let signal:VoiceWaveformSignal
    var cancel:()->Void
    var finish:()->Void
    var retry:()->Void

    var body:some View {
        VStack(alignment:.leading,spacing:7) {
            HStack(spacing:8) {
                Button(action:cancel) {
                    Image(systemName:"xmark").font(.system(size:12)).frame(width:28,height:28)
                        .background(ChatAppearance.quietControl,in:Circle()).contentShape(Circle())
                }
                .help("取消听写，保留原草稿（Esc）").accessibilityLabel("取消听写，保留原草稿").accessibilityIdentifier("island-voice-cancel")
                if session.phase == .recording {
                    VoiceWaveform(signal:signal).frame(maxWidth:.infinity).frame(height:28)
                        .accessibilityElement(children:.ignore).accessibilityLabel("正在录音，实时音量")
                } else {
                    Text(session.status).font(.system(size:12)).foregroundStyle(ChatAppearance.secondaryInk)
                        .fixedSize(horizontal:false,vertical:true)
                        .frame(maxWidth:.infinity,alignment:.leading)
                        .accessibilityIdentifier("island-voice-status")
                }
                if session.phase == .failed {
                    Button(action:retry) {
                        Label("重试",systemImage:"arrow.clockwise").font(.system(size:11)).padding(.horizontal,8).frame(height:28)
                            .background(ChatAppearance.quietControl,in:RoundedRectangle(cornerRadius:7))
                    }.accessibilityIdentifier("island-voice-retry")
                } else {
                    Button(action:finish) {
                        if session.phase == .ready {
                            Text("放入草稿").font(.system(size:11,weight:.medium))
                                .padding(.horizontal,9).frame(height:28)
                                .background(ChatAppearance.quietControl,in:RoundedRectangle(cornerRadius:7))
                        } else {
                            Image(systemName:"stop.fill").font(.system(size:10)).frame(width:28,height:28)
                                .background(ChatAppearance.quietControl,in:Circle()).contentShape(Circle())
                        }
                    }
                    .disabled(!session.canFinish).opacity(session.canFinish ? 1:0.45)
                    .help(session.phase == .ready ? "放入草稿（回车）" : "停止录音并放入草稿（回车）")
                    .accessibilityLabel(Text(session.phase == .ready ? "放入草稿" : "停止录音并放入草稿")).accessibilityIdentifier("island-voice-insert")
                }
            }.frame(minHeight:28)
            if !session.text.isEmpty {
                Text(session.text).font(.system(size:12)).foregroundStyle(ChatAppearance.secondaryInk).lineLimit(1).truncationMode(.head)
                    .frame(maxWidth:.infinity,alignment:.leading).accessibilityIdentifier("island-voice-transcript")
            }
        }.buttonStyle(.plain).foregroundStyle(ChatAppearance.ink)
            .background(VoiceKeyboardCapture(cancel:cancel,stop:{if session.canFinish {finish()}}).allowsHitTesting(false))
            .accessibilityIdentifier("island-voice-composer")
    }
}

struct VoiceKeyboardCapture:NSViewRepresentable {
    var cancel:()->Void
    var stop:()->Void
    func makeNSView(context:Context)->VoiceKeyboardView {let view=VoiceKeyboardView();view.cancel=cancel;view.stop=stop;return view}
    func updateNSView(_ view:VoiceKeyboardView,context:Context){view.cancel=cancel;view.stop=stop}
    static func dismantleNSView(_ view:VoiceKeyboardView,coordinator:()){view.detach()}
}
final class VoiceKeyboardView:NSView {
    var cancel:(()->Void)?;var stop:(()->Void)?
    private let owner=UUID()
    private weak var installedPanel:IslandPanel?
    override var acceptsFirstResponder:Bool {true}
    override func hitTest(_ point:NSPoint)->NSView? {nil}
    func handle(_ event:NSEvent)->Bool {
        guard installedPanel?.voiceKeyOwner==owner,let command=VoiceKeyCommand.command(event) else{return false}
        if !event.isARepeat {switch command {case .stop:stop?();case .cancel:cancel?()}}
        return true
    }
    func detach(){
        if installedPanel?.voiceKeyOwner==owner {installedPanel?.voiceKeyHandler=nil;installedPanel?.voiceKeyOwner=nil}
        installedPanel=nil
    }
    override func viewDidMoveToWindow(){
        super.viewDidMoveToWindow();detach()
        guard let panel=window as? IslandPanel else{return}
        installedPanel=panel;panel.voiceKeyOwner=owner
        panel.voiceKeyHandler={[weak self] event in self?.handle(event) ?? false}
        DispatchQueue.main.async{[weak self,weak panel] in
            guard let self=self,let panel=panel,self.window===panel,panel.voiceKeyOwner==self.owner else{return}
            panel.makeFirstResponder(self)
        }
    }
    override func keyDown(with event:NSEvent){if !handle(event) {super.keyDown(with:event)}}
}
