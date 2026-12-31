import AppKit
import SwiftUI

final class ModelPickerState:ObservableObject {
    @Published var showingModels=false
    @Published var previewEffort:String?
}

struct ModelMenu:NSViewRepresentable {
    @ObservedObject var store:IslandStore
    func makeCoordinator()->Coordinator {Coordinator(store)}
    func makeNSView(context:Context)->NSButton {
        let button=NSButton(title:"",target:context.coordinator,action:#selector(Coordinator.open(_:)))
        button.isBordered=false;button.font = .systemFont(ofSize:12)
        button.contentTintColor=ChatAppearance.secondaryColor
        button.image=NSImage(systemSymbolName:"chevron.down",accessibilityDescription:nil)
        button.imagePosition = .imageTrailing;button.alignment = .left;button.cell?.lineBreakMode = .byTruncatingTail
        button.setAccessibilityIdentifier("island-model-picker");button.setAccessibilityLabel("调整模型、思考强度与速度")
        return button
    }
    func updateNSView(_ button:NSButton,context:Context){
        context.coordinator.store=store;button.attributedTitle=store.modelButtonTitle
        button.setAccessibilityTitle(store.modelLabel+" · "+store.effectiveServiceTier.label+(store.effectiveServiceTier.speedLabel.map{" "+$0} ?? ""))
        button.isEnabled = !store.sending && store.current != nil
        button.toolTip="选择模型、思考强度与速度。加速模式会增加用量。\n下次从小组件发送时生效，不会中断或切换正在执行的这一轮。"
        if let thread=context.coordinator.openedThread,thread != store.selected {context.coordinator.close()}
    }
    func sizeThatFits(_ proposal:ProposedViewSize,nsView:NSButton,context:Context)->CGSize? {
        let width=store.modelButtonTitle.size().width
        return CGSize(width:min(max(80,width+24),min(210,proposal.width ?? 210)),height:27)
    }
    final class Coordinator:NSObject,NSPopoverDelegate {
        var store:IslandStore
        let popover=NSPopover()
        var openedThread:String?
        init(_ store:IslandStore){self.store=store;super.init();popover.delegate=self;popover.behavior = .transient;popover.animates=true}
        @objc func open(_ button:NSButton){
            if popover.isShown {close();return}
            guard !store.sending,store.current != nil else{return}
            openedThread=store.selected
            let session=ModelPickerState()
            let view=ModelPickerContent(store:store,session:session,select:{[weak self] in self?.select(model:$0,effort:$1)},selectSpeed:{[weak self] in self?.selectSpeed($0)},close:{[weak self] in self?.close()},resize:{[weak self] size in self?.popover.contentSize=size})
            popover.contentViewController=NSHostingController(rootView:view)
            popover.contentSize=ModelPickerContent.compactSize
            store.choosingModel=true
            popover.show(relativeTo:button.bounds,of:button,preferredEdge:.maxY)
        }
        func popoverDidClose(_ notification:Notification){store.choosingModel=false;openedThread=nil}
        func close(){popover.performClose(nil);store.choosingModel=false;openedThread=nil}
        func select(model:String,effort:String?){
            guard !store.sending else{return}
            guard openedThread==nil || openedThread==store.selected else{close();return}
            if model.isEmpty || store.effectiveModel?.id != model {store.chooseModel(model)}
            if let effort=effort {store.chooseEffort(effort)}
            // Match the desktop: a drag commits one level and keeps the menu
            // open. Enter or clicking outside finishes the interaction.
        }
        func selectSpeed(_ id:String){
            guard !store.sending else{return}
            guard openedThread==nil || openedThread==store.selected else{close();return}
            store.chooseServiceTier(id)
        }
    }
}

struct ModelPickerContent:View {
    static let width:CGFloat=254
    static let compactSize=NSSize(width:width,height:160)
    @ObservedObject var store:IslandStore
    @ObservedObject var session:ModelPickerState
    var select:(String,String?)->Void
    var selectSpeed:(String)->Void
    var close:()->Void
    var resize:(NSSize)->Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    init(store:IslandStore,session:ModelPickerState=ModelPickerState(),select:@escaping (String,String?)->Void,selectSpeed:((String)->Void)?=nil,close:@escaping ()->Void={},resize:@escaping (NSSize)->Void={_ in}){
        self.store=store;self.session=session;self.select=select;self.selectSpeed=selectSpeed ?? {store.chooseServiceTier($0)};self.close=close;self.resize=resize
    }
    private var model:ModelChoice? {store.effectiveModel ?? store.models.first}
    private var levels:[ReasoningOption] {(model?.reasoningOptions ?? []).filter{$0.id != "persistent"}}
    private var effort:String? {
        if let preview=session.previewEffort,levels.contains(where:{$0.id==preview}) {return preview}
        if let selected=store.selectedEffort ?? store.defaultEffort,levels.contains(where:{$0.id==selected}) {return selected}
        return levels.first?.id
    }
    private var size:NSSize {session.showingModels ? NSSize(width:Self.width,height:min(360,CGFloat(store.models.count)*36+80)):Self.compactSize}
    private func switchView(_ models:Bool){
        session.previewEffort=nil
        withAnimation(reduceMotion ? nil:.easeOut(duration:0.20)){session.showingModels=models}
    }
    var body:some View {
        Group {
            if session.showingModels {modelList.transition(.opacity.combined(with:.move(edge:.top)))}
            else {powerControl.transition(.opacity.combined(with:.move(edge:.bottom)))}
        }.frame(width:size.width,height:size.height,alignment:.top)
            .font(.system(size:13)).foregroundStyle(ChatAppearance.ink).background(ChatAppearance.canvas)
            .clipped()
            .islandChange(of:session.showingModels){_,_ in resize(size)}
            .islandChange(of:store.effectiveModel?.id){_,_ in session.previewEffort=nil}
            .islandChange(of:store.models){_,_ in resize(size)}
    }
    private var powerControl:some View {
        VStack(spacing:4){
            ZStack(alignment:.trailing){
                Button{switchView(true)} label:{
                    VStack(spacing:2){
                        if let effort=effort {Text(ReasoningOption.name(effort)).font(.system(size:16,weight:.medium)).foregroundStyle(["max","ultra"].contains(effort) ? Color.purple:Color.blue)}
                        HStack(spacing:4){Text(model?.nativeName ?? "选择模型").font(.system(size:12));Image(systemName:"chevron.down").font(.system(size:9,weight:.medium))}.foregroundStyle(ChatAppearance.secondaryInk)
                    }.frame(maxWidth:.infinity).frame(height:48).contentShape(Rectangle())
                }.buttonStyle(.plain).help("选择模型").accessibilityIdentifier("island-slider-model-list")
                if store.selectedModel != nil || store.selectedEffort != nil || store.selectedServiceTier != nil {
                    Button{select("",nil);session.previewEffort=nil} label:{Image(systemName:"arrow.uturn.backward").font(.system(size:12)).frame(width:26,height:28)}
                        .buttonStyle(ModelOptionStyle()).foregroundStyle(.secondary).help("恢复跟随原对话").padding(.trailing,4)
                }
            }
            if !levels.isEmpty,let model=model {
                ReasoningSlider(options:levels,selected:store.selectedEffort ?? store.defaultEffort ?? levels.first?.id,enabled:!store.sending,
                    preview:{session.previewEffort=$0},commit:{select(model.id,$0)},confirm:close)
                    .frame(height:32).padding(.horizontal,8)
            } else {Text("此模型没有可调档位").font(.system(size:11)).foregroundStyle(.secondary).frame(height:32)}
            Divider().padding(.horizontal,8)
            speedControl
        }.padding(.horizontal,4).padding(.top,6).padding(.bottom,10)
    }
    private var speedControl:some View {
        VStack(alignment:.leading,spacing:5){
            HStack(spacing:4){
                Text("速度").font(.system(size:10,weight:.medium))
                Spacer(minLength:0)
                Text(store.availableServiceTiers.count>1 ? "加速会增加用量":"当前模型仅支持标准速度").font(.system(size:9)).foregroundStyle(.secondary).lineLimit(1)
            }
            HStack(spacing:5){ForEach(store.availableServiceTiers){tier in
                let selected=ModelServiceTier.canonical(tier.id)==ModelServiceTier.canonical(store.effectiveServiceTier.id)
                Button{selectSpeed(tier.id)} label:{
                    HStack(spacing:4){
                        if tier.accelerated {Image(systemName:"bolt.fill").foregroundStyle(Color.orange)}
                        Text(tier.label)
                        if let speed=tier.speedLabel {Text(speed).monospacedDigit().font(.system(size:10,weight:.medium))}
                    }.font(.system(size:11,weight:selected ? .medium:.regular)).frame(maxWidth:.infinity).frame(height:28)
                        .background(selected ? Color.blue.opacity(0.09):ChatAppearance.quietControl,in:RoundedRectangle(cornerRadius:7))
                        .overlay(RoundedRectangle(cornerRadius:7).strokeBorder(selected ? Color.blue.opacity(0.25):Color.clear,lineWidth:0.7).allowsHitTesting(false))
                }.buttonStyle(.plain).disabled(store.sending).help(tier.description)
                    .accessibilityIdentifier("island-speed-"+tier.id).accessibilityValue(selected ? "已选":"未选")
            }}
        }.padding(.horizontal,8).frame(height:47)
    }
    private var modelList:some View {
        VStack(spacing:0){
            HStack {
                Button{switchView(false)} label:{Image(systemName:"chevron.left").font(.system(size:10)).frame(width:24,height:26)}.buttonStyle(ModelOptionStyle()).help("返回推理强度滑杆")
                Text("选择模型").font(.system(size:11)).foregroundStyle(.secondary);Spacer()
            }.padding(.horizontal,6).frame(height:32)
            ScrollView {
                VStack(spacing:2){ForEach(store.models){item in
                    Button{select(item.id,nil);switchView(false)} label:{
                        HStack(spacing:8){Text(item.nativeName).lineLimit(1);Spacer(minLength:4);if model?.id==item.id {Image(systemName:"checkmark").font(.system(size:11,weight:.medium))}}
                            .padding(.horizontal,10).frame(height:34).contentShape(Rectangle())
                    }.buttonStyle(ModelOptionStyle()).accessibilityIdentifier("model-option-"+item.id)
                }}.padding(.horizontal,6)
            }.frame(maxHeight:.infinity)
            Divider().padding(.horizontal,6)
            Button{select("",nil);switchView(false)} label:{HStack{Text("跟随原对话");Spacer();if store.selectedModel==nil {Image(systemName:"checkmark")}}.padding(.horizontal,10).frame(height:32)}
                .buttonStyle(ModelOptionStyle()).padding(6)
        }
    }
}

private struct ModelOptionStyle:ButtonStyle {
    func makeBody(configuration:Configuration)->some View {HoverRow(configuration:configuration)}
    private struct HoverRow:View {
        let configuration:ButtonStyleConfiguration
        @State private var hovering=false
        var body:some View {configuration.label.background(hovering || configuration.isPressed ? ChatAppearance.sidebarSelection:.clear).clipShape(RoundedRectangle(cornerRadius:7)).onHover{hovering=$0}}
    }
}
