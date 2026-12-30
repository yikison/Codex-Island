import AppKit

// The final callback or the timeout owns delivery, never a partial at keydown.
struct VoiceSession {
    enum Phase {case idle,starting,recording,finishing,ready,failed,delivered}
    var phase:Phase = .idle
    var text=""
    var status="准备语音输入"
    var canFinish:Bool {phase == .recording || phase == .ready}
    mutating func start(){self=VoiceSession();phase = .starting;status="正在启动麦克风…"}
    mutating func started(){guard phase == .starting else{return};phase = .recording;status="正在录音"}
    mutating func finish()->String? {
        guard canFinish else{return nil}
        if phase == .ready {return deliver()}
        phase = .finishing;status="正在转写…";return nil
    }
    mutating func receive(_ text:String,final:Bool)->String? {
        guard phase == .recording || phase == .finishing else{return nil}
        if !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {self.text=text}
        if final {
            if phase == .finishing {return deliver()}
            if self.text.isEmpty {phase = .failed;status="未识别到语音，请重试。"}
            else {phase = .ready;status="录音已结束，可放入草稿。"}
        }
        return nil
    }
    mutating func end(_ message:String)->String? {
        guard phase == .starting || phase == .recording || phase == .finishing else{return nil}
        if phase == .finishing,!text.isEmpty {return deliver()}
        phase=text.isEmpty ? .failed:.ready
        status=message;return nil
    }
    mutating func timeout()->String? {guard phase == .finishing else{return nil};return deliver()}
    private mutating func deliver()->String? {
        let value=text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !value.isEmpty else {
            phase = .failed;status="未识别到语音，请重试。";return nil
        }
        phase = .delivered
        return value
    }
    static func merging(draft:String,transcript:String)->String {
        guard !transcript.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else{return draft}
        guard !draft.isEmpty else{return transcript}
        return draft+(draft.last?.isWhitespace==true ? "":" ")+transcript
    }
}

enum VoiceKeyCommand {
    case stop,cancel
    static func command(_ event:NSEvent)->Self? {
        guard event.type == .keyDown,event.modifierFlags.intersection([.command,.control,.option,.shift]).isEmpty else{return nil}
        if event.keyCode==36 || event.keyCode==76 {return .stop}
        if event.keyCode==53 {return .cancel}
        return nil
    }
}
