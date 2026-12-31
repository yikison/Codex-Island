import AppKit
import SwiftUI
import WebKit
import AVFoundation

enum LiveVoicePhase:Equatable {case idle,connecting,connected,ended,failed}

struct LiveVoiceCaption:Identifiable,Codable,Equatable {
    var id:String
    var role:String
    var text:String
    var complete=false
}

struct LiveVoiceCaptions {
    private(set) var entries:[LiveVoiceCaption]=[]
    private var active:[String:String]=[:]
    init(entries:[LiveVoiceCaption]=[]){self.entries=entries}
    mutating func endSession(){active.removeAll()}
    mutating func consume(_ event:[String:Any])->String? {
        let type=event["type"] as? String ?? ""
        let turn=event["turn"] as? [String:Any] ?? [:]
        let item=event["item"] as? [String:Any] ?? [:]
        let role=type=="input_transcript.added" ? "user":type=="output_transcript.added" ? "assistant":turn["role"] as? String ?? ""
        guard ["user","assistant"].contains(role) else{return nil}
        let id=(turn["id"] as? String) ?? (event["turn_id"] as? String) ?? (item["turn_id"] as? String) ?? active[role] ?? ("draft-"+UUID().uuidString)
        let key=role+":"+id
        if type=="turn.created" {
            if !entries.contains(where:{$0.id==key}),let prior=active[role],prior.hasPrefix("draft-"),let index=entries.firstIndex(where:{$0.id==role+":"+prior}) {entries[index].id=key}
            active[role]=id
            if !entries.contains(where:{$0.id==key}) {entries.append(LiveVoiceCaption(id:key,role:role,text:""))}
            if let text=turn["transcript"] as? String,!text.isEmpty,let index=entries.firstIndex(where:{$0.id==key}) {entries[index].text=text}
            return nil
        }
        guard type=="turn.done" || type=="input_transcript.added" || type=="output_transcript.added" else{return nil}
        let text=type=="turn.done" ? turn["transcript"] as? String:item["text"] as? String
        guard let text=text else{return nil}
        if !entries.contains(where:{$0.id==key}) {entries.append(LiveVoiceCaption(id:key,role:role,text:""))}
        guard let index=entries.firstIndex(where:{$0.id==key}) else{return nil}
        if type=="turn.done" {
            if !text.isEmpty {entries[index].text=text};entries[index].complete=true
            if active[role]==id {active.removeValue(forKey:role)}
        } else {
            guard !entries[index].complete else{return nil}
            active[role]=id;entries[index].text+=text
        }
        guard !entries[index].text.isEmpty else{return nil}
        return (role=="user" ? "你：":"GPT：")+entries[index].text
    }
}

enum LiveVoiceError {
    static func message(_ event:[String:Any])->String {
        let text=(event["error"] as? [String:Any])?["message"] as? String ?? event["message"] as? String ?? event["error"] as? String
        return text.map{String($0.prefix(180))} ?? "语音服务返回错误，请重新连接"
    }
}

// Some WebKit builds pass an empty request URL to the capture delegate,
// even though the main frame has completed our one local file navigation.
enum VoiceMediaPage {
    static func matches(_ candidate:URL?,file:URL)->Bool {
        guard let candidate, candidate.isFileURL, candidate.host?.isEmpty != false,
              candidate.query == nil, candidate.fragment == nil else {return false}
        return candidate.standardizedFileURL == file.standardizedFileURL
    }
    static func matchesDocument(file:URL,loadedURL:URL?,frameURL:URL?)->Bool {
        guard matches(loadedURL,file:file) else {return false}
        guard let frameURL, !frameURL.absoluteString.isEmpty else {return true}
        return matches(frameURL,file:file)
    }
}

private final class LiveVoiceMessageProxy:NSObject,WKScriptMessageHandler {
    weak var owner:LiveVoiceController?
    let token:UUID
    init(_ owner:LiveVoiceController,token:UUID){self.owner=owner;self.token=token}
    func userContentController(_ controller:WKUserContentController,didReceive message:WKScriptMessage){
        guard let value=message.body as? [String:Any] else{return};owner?.receiveWeb(value,token:token)
    }
}

final class LiveVoiceController:NSObject,ObservableObject,WKUIDelegate,WKNavigationDelegate {
    typealias RPC=(String,[String:Any],TimeInterval,@escaping BackgroundConnection.Completion)->Void
    private final class NewVoiceChat {
        var creationRequest:UUID?
        var creationUnconfirmed=false
        var requestedDefaultName=false
        var thread:[String:Any]?
        var id:String? {thread?["id"] as? String}
        var namedFromSpeech=false
    }
    let store:IslandStore
    @Published private(set) var phase:LiveVoicePhase = .idle
    @Published private(set) var status="准备语音对话"
    @Published private(set) var subtitle=""
    @Published private(set) var transcript:[LiveVoiceCaption]=[]
    @Published private(set) var connectionStages:[String:Double]=[:]
    private var connectionStarted:TimeInterval=0
    private var preparedThread:String?
    private var preparedSDP:String?
    private var newChat:NewVoiceChat?
    private var transcriptCheckpoint:DispatchWorkItem?
    private let journalWriter=DispatchQueue(label:"island.voice-journal",qos:.utility)
    @Published private(set) var threadID:String?
    @Published private(set) var title="新对话 · 不属于项目"
    @Published private(set) var microphoneMuted=false
    @Published private(set) var speakerMuted=false
    let signal=VoiceWaveformSignal()
    private(set) var panel:IslandPanel?
    private(set) var web:WKWebView?
    private var generation=UUID()
    private var requestedThread:String?
    private var sessionThread:String?
    private var timeout:DispatchWorkItem?
    private var hasConnected=false
    private var recovering=false
    private var playbackUnavailable=false
    private var pendingStart=false
    private var ending=false
    private var captions=LiveVoiceCaptions()
    private var stopToken:UUID?
    private var onTerminationStop:(()->Void)?
    private var afterStop:(()->Void)?
    private var unconfirmedStop:String?
    private let testRPC:RPC?
    private let mediaStarter:((UUID)->Void)?
    // Probe mode negotiates the same native transport without accessing a mic
    // or playing sound. It is only enabled by the isolated command-line check.
    let probeOnly:Bool
    let probeAudio:Data?
    var onProbeEvent:((String)->Void)?
    var openChat:(String)->Void={_ in}
    init(store:IslandStore,probeOnly:Bool=false,probeAudio:Data?=nil,rpc:RPC?=nil,mediaStarter:((UUID)->Void)?=nil){self.store=store;self.probeOnly=probeOnly;self.probeAudio=probeAudio;self.testRPC=rpc;self.mediaStarter=mediaStarter;super.init()}
    var canRetry:Bool { newChat?.creationUnconfirmed != true }
    var ongoing:Bool {phase == .connecting || phase == .connected}
    func show(anchor:NSRect,area:NSRect,threadID target:String?=nil){
        if let target=target,ongoing,(threadID ?? requestedThread ?? newChat?.id) != target {end()}
        if panel==nil {
            let window=IslandPanel(contentRect:.zero,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
            window.isOpaque=false;window.backgroundColor = .clear;window.level = .statusBar
            window.collectionBehavior=IslandPanel.overlayBehavior;window.hidesOnDeactivate=false;window.isReleasedWhenClosed=false;window.hasShadow=true
            let host=NSHostingView(rootView:LiveVoiceView(controller:self));host.sizingOptions=[];window.contentView=host;panel=window
        }
        let width=min(380,area.width),height:CGFloat=min(440,area.height)
        panel?.setFrame(NSRect(x:min(max(area.minX,anchor.midX-width/2),area.maxX-width),y:max(area.minY,anchor.minY-height-8),width:width,height:height),display:true)
        panel?.makeKeyAndOrderFront(nil)
        startFromEntry(threadID:target)
    }
    func startFromEntry(threadID target:String?){
        guard !ongoing else{return}
        if phase == .failed,target==nil,requestedThread==nil,newChat != nil {retry()}
        else {begin(threadID:target)}
    }
    func hide(){panel?.orderOut(nil)}
    func begin(threadID target:String?=nil){
        begin(threadID:target,newChat:target==nil ? NewVoiceChat():nil)
    }
    private func begin(threadID target:String?,newChat:NewVoiceChat?){
        guard !ongoing else{return}
        self.newChat=newChat
        let previousID=threadID
        let token=UUID();generation=token;requestedThread=target;sessionThread=nil;threadID=nil
        pendingStart=false;ending=false;hasConnected=false;microphoneMuted=false;speakerMuted=false
        recovering=false;playbackUnavailable=false
        preparedThread=nil;preparedSDP=nil
        connectionStarted=ProcessInfo.processInfo.systemUptime;connectionStages=[:]
        let intendedThread=target ?? newChat?.id
        if intendedThread != previousID || intendedThread==nil {
            transcript=[]
            if let id=intendedThread,!store.previewOnly,let data=try? Data(contentsOf:QuickIdeaDraft.file.deletingLastPathComponent().appendingPathComponent("voice-transcripts").appendingPathComponent(id+".json")),let saved=try? JSONDecoder().decode([LiveVoiceCaption].self,from:data) {transcript=saved}
            captions=LiveVoiceCaptions(entries:transcript);subtitle=""
        }
        status="正在连接语音，请稍候…";phase = .connecting;store.liveVoiceActive=true
        title=intendedThread.flatMap{id in store.chats.first{$0.id==id}?.title} ?? "新对话 · 不属于项目"
        guard store.backendReady else{fail("尚未连接 GPT，请稍后重试");return}
        let launch={ [weak self] in guard let self=self,self.generation==token,self.ongoing else{return};self.startMedia(token:token) }
        if stopToken != nil || unconfirmedStop != nil {
            status="正在切换语音，请稍候…";afterStop=launch
            if stopToken==nil,let id=unconfirmedStop {requestStop(id)}
        }else{launch()}
    }
    private var signedMediaURL:URL? {Bundle.main.resourceURL?.appendingPathComponent("Voice/live.html").standardizedFileURL}
    private var microphoneGeneration:UUID?
    private var mediaNavigation:WKNavigation?
    private var loadedGeneration:UUID?

    private func startMedia(token:UUID){
        let work=DispatchWorkItem{[weak self] in guard let self=self,self.generation==token,self.phase == .connecting else{return};self.fail("语音连接超时，请重试")}
        timeout=work;DispatchQueue.main.asyncAfter(deadline:.now()+30,execute:work)
        markConnection("permissionRequested");status="正在准备麦克风…"
        if let starter=mediaStarter {prepareExistingInParallel(token:token);if generation==token {starter(token)};return}
        if probeOnly {loadWeb(token:token);prepareExistingInParallel(token:token);return}
        guard DictationEnvironment.hasUsageDescriptions() else{fail("语音组件缺少系统权限声明，请重新安装");return}
        guard DictationEnvironment.hasDefaultInput() else{fail("未找到麦克风，请连接输入设备后重试");return}
        AVCaptureDevice.requestAccess(for:.audio){[weak self] allowed in DispatchQueue.main.async {
            guard let self=self,self.generation==token,self.phase == .connecting else{return}
            guard allowed else{self.fail("请在系统设置的「隐私与安全性 → 麦克风」中允许桌面组件使用麦克风");return}
            self.microphoneGeneration=token;self.markConnection("microphoneAuthorized");self.loadWeb(token:token);self.prepareExistingInParallel(token:token)
        }}
    }
    private func prepareExistingInParallel(token:UUID){
        guard generation==token,phase == .connecting else{return}
        if requestedThread != nil || newChat?.id != nil {prepareBackend(token:token)}
    }
    private func loadWeb(token:UUID){
        guard let file=signedMediaURL,FileManager.default.fileExists(atPath:file.path) else{fail("语音组件文件缺失，请重新安装");return}
        let config=WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.mediaTypesRequiringUserActionForPlayback=[]
        config.userContentController.add(LiveVoiceMessageProxy(self,token:token),name:"liveVoice")
        let view=WKWebView(frame:NSRect(x:0,y:0,width:2,height:2),configuration:config)
        view.uiDelegate=self;view.navigationDelegate=self;web=view
        // Keep the local media document attached while a call continues with
        // its native controls hidden. It is never an external web page.
        panel?.contentView?.addSubview(view);view.alphaValue=0.01
        view.setAccessibilityHidden(true)
        mediaNavigation=view.loadFileURL(file,allowingReadAccessTo:file)
        if mediaNavigation == nil {fail("语音页面加载失败，请重新连接")}
    }
    func webView(_ webView:WKWebView,didFinish navigation:WKNavigation!){
        guard webView===web,phase == .connecting else{return}
        guard let navigation,navigation === mediaNavigation,let file=signedMediaURL,
              VoiceMediaPage.matches(webView.url,file:file) else {fail("语音页面校验失败，请重新连接");return}
        loadedGeneration=generation
        markConnection("webLoaded")
        let fixture=probeAudio.map{"'"+$0.base64EncodedString()+"'"} ?? "null"
        script("window.beginVoice(\(probeOnly ? "true":"false"),\(fixture))")
    }
    func webViewWebContentProcessDidTerminate(_ webView:WKWebView){if webView===web,ongoing {fail("语音组件中断，请重新连接")}}
    func webView(_ webView:WKWebView,didFail navigation:WKNavigation!,withError error:Error){if webView===web,ongoing {fail("语音组件加载失败，请重试")}}
    func webView(_ webView:WKWebView,didFailProvisionalNavigation navigation:WKNavigation!,withError error:Error){
        if webView===web,ongoing,let navigation,navigation===mediaNavigation {fail("语音组件加载失败，请重试")}
    }
    func webView(_ webView:WKWebView,requestMediaCapturePermissionFor origin:WKSecurityOrigin,initiatedByFrame frame:WKFrameInfo,type:WKMediaCaptureType,decisionHandler:@escaping(WKPermissionDecision)->Void){
        guard webView===web,phase == .connecting,loadedGeneration==generation,
              microphoneGeneration==generation,let file=signedMediaURL,
              type == .microphone,frame.isMainFrame,frame.webView === webView,
              origin.protocol == "file",origin.host.isEmpty,
              frame.securityOrigin.protocol == "file",frame.securityOrigin.host.isEmpty,
              VoiceMediaPage.matchesDocument(file:file,loadedURL:webView.url,frameURL:frame.request.url),
              AVCaptureDevice.authorizationStatus(for:.audio) == .authorized
        else {decisionHandler(.deny);return}
        markConnection("mediaPermissionGranted")
        decisionHandler(.grant)
    }
    func webView(_ webView:WKWebView,decidePolicyFor navigationAction:WKNavigationAction,decisionHandler:@escaping(WKNavigationActionPolicy)->Void){
        let ownFile=webView===web && loadedGeneration==nil && navigationAction.targetFrame?.isMainFrame==true &&
            signedMediaURL.map{VoiceMediaPage.matches(navigationAction.request.url,file:$0)}==true
        decisionHandler(ownFile ? .allow:.cancel)
    }
    func receiveWeb(_ value:[String:Any],token:UUID){
        guard token==generation,ongoing,!ending,let type=value["type"] as? String else{return}
        onProbeEvent?(type)
        switch type {
        case "stage":
            if let stage=value["stage"] as? String,["mediaReady","offerReady"].contains(stage) {
                markConnection(stage)
                if stage=="mediaReady" {prepareBackend(token:token)}
            }
        case "offer":if let sdp=value["sdp"] as? String {markConnection("offerReady");preparedSDP=sdp;prepareBackend(token:token);connectIfPrepared(token:token)}
        case "connected":
            guard sessionThread != nil else{return}
            if !hasConnected {markConnection("connected");saveConnectionTiming(success:true)}
            phase = .connected;hasConnected=true;recovering=false;timeout?.cancel()
            updateCallStatus();signal.running=true
        case "meter":signal.receive(rms:CGFloat(value["level"] as? Double ?? 0))
        case "connection":if ["failed","closed","disconnected"].contains(value["state"] as? String ?? "") {fail("语音连接中断，点击重连继续当前对话")}
        case "error":
            let message=value["message"] as? String ?? "请重试"
            if message.hasPrefix("NotAllowedError"),connectionStages["mediaReady"]==nil {
                fail("语音页面未能使用麦克风，请重新连接")
            } else {fail("无法连接语音："+message)}
        case "microphoneEnded":fail("麦克风已断开或不可用，请检查输入设备后重新连接")
        case "playbackError":playbackUnavailable=true;updateCallStatus()
        case "playbackReady":playbackUnavailable=false;updateCallStatus()
        case "recovering":recovering=true;signal.running=false;status="网络波动，正在恢复语音…"
        case "event":if let event=value["event"] as? [String:Any] {onProbeEvent?("event:"+(event["type"] as? String ?? "unknown"));receiveCaption(event)}
        default:break
        }
    }
    private func prepareBackend(token:UUID){
        guard !pendingStart else{return};pendingStart=true;status="正在准备聊天与语音设备…"
        if let target=requestedThread ?? newChat?.id {
            rpc("thread/loaded/list",[:]){[weak self] result in
                guard let self=self,self.generation==token,self.ongoing else{return}
                if case .success(let value)=result,(value["data"] as? [String] ?? []).contains(target) {self.threadPrepared(target,token:token)}
                else if let chat=self.store.chats.first(where:{$0.id==target}) {
                    self.store.prepareThread(chat){[weak self] result in
                        guard let self=self,self.generation==token,self.ongoing else{return}
                        if case .success = result {self.threadPrepared(target,token:token)}
                        else if case .failure(let failure)=result {self.fail(failure.message)}
                    }
                } else {self.fail("找不到指定聊天，未切换到其他对话")}
            }
        } else if let newChat,newChat.creationRequest==nil,!newChat.creationUnconfirmed {
            let request=UUID();newChat.creationRequest=request
            rpc("thread/start",["projectId":NSNull(),"ephemeral":false,"cwd":FileManager.default.homeDirectoryForCurrentUser.path,"historyMode":"paginated"]){[weak self,weak newChat] result in
                guard let self,let newChat,self.newChat===newChat,newChat.creationRequest==request else{return}
                newChat.creationRequest=nil
                guard case .success(let value)=result,let thread=value["thread"] as? [String:Any],
                      let id=thread["id"] as? String,!id.isEmpty,thread["projectId"] is NSNull else {
                    let message:String
                    if case .failure(let error)=result,!error.uncertain {message=error.message}
                    else {
                        newChat.creationUnconfirmed=true
                        message="新聊天创建结果未确认。请在聊天列表核对后，从目标聊天开启语音。"
                    }
                    if self.ongoing {self.fail(message)}
                    else if self.phase == .failed || self.phase == .ended {self.status=message}
                    return
                }
                newChat.thread=thread
                guard self.ongoing,self.pendingStart else{return}
                self.threadPrepared(id,token:self.generation)
            }
        }
    }
    private func threadPrepared(_ id:String,token:UUID){
        guard generation==token,phase == .connecting else{return}
        if let newChat,let thread=newChat.thread,newChat.id==id {
            if !store.chats.contains(where:{$0.id==id}) {store.registerVoiceChat(thread)}
            if !newChat.requestedDefaultName {
                newChat.requestedDefaultName=true
                rpc("thread/name/set",["threadId":id,"name":"新聊天"]){_ in}
            }
        }
        preparedThread=id;threadID=id;markConnection("threadReady");connectIfPrepared(token:token)
    }
    private func connectIfPrepared(token:UUID){
        guard generation==token,phase == .connecting,sessionThread==nil,let id=preparedThread,let sdp=preparedSDP else{return}
        connect(thread:id,sdp:sdp,token:token)
    }
    private func connect(thread:String,sdp:String,token:UUID){
        threadID=thread;sessionThread=thread;markConnection("serviceRequested");status="正在连接语音服务…"
        rpc("thread/realtime/start",["threadId":thread,"version":"v3","outputModality":"audio","transport":["type":"webrtc","sdp":sdp],"voiceSessionId":token.uuidString,"flushTranscriptTailOnSessionEnd":true],timeout:25){[weak self] result in
            guard let self=self,self.generation==token,self.ongoing else{return}
            if case .failure(let failure)=result {self.fail(failure.message)}
            // The RPC acknowledgement is not a connected call. Only the
            // WebRTC connection state enables the microphone and ready UI.
        }
    }
    func receive(_ event:[String:Any]){
        guard ongoing,let sessionThread,let params=event["params"] as? [String:Any],
              params["threadId"] as? String==sessionThread else{return}
        if let session=params["voiceSessionId"] as? String,session != generation.uuidString {return}
        switch event["method"] as? String {
        case "thread/realtime/sdp":
            guard phase == .connecting,connectionStages["serviceAnswered"]==nil else{return}
            guard let sdp=params["sdp"] as? String,!sdp.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                  let encoded=try? JSONSerialization.data(withJSONObject:[sdp]),let json=String(data:encoded,encoding:.utf8)
            else {fail("语音服务应答无效，请重新连接");return}
            markConnection("serviceAnswered");status="正在建立语音通道…"
            script("window.acceptAnswer(\(json)[0])")
        case "thread/realtime/error":fail("语音连接失败："+(params["message"] as? String ?? "请重试"))
        case "thread/realtime/closed":fail("语音已断开，可以重新连接")
        case "thread/realtime/transcript/done":store.refresh()
        default:break
        }
    }
    private func receiveCaption(_ event:[String:Any]){
        let type=event["type"] as? String ?? ""
        if type=="error" {fail(LiveVoiceError.message(event));return}
        if type=="session.closed" {fail("语音会话已结束，可以重新连接");return}
        guard ["turn.created","turn.done","input_transcript.added","output_transcript.added"].contains(type) else{return}
        if let caption=captions.consume(event) {subtitle=caption}
        let visible=captions.entries.filter{!$0.text.isEmpty}
        if visible != transcript {
            transcript=visible
            if transcriptCheckpoint==nil {
                let checkpoint=DispatchWorkItem{[weak self] in self?.transcriptCheckpoint=nil;self?.saveTranscript()}
                transcriptCheckpoint=checkpoint;DispatchQueue.main.asyncAfter(deadline:.now()+0.4,execute:checkpoint)
            }
        }
        if ["turn.created","turn.done"].contains(type),let newChat,!newChat.namedFromSpeech,
           let turn=event["turn"] as? [String:Any],turn["role"] as? String=="user",
           let text=turn["transcript"] as? String,!text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,let id=threadID {
            let name=String(text.replacingOccurrences(of:"\n",with:" ").trimmingCharacters(in:.whitespacesAndNewlines).prefix(40))
            newChat.namedFromSpeech=true;title=name
            rpc("thread/name/set",["threadId":id,"name":name]){[weak newChat] result in
                if case .failure = result {newChat?.namedFromSpeech=false}
            }
        }
        if let id=threadID,let speech=transcript.last(where:{$0.role=="user"}),!speech.text.isEmpty {
            store.updateVoiceChat(id,text:speech.text)
        }
        if type=="turn.done" {store.refresh()}
    }
    private func updateCallStatus(){
        guard phase == .connected,!recovering else{return}
        if playbackUnavailable {
            status=microphoneMuted ? "麦克风已静音 · 声音播放异常":"已连接，声音播放异常，请检查输出设备"
        }else{status=microphoneMuted ? "麦克风已静音":"通话中 · 可以直接说话"}
    }
    func toggleMicrophone(){guard phase == .connected else{return};microphoneMuted.toggle();script("window.setMicrophoneMuted(\(microphoneMuted))");updateCallStatus()}
    func toggleSpeaker(){guard phase == .connected else{return};speakerMuted.toggle();script("window.setSpeakerMuted(\(speakerMuted))")}
    func playProbeAudio(_ data:Data){guard probeOnly,phase == .connected else{return};script("window.repeatProbeAudio('\(data.base64EncodedString())')")}
    func retry(){guard !ongoing,canRetry else{return};let target=requestedThread;let newChat=self.newChat;end();begin(threadID:target,newChat:newChat)}
    func backendLost(){if ongoing {fail("GPT 后台连接中断，语音已停止")}}
    private func fail(_ message:String){if phase == .connecting {markConnection("failed");saveConnectionTiming(success:false)};cleanup();phase = .failed;status=message;onProbeEvent?("failed")}
    func end(){
        cleanup();phase = .ended
        if stopToken != nil {status="本机麦克风已关闭，正在确认通话结束…"}
        else {status=unconfirmedStop==nil ? "语音已结束":"麦克风已关闭，通话结束未获后台确认"}
        store.refresh()
    }
    func prepareForTermination(_ reply:@escaping()->Void)->Bool {
        if ongoing {end()}
        guard stopToken != nil else{return false}
        onTerminationStop=reply
        DispatchQueue.main.asyncAfter(deadline:.now()+1.5){[weak self] in self?.finishTerminationStop()}
        return true
    }
    private func finishTerminationStop() {
        let reply=onTerminationStop;onTerminationStop=nil;reply?()
    }
    private func cleanup(){
        guard !ending else{return}
        pendingStart=false;preparedThread=nil;preparedSDP=nil
        mediaNavigation=nil;loadedGeneration=nil;microphoneGeneration=nil
        ending=true;captions.endSession();transcriptCheckpoint?.cancel();transcriptCheckpoint=nil;saveTranscript();timeout?.cancel();timeout=nil;generation=UUID();afterStop=nil;store.liveVoiceActive=false;signal.reset()
        if let view=web {
            view.navigationDelegate=nil;view.uiDelegate=nil;view.stopLoading()
            view.evaluateJavaScript("window.stopVoice()",completionHandler:nil)
            view.pauseAllMediaPlayback(completionHandler:nil)
            view.setMicrophoneCaptureState(.none,completionHandler:nil)
            view.configuration.userContentController.removeScriptMessageHandler(forName:"liveVoice")
            view.removeFromSuperview();web=nil
        }
        if let id=threadID,id==newChat?.id,store.selected != id,
           store.drafts[id,default:""].isEmpty,store.imageDrafts[id,default:[]].isEmpty,
           !store.outbox.contains(where:{$0.threadID==id}) {
            store.finishVoiceChat(id,hadSpeech:!transcript.isEmpty)
        }
        if let id=sessionThread {sessionThread=nil;requestStop(id)}
    }
    private func requestStop(_ id:String){
        unconfirmedStop=id;let token=UUID();stopToken=token
        rpc("thread/realtime/stop",["threadId":id],timeout:8){[weak self] result in
                guard let self=self,self.stopToken==token else{return};self.stopToken=nil
                let next=self.afterStop;self.afterStop=nil
                if case .success = result {
                    self.unconfirmedStop=nil
                    if self.phase == .ended {self.status="语音已结束"}
                    next?()
                } else if next != nil {self.fail("上一通话尚未确认结束，请稍后重连")}
                else if self.phase == .ended {self.status="麦克风已关闭，通话结束未获后台确认"}
                self.finishTerminationStop()
            }
    }
    private func markConnection(_ stage:String){
        guard connectionStages[stage]==nil else{return}
        connectionStages[stage]=(ProcessInfo.processInfo.systemUptime-connectionStarted)*1000
    }
    private func saveConnectionTiming(success:Bool){
        guard !store.previewOnly else{return}
        var row:[String:Any]=connectionStages;row["success"]=success;row["recordedAt"]=Date().timeIntervalSince1970
        journalWriter.async {
            let file=QuickIdeaDraft.file.deletingLastPathComponent().appendingPathComponent("voice-connection-timing.json")
            var rows=((try? Data(contentsOf:file)).flatMap{try? JSONSerialization.jsonObject(with:$0)} as? [[String:Any]]) ?? []
            rows.append(row)
            if let data=try? JSONSerialization.data(withJSONObject:Array(rows.suffix(30)),options:.sortedKeys) {try? data.write(to:file,options:.atomic);try? FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)}
        }
    }
    private func saveTranscript(){
        guard !store.previewOnly,!transcript.isEmpty,let id=threadID,let data=try? JSONEncoder().encode(transcript) else{return}
        journalWriter.async {
            let folder=QuickIdeaDraft.file.deletingLastPathComponent().appendingPathComponent("voice-transcripts",isDirectory:true)
            do {try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700]);try data.write(to:folder.appendingPathComponent(id+".json"),options:.atomic);try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:folder.appendingPathComponent(id+".json").path)}catch{}
        }
    }
    private func rpc(_ method:String,_ params:[String:Any],timeout:TimeInterval=15,completion:@escaping BackgroundConnection.Completion){
        if let injected=testRPC {injected(method,params,timeout,completion)}else{store.backend.rpc(method,params,timeout:timeout,completion:completion)}
    }
    private func script(_ source:String){
        guard let view=web else{return};let token=generation
        view.evaluateJavaScript(source+";void 0"){[weak self,weak view] _,error in
            guard let self=self,self.generation==token,self.web===view,self.ongoing else{return}
            if let error=error {self.onProbeEvent?("scriptError:"+error.localizedDescription);self.fail("语音组件执行失败，请重连")}
        }
    }
}

struct LiveVoiceView:View {
    @ObservedObject var controller:LiveVoiceController
    var body:some View {
        VStack(spacing:8){
            HStack {
                Text("语音对话").font(.system(size:13,weight:.semibold));Spacer()
                Button{controller.hide()}label:{Image(systemName:"chevron.down").frame(width:24,height:24)}.help("收起，保持通话")
            }
            Text(controller.title).font(.system(size:10)).foregroundStyle(ChatAppearance.secondaryInk).lineLimit(1)
            Group {
                if controller.phase == .connecting {ProgressView().controlSize(.small)}
                else {VoiceWaveform(signal:controller.signal)}
            }.frame(height:24)
            Text(controller.status).font(.system(size:12,weight:.medium)).lineLimit(2).multilineTextAlignment(.center)
            LiveVoiceHistory(controller:controller).frame(maxHeight:.infinity)
            Spacer(minLength:0)
            HStack(spacing:24){
                if controller.phase == .failed || controller.phase == .ended {
                    if controller.canRetry {
                        Button("重新连接"){controller.retry()}.accessibilityIdentifier("island-live-retry")
                    } else {
                        Button("关闭"){controller.end();controller.hide()}.accessibilityIdentifier("island-live-close")
                    }
                } else {
                    Button{controller.toggleMicrophone()}label:{Image(systemName:controller.microphoneMuted ? "mic.slash.fill":"mic.fill")}.disabled(controller.phase != .connected).help("麦克风静音")
                    Button{controller.toggleSpeaker()}label:{Image(systemName:controller.speakerMuted ? "speaker.slash.fill":"speaker.wave.2.fill")}.disabled(controller.phase != .connected).help("声音开关")
                    Button{controller.end()}label:{Image(systemName:"phone.down.fill").foregroundStyle(Color.red)}.help("结束语音对话").accessibilityLabel("结束语音对话").accessibilityIdentifier("island-live-end")
                }
                if let id=controller.threadID {Button{controller.openChat(id)}label:{Image(systemName:"text.bubble")}.help("查看当前对话")}
            }.font(.system(size:15)).frame(height:28)
        }.buttonStyle(.plain).padding(14).frame(maxWidth:.infinity,maxHeight:.infinity).foregroundStyle(ChatAppearance.ink)
            .background(ChatAppearance.canvas).clipShape(RoundedRectangle(cornerRadius:24,style:.continuous))
            .overlay(RoundedRectangle(cornerRadius:24,style:.continuous).stroke(ChatAppearance.cardBorder,lineWidth:0.6))
    }
}

// Observe only user scrolling in this caption list. A fixed bottom anchor
// otherwise shifts the reader whenever another caption is appended.
private struct CaptionScrollObserver:NSViewRepresentable {
    let change:(Bool)->Void
    class Marker:NSView {
        var change:((Bool)->Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard window != nil else{return}
            NotificationCenter.default.addObserver(self,selector:#selector(scrolled(_:)),name:NSScrollView.didLiveScrollNotification,object:nil)
        }
        @objc private func scrolled(_ note:Notification) {
            guard let scroll=note.object as? NSScrollView,scroll === enclosingScrollView,let doc=scroll.documentView else{return}
            change?(doc.bounds.height-scroll.contentView.bounds.maxY<=4)
        }
    }
    func makeNSView(context:Context)->Marker {Marker()}
    func updateNSView(_ view:Marker,context:Context){view.change=change}
}

private struct LiveVoiceHistory:View {
    @State private var following=true
    @ObservedObject var controller:LiveVoiceController
    var body:some View {
        GeometryReader { size in
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing:0) {
                        VStack(alignment:.leading,spacing:10) {
                            ForEach(controller.transcript) { entry in
                                VStack(alignment:.leading,spacing:3) {
                                    Text(entry.role=="user" ? "你":"GPT").font(.system(size:10,weight:.semibold)).foregroundStyle(.secondary)
                                    Text(entry.text).font(.system(size:12)).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                                }.frame(maxWidth:.infinity,alignment:.leading)
                            }
                        }.padding(.horizontal,4)
                        Color.clear.frame(height:1).id("live-voice-captions-bottom").accessibilityHidden(true)
                    }.frame(minHeight:size.size.height,alignment:.top)
                    .background(CaptionScrollObserver{following=$0})
                }
                .islandChange(of:controller.transcript,initial:true) { _, entries in
                    guard following,!entries.isEmpty else{return}
                    DispatchQueue.main.async {
                        if following {proxy.scrollTo("live-voice-captions-bottom",anchor:.bottom)}
                    }
                }
                .islandChange(of:controller.threadID){_,_ in following=true}
            }
        }.id(controller.threadID).accessibilityIdentifier("live-voice-history")
    }
}
