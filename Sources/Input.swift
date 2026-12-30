import AppKit
import Speech
import AVFoundation
import CoreAudio

enum DictationEnvironment {
    static let usageKeys=["NSMicrophoneUsageDescription","NSSpeechRecognitionUsageDescription"]

    static func hasUsageDescriptions(_ bundle:Bundle = .main)->Bool {
        func declared(in bundle:Bundle)->Bool {
            usageKeys.allSatisfy {
                guard let value=bundle.object(forInfoDictionaryKey:$0) as? String else{return false}
                return !value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
            }
        }
        guard declared(in:bundle) else{return false}
        let helpers=bundle.bundleURL.deletingLastPathComponent()
        let contents=helpers.deletingLastPathComponent()
        guard helpers.lastPathComponent=="Helpers",contents.lastPathComponent=="Contents" else{return true}
        // Process-launched embedded engines inherit the center's TCC responsibility.
        guard let owner=Bundle(url:contents.deletingLastPathComponent()) else{return false}
        return declared(in:owner)
    }

    static func hasDefaultInput()->Bool {
        var property=AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyDefaultInputDevice,
                                                mScope:kAudioObjectPropertyScopeGlobal,
                                                mElement:kAudioObjectPropertyElementMain)
        var device=AudioDeviceID(kAudioObjectUnknown)
        var size=UInt32(MemoryLayout<AudioDeviceID>.size)
        return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),&property,0,nil,&size,&device)==noErr
            && device != kAudioObjectUnknown
    }

    static func valid(sampleRate:Double,channels:AVAudioChannelCount)->Bool {
        sampleRate.isFinite && sampleRate>0 && channels>0
    }

    static func preflight()->[String:Any] {
        guard hasUsageDescriptions() else{return ["usageDescriptions":false]}
        // These status APIs do not request authorization or start capture.
        return ["usageDescriptions":true,"microphone":AVCaptureDevice.authorizationStatus(for:.audio).rawValue,
                "speech":SFSpeechRecognizer.authorizationStatus().rawValue,"hasDefaultInput":hasDefaultInput()]
    }
}

// The tap has no SwiftUI state. The lock serializes append versus endAudio;
// the audio callback never waits for a control action on the main thread.
final class DictationBufferSink {
    private let lock=NSLock()
    private var accepting=true
    private var meterAt:TimeInterval?
    private let append:(AVAudioPCMBuffer)->Void
    private let meter:(CGFloat)->Void

    init(append:@escaping(AVAudioPCMBuffer)->Void,meter:@escaping(CGFloat)->Void) {
        self.append=append;self.meter=meter
    }

    func receive(_ buffer:AVAudioPCMBuffer,now:TimeInterval=ProcessInfo.processInfo.systemUptime) {
        guard buffer.frameLength>0,lock.try() else{return}
        defer{lock.unlock()}
        guard accepting else{return}
        append(buffer)
        if meterAt.map({now-$0>=0.032}) ?? true {
            meterAt=now;meter(Self.rms(buffer))
        }
    }

    func stop() {
        lock.lock();accepting=false;lock.unlock()
    }

    static func rms(_ buffer:AVAudioPCMBuffer)->CGFloat {
        guard let samples=buffer.floatChannelData,buffer.frameLength>0,buffer.format.channelCount>0 else{return 0}
        let length=Int(buffer.frameLength),channels=Int(buffer.format.channelCount)
        let step=max(1,length/1024),stride=buffer.stride
        var total:Double=0
        var count=0
        for channel in 0..<channels {
            for frame in Swift.stride(from:0,to:length,by:step) {
                let value=Double(samples[channel][frame*stride])
                if value.isFinite {total+=value*value;count+=1}
            }
        }
        return count>0 ? sqrt(total/Double(count)):0
    }
}

final class VoiceInput:ObservableObject {
    @Published private(set) var session=VoiceSession()
    let meter=VoiceWaveformSignal()
    var recording:Bool {session.phase == .recording}
    var pending:Bool {session.phase == .starting}
    var finishing:Bool {session.phase == .finishing}
    var transcript:String {session.text}
    private var engine:AVAudioEngine?
    private var input:AVAudioInputNode?
    private var sink:DictationBufferSink?
    private var configurationObserver:NSObjectProtocol?
    private var task:SFSpeechRecognitionTask?
    private var request:SFSpeechAudioBufferRecognitionRequest?
    private var generation=UUID()
    private var timeout:DispatchWorkItem?
    private var inputTimeout:DispatchWorkItem?
    private var completion:((String)->Void)?

    func cancel(){
        generation=UUID()
        releaseRecognition();completion=nil
        session=VoiceSession();meter.reset()
    }

    func finish(){
        guard session.canFinish else{return}
        let result=session.finish()
        stopAudio()
        if let result {deliver(result);return}
        guard finishing else{releaseRecognition();return}
        request?.endAudio();task?.finish()
        let token=generation
        let work=DispatchWorkItem{[weak self] in
            guard let self,self.generation==token else{return}
            self.finishAfterTimeout()
        }
        timeout=work;DispatchQueue.main.asyncAfter(deadline:.now()+2.5,execute:work)
    }

    private func finishAfterTimeout(){
        guard finishing else{return}
        if let result=session.timeout(){deliver(result)}
        else {
            // An empty timeout must retire the callback just like a final
            // recognition result. Cancelling the task can itself report errors.
            generation=UUID();completion=nil;releaseRecognition()
        }
    }

    func start(completion:@escaping(String)->Void){
        guard session.phase == .idle || session.phase == .failed else{return}
        #if CODEX_ISLAND_CHECKS
        if let localRecorder {localRecorder(simulateRecording(deliver:completion));return}
        #endif
        cancel();self.completion=completion;session.start()
        let token=generation
        guard DictationEnvironment.hasUsageDescriptions() else {
            fail("语音组件的权限声明不完整，请通过「桌面组件」更新后重试。");return
        }
        guard DictationEnvironment.hasDefaultInput() else {
            fail("未找到输入设备。请连接麦克风，或在「系统设置 → 声音 → 输入」选择设备。");return
        }
        guard let recognizer=SFSpeechRecognizer(locale:Locale(identifier:"zh-CN")),
              recognizer.isAvailable,recognizer.supportsOnDeviceRecognition else {
            fail("本机中文离线识别暂不可用。可使用键盘，或检查系统听写的中文支持。");return
        }
        let acceptSpeech:(SFSpeechRecognizerAuthorizationStatus)->Void = {[weak self] status in
            DispatchQueue.main.async {
                guard let self,self.generation==token else{return}
                guard status == .authorized else {
                    self.fail("请在「系统设置 → 隐私与安全性 → 语音识别」允许桌面组件。");return
                }
                self.requestMicrophone(token,recognizer:recognizer)
            }
        }
        let status=SFSpeechRecognizer.authorizationStatus()
        if status == .notDetermined {SFSpeechRecognizer.requestAuthorization(acceptSpeech)}
        else {acceptSpeech(status)}
    }

    private func requestMicrophone(_ token:UUID,recognizer:SFSpeechRecognizer) {
        let acceptMic:(Bool)->Void = {[weak self] allowed in
            DispatchQueue.main.async {
                guard let self,self.generation==token else{return}
                guard allowed else {
                    self.fail("请在「系统设置 → 隐私与安全性 → 麦克风」允许桌面组件。");return
                }
                self.begin(token,recognizer:recognizer)
            }
        }
        let status=AVCaptureDevice.authorizationStatus(for:.audio)
        if status == .notDetermined {AVCaptureDevice.requestAccess(for:.audio,completionHandler:acceptMic)}
        else {acceptMic(status == .authorized)}
    }

    private func stopAudio(){
        inputTimeout?.cancel();inputTimeout=nil
        if let observer=configurationObserver {NotificationCenter.default.removeObserver(observer);configurationObserver=nil}
        sink?.stop()
        engine?.stop();input?.removeTap(onBus:0)
        input=nil;engine=nil;sink=nil;meter.running=false
    }

    private func releaseRecognition(){
        timeout?.cancel();timeout=nil
        stopAudio();task?.cancel();task=nil;request=nil
    }

    private func deliver(_ text:String){
        generation=UUID();releaseRecognition()
        let callback=completion;completion=nil;callback?(text)
    }

    private func fail(_ message:String){
        if let result=session.end(message){deliver(result)}
        else {
            generation=UUID();releaseRecognition()
            if session.phase == .failed {completion=nil}
        }
    }

    private func updateRecognition(_ text:String,final:Bool) {
        if let value=session.receive(text,final:final) {deliver(value);return}
        if final {
            generation=UUID();releaseRecognition()
            if session.phase == .failed {completion=nil}
        }
    }

    private func begin(_ token:UUID,recognizer:SFSpeechRecognizer){
        guard DictationEnvironment.hasDefaultInput() else {
            fail("麦克风已断开，请在「系统设置 → 声音 → 输入」重新选择。");return
        }
        let engine=AVAudioEngine(),recognition=SFSpeechAudioBufferRecognitionRequest()
        recognition.requiresOnDeviceRecognition=true;recognition.shouldReportPartialResults=true
        let node=engine.inputNode
        let hardware=node.inputFormat(forBus:0),output=node.outputFormat(forBus:0)
        guard [hardware,output].allSatisfy({DictationEnvironment.valid(sampleRate:$0.sampleRate,channels:$0.channelCount)}) else {
            fail("麦克风输入格式不可用，请在「系统设置 → 声音 → 输入」重新选择。");return
        }
        let sink=DictationBufferSink(append:{recognition.append($0)},meter:{[weak self] rms in
            DispatchQueue.main.async {
                guard let self,self.generation==token,self.recording else{return}
                self.inputTimeout?.cancel();self.inputTimeout=nil
                self.meter.receive(rms:rms)
            }
        })
        guard IslandInstallDictationTap(node,{buffer,_ in sink.receive(buffer)}) else {
            fail("无法连接麦克风，请确认输入设备已就绪后重试。");return
        }
        self.engine=engine;input=node;self.sink=sink;request=recognition
        task=recognizer.recognitionTask(with:recognition){[weak self] result,error in
            DispatchQueue.main.async {
                guard let self,self.generation==token else{return}
                if let result {self.updateRecognition(result.bestTranscription.formattedString,final:result.isFinal)}
                if error != nil,self.generation==token {
                    self.fail(self.transcript.isEmpty ? "本机识别中断，请检查输入设备后重试。" : "识别已中断，可将已识别文字放入草稿。")
                }
            }
        }
        guard IslandStartDictationEngine(engine) else {
            fail("无法启动麦克风，请检查「系统设置 → 声音 → 输入」后重试。");return
        }
        session.started();meter.running=true
        configurationObserver=NotificationCenter.default.addObserver(forName:.AVAudioEngineConfigurationChange,object:engine,queue:.main){[weak self] _ in
            guard let self,self.generation==token,self.recording else{return}
            self.fail("音频输入设备已变更，请重新开始录音。")
        }
        let watchdog=DispatchWorkItem{[weak self] in
            guard let self,self.generation==token,self.recording else{return}
            self.fail("没有收到麦克风音频，请检查输入设备和输入音量。")
        }
        inputTimeout=watchdog
        DispatchQueue.main.asyncAfter(deadline:.now()+3,execute:watchdog)
    }

    #if CODEX_ISLAND_CHECKS
    var localRecorder:((@escaping (String,Bool)->Void)->Void)?
    func simulateFinishTimeout(){finishAfterTimeout()}
    func simulateRecording(deliver:@escaping(String)->Void)->(String,Bool)->Void {
        cancel();completion=deliver;session.start();session.started();meter.running=true
        let token=generation
        return {[weak self] text,final in
            guard let self,self.generation==token else{return}
            self.updateRecognition(text,final:final)
        }
    }
    #endif
}
