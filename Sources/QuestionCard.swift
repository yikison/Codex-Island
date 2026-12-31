import AppKit
import SwiftUI

// Use a native first-click control: a notification can appear while another
// application owns focus, and its first Send click must perform the action.
class QuestionActionButton:NSButton {
    override func acceptsFirstMouse(for event:NSEvent?)->Bool {true}
    override var needsPanelToBecomeKey:Bool {false}
}
final class QuestionSendButton:QuestionActionButton {
    var send:()->Void={}
    @objc func invokeSend(){send()}
}
struct QuestionSendControl:NSViewRepresentable {
    var busyHelp:String?
    var enabled:Bool
    var send:()->Void
    func makeNSView(context:Context)->QuestionSendButton {
        let button=QuestionSendButton(title:"发送",target:nil,action:#selector(QuestionSendButton.invokeSend))
        button.target=button;button.bezelStyle = .rounded;button.controlSize = .regular
        button.sendAction(on:.leftMouseDown)
        button.bezelColor=NSColor.systemBlue;button.contentTintColor = .white
        button.font = .systemFont(ofSize:12,weight:.semibold)
        button.setAccessibilityIdentifier("island-answer-send")
        return button
    }
    func updateNSView(_ button:QuestionSendButton,context:Context){
        button.title=busyHelp == nil ? "发送":"核对中";button.isEnabled=enabled;button.send=send
        button.toolTip=busyHelp ?? "发送回答；回车发送，Shift＋回车换行"
    }
}

final class QuestionOptionButton:QuestionActionButton {
    var optionSelected=false {didSet{updateColor()}}
    override func viewDidChangeEffectiveAppearance(){
        super.viewDidChangeEffectiveAppearance()
        updateColor()
    }
    private func updateColor(){
        let color=optionSelected ? NSColor.systemBlue.withAlphaComponent(0.18):ChatAppearance.quietColor
        layer?.backgroundColor=ChatAppearance.resolved(color,in:effectiveAppearance)
    }
    var choose:()->Void={}
    @objc func invokeChoice(){choose()}
}
struct QuestionOptionControl:NSViewRepresentable {
    var index:Int
    var title:String
    var selected:Bool
    var enabled:Bool
    var busyHelp:String?
    var choose:()->Void
    func makeNSView(context:Context)->QuestionOptionButton {
        let button=QuestionOptionButton(title:"",target:nil,action:#selector(QuestionOptionButton.invokeChoice))
        button.target=button;button.isBordered=false;button.setButtonType(.momentaryPushIn)
        // Commit before AppKit's nested mouse-up tracking loop. A background
        // refresh, resize or next-question replacement must not lose the press.
        button.sendAction(on:.leftMouseDown)
        button.alignment = .left;button.font = .systemFont(ofSize:12)
        button.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        button.setContentHuggingPriority(.defaultLow,for:.horizontal)
        if let cell=button.cell as? NSButtonCell {cell.wraps=true;cell.usesSingleLineMode=false;cell.lineBreakMode = .byWordWrapping}
        button.wantsLayer=true;button.layer?.cornerRadius=8
        button.setAccessibilityIdentifier("island-answer-option-\(index)")
        return button
    }
    func sizeThatFits(_ proposal:ProposedViewSize,nsView:QuestionOptionButton,context:Context)->CGSize? {
        guard let width=proposal.width,width.isFinite else{return nil}
        return CGSize(width:width,height:proposal.height ?? 36)
    }
    func updateNSView(_ button:QuestionOptionButton,context:Context){
        button.title="  \(index+1)  \(title)";button.choose=choose;button.isEnabled=enabled
        button.contentTintColor = .labelColor
        button.optionSelected=selected
        button.toolTip=busyHelp ?? (enabled ? "选择并发送：\(title)":"当前无法发送，请在 Codex 中回复")
    }
}

enum QuestionCardGeometry {
    static func textHeight(_ text:String,width:CGFloat,size:CGFloat,weight:NSFont.Weight = .regular)->CGFloat {
        let style=NSMutableParagraphStyle();style.lineBreakMode = .byWordWrapping
        return ceil((text as NSString).boundingRect(with:NSSize(width:max(1,width),height:100000),options:[.usesLineFragmentOrigin,.usesFontLeading],attributes:[.font:NSFont.systemFont(ofSize:size,weight:weight),.paragraphStyle:style]).height)
    }
    static func bodyHeight(_ question:IslandQuestion,width:CGFloat)->CGFloat {
        let title=textHeight(question.title,width:width,size:13,weight:.medium)+4
        return title+question.options.reduce(CGFloat(0)){height,option in
            height+max(19,textHeight(option,width:width-58,size:12))+20
        }
    }
}
private final class QuestionFoldButton:QuestionActionButton {
    var toggle:()->Void={}
    @objc func invokeFold(){toggle()}
}
private struct QuestionFoldControl:NSViewRepresentable {
    let folded:Bool
    let toggle:()->Void
    func makeNSView(context:Context)->QuestionFoldButton {
        let b=QuestionFoldButton(title:"",target:nil,action:#selector(QuestionFoldButton.invokeFold))
        b.target=b;b.isBordered=false;b.imagePosition = .imageLeading
        b.font = .systemFont(ofSize:11,weight:.medium)
        b.setAccessibilityIdentifier("island-async-fold")
        b.contentTintColor = .secondaryLabelColor
        return b
    }
    func updateNSView(_ b:QuestionFoldButton,context:Context){
        b.toggle=toggle
        b.title=folded ? "展开":"收起"
        b.image=NSImage(systemSymbolName:folded ? "chevron.down":"chevron.up",accessibilityDescription:nil)
        b.toolTip=folded ? "展开并继续编辑":"仅收起这条问题，保留草稿，不发送回复"
        b.setAccessibilityLabel(folded ? "展开问题":"收起问题，不发送回复")
    }
}

// Owned by one request, never serialized (including secure fields).
final class QuestionCardDraft:ObservableObject {
    @Published var folded=false
    @Published var selected:String?
    @Published var answer=""
    @Published var formInputs:[String:String]=[:]
}

struct QuestionCard:View {
    var question:IslandQuestion
    var enabled:Bool
    var busy:Bool
    var error:String
    var submit:(String)->Void
    var dismiss:(()->Void)?
    var connect:()->Void={}
    var openOriginal:()->Void={}
    var maximumQuestionHeight:CGFloat=220
    var contentWidth:CGFloat=400
    var submitForm:([String:String])->Void={_ in}
    var sourceTitle:String?
    var sourceDetail:String?
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var draft=QuestionCardDraft()
    private var isFolded:Bool {draft.folded && canFold}
    private var canFold:Bool {
        sourceTitle != nil && question.requestID==nil && question.answerKey?.isEmpty==false &&
        question.id==AsyncQuestionLog.scopedID(question.wireID,thread:question.threadID) &&
        question.allowsText && !question.readOnly && !question.secret && question.form==nil && !busy && error.isEmpty && enabled
    }
    @State private var editorHeight:CGFloat=24
    private var busyHelp:String? {
        guard busy else{return nil}
        return error.isEmpty ? "正在核对回答，请勿重复提交":error
    }
    private func send(){
        guard enabled,!busy,!question.readOnly,!draft.answer.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else{return}
        submit(draft.answer)
    }
    var body:some View {
        VStack(alignment:.leading,spacing:10){
            if let sourceTitle {
                HStack(spacing:6) {
                    VStack(alignment:.leading,spacing:4) {
                        Button(action:openOriginal) {
                            HStack(spacing:5) {
                                Text(sourceTitle).lineLimit(1).truncationMode(.middle)
                                Image(systemName:"arrow.up.right").font(.system(size:9,weight:.semibold))
                            }.foregroundStyle(Color.accentColor)
                        }.buttonStyle(.plain).font(.system(size:12,weight:.semibold))
                            .help("在 Codex 打开原对话").accessibilityIdentifier("island-confirmation-source")
                        if isFolded {
                            Text(question.title).font(.system(size:11)).lineLimit(1)
                        } else if let sourceDetail {
                            Text(sourceDetail).font(.system(size:10)).foregroundStyle(ChatAppearance.secondaryInk).lineLimit(1)
                        }
                    }
                    Spacer(minLength:0)
                    if canFold {
                        QuestionFoldControl(folded:draft.folded){draft.folded.toggle()}.frame(width:56,height:28)
                    }
                    if let dismiss {
                        Button(action:dismiss) {
                            Image(systemName:"xmark").font(.system(size:11,weight:.semibold))
                                .foregroundStyle(ChatAppearance.secondaryInk)
                                .frame(width:26,height:26)
                                .background(ChatAppearance.quietControl,in:Circle())
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel("收起此问题")
                            .help("收起此问题，保留草稿")
                    }
                }
            } else {
                HStack {
                    Label("需要你回复",systemImage:"questionmark.bubble.fill").font(.system(size:11,weight:.medium)).foregroundStyle(Color.blue)
                    Spacer()
                    if let dismiss {
                        Button(action:dismiss){Image(systemName:"chevron.up").font(.system(size:11,weight:.semibold)).frame(width:24,height:20).contentShape(Rectangle())}
                            .buttonStyle(.plain).help("收起聊天中的问题").accessibilityIdentifier("island-answer-dismiss")
                    }
                }
            }
            if !isFolded {
                if !error.isEmpty {
                    Text(error).font(.system(size:11)).foregroundStyle(colorScheme == .dark ? Color(red:1,green:0.77,blue:0.44):Color(red:0.63,green:0.27,blue:0.06)).fixedSize(horizontal:false,vertical:true)
                        .accessibilityIdentifier("island-answer-status")
                } else if busy {
                    HStack(spacing:6){ProgressView().controlSize(.mini);Text("正在核对回答…")}.font(.system(size:11)).foregroundStyle(.secondary)
                        .accessibilityIdentifier("island-answer-status")
                } else if question.readOnly {
                    Text("请在主窗口完成这个请求").font(.system(size:11)).foregroundStyle(.secondary)
                }
                if !enabled && sourceTitle==nil {
                    VStack(alignment:.leading,spacing:8) {
                        Text("尚未接通 Codex，无法在这里发送回答。").font(.system(size:11)).foregroundStyle(.secondary)
                        HStack {
                            Button("在 Codex 中回复",action:openOriginal).buttonStyle(.borderedProminent)
                                .accessibilityIdentifier("island-answer-open-codex")
                            Button("连接设置",action:connect).buttonStyle(.borderless)
                        }.controlSize(.small)
                    }
                }
                let bodyHeight=QuestionCardGeometry.bodyHeight(question,width:contentWidth)
                let needsScroll=question.form != nil ? sourceTitle==nil:bodyHeight>maximumQuestionHeight
                if needsScroll {
                    ScrollView {questionBody}.frame(height:maximumQuestionHeight)
                } else {questionBody}
                if let form=question.form,!question.readOnly {
                    ViewThatFits(in:.horizontal) {
                        formActions(form)
                        VStack(alignment:.leading,spacing:6) {formActions(form,vertical:true)}
                    }
                }
                if !question.readOnly && question.allowsText {
                    HStack(alignment:.bottom,spacing:8){
                        Group {
                            if question.secret {SecureField("输入回答",text:$draft.answer).textFieldStyle(.plain).onSubmit(send).disabled(busy)}
                            else {
                                MessageEditor(text:$draft.answer,height:$editorHeight,focusRequested:false,onSend:send,onImages:{_ in false},maximumVisibleHeight:72,placeholder:question.options.isEmpty ? "输入回复…":"或输入其他回复…",inputIdentifier:"island-answer-input",inputLabel:"问题回复，回车发送，Shift回车换行",enabled:!busy,onTextSend:{text in
                                    guard enabled,!busy,!question.readOnly,!text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else{return}
                                    submit(text)
                                })
                                    .frame(height:min(72,editorHeight))
                            }
                        }.padding(8).background(ChatAppearance.quietControl).clipShape(RoundedRectangle(cornerRadius:10))
                        QuestionSendControl(busyHelp:busyHelp,enabled:enabled && !busy && !draft.answer.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,send:send)
                            .disabled(!enabled || busy || draft.answer.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                            .frame(width:62,height:32).padding(.bottom,4)
                    }
                }
                if sourceTitle==nil {
                    HStack {
                        if question.allowsText && !question.readOnly {Text("↵ 发送 · ⇧↵ 换行").font(.system(size:9)).foregroundStyle(.tertiary)}
                        Spacer()
                        Button("查看聊天",action:openOriginal).buttonStyle(.plain).font(.system(size:10)).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .islandChange(of:canFold){_,value in if !value {draft.folded=false}}
        .padding(.horizontal,14).padding(.vertical,isFolded ? 8:14)
        .foregroundStyle(ChatAppearance.ink).background(ChatAppearance.canvas).clipShape(RoundedRectangle(cornerRadius:16))
        .overlay(RoundedRectangle(cornerRadius:16).stroke(ChatAppearance.cardBorder,lineWidth:0.8).allowsHitTesting(false))
    }
    private var questionBody:some View {
        VStack(alignment:.leading,spacing:6){
                    Text(question.title).font(.system(size:13,weight:.medium)).fixedSize(horizontal:false,vertical:true).frame(maxWidth:.infinity,alignment:.leading).textSelection(.enabled)
                    if let form=question.form,!question.readOnly {
                        ForEach(form.fields){field in formField(field)}
                    }
                    if question.form==nil {
                    ForEach(Array(question.options.enumerated()),id:\.offset){index,option in
                        QuestionOptionControl(index:index,title:option,selected:draft.selected==option,enabled:enabled && !busy && !question.readOnly,busyHelp:busyHelp) {
                            guard enabled,!busy,!question.readOnly else{return}
                            draft.selected=option;submit(option)
                        }.disabled(!enabled || busy || question.readOnly).frame(maxWidth:.infinity)
                            .frame(height:max(19,QuestionCardGeometry.textHeight(option,width:contentWidth-58,size:12))+14)
                    }
                    }
        }
    }
    private func formActions(_ form:McpApprovalForm,vertical:Bool=false)->some View {
        let layout=vertical ? AnyLayout(VStackLayout(alignment:.leading,spacing:6)):AnyLayout(HStackLayout(spacing:6))
        return layout {
            ForEach(question.options,id:\.self){option in
                Button(option){submit(option)}.disabled(!enabled || busy)
            }
            Button("提交表单"){submitForm(draft.formInputs)}
                .buttonStyle(.borderedProminent)
                .disabled(!enabled || busy || form.content(from:draft.formInputs)==nil)
        }.controlSize(.small)
    }
    private func formField(_ field:McpApprovalForm.Field)->some View {
        let value=Binding(get:{draft.formInputs[field.id] ?? ""},set:{draft.formInputs[field.id]=$0})
        return VStack(alignment:.leading,spacing:4) {
            let label=field.title+(field.required ? "（必填）":"")
            Text(label).font(.system(size:11,weight:.medium))
            if !field.detail.isEmpty {Text(field.detail).font(.system(size:10)).foregroundStyle(ChatAppearance.secondaryInk)}
            if field.kind=="boolean" || !field.options.isEmpty {
                Picker(label,selection:value) {
                    Text("请选择").tag("")
                    if field.kind=="boolean" {
                        Text("是").tag("true")
                        Text("否").tag("false")
                    } else {
                        ForEach(field.options,id:\.self){Text($0).tag($0)}
                    }
                }.labelsHidden().accessibilityLabel(label)
            } else {
                TextField("",text:value).textFieldStyle(.roundedBorder).accessibilityLabel(label)
            }
        }.frame(maxWidth:.infinity,alignment:.leading).disabled(!enabled || busy)
    }

}
