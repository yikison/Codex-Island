import AppKit
import SwiftUI

struct GPTModelControl:NSViewRepresentable {
    @ObservedObject var store:IslandStore
    @ObservedObject private var plan=ChatGPTPlan.shared
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var modelName:String {
        if let model=plan.model {return model.displayName}
        if plan.busy {return "正在加载模型"}
        if !plan.models.isEmpty {return "选择模型"}
        switch plan.recovery {
        case .unlock:return "解锁登录"
        case .login:return "重新登录"
        default:return "重试连接"
        }
    }
    private var selectionLabel:String {
        let effort=plan.model.map{$0.effort.map(ReasoningOption.name) ?? "默认"}
        let textOnly=plan.model?.acceptsImages==false ? "仅文字":nil
        return [modelName,effort,textOnly].compactMap{$0}.joined(separator:" · ")
    }
    private var symbol:String {
        if !plan.models.isEmpty {return "chevron.down"}
        switch plan.recovery {
        case .unlock:return "lock.open"
        case .login:return "person.crop.circle"
        default:return "arrow.clockwise"
        }
    }
    private static let font=NSFont.systemFont(ofSize:12,weight:.medium)

    func makeCoordinator()->Coordinator {Coordinator(store:store,plan:plan)}
    func makeNSView(context:Context)->NSButton {
        let button=AnchorButton(title:"",target:context.coordinator,action:#selector(Coordinator.toggle(_:)))
        button.isBordered=false
        button.refusesFirstResponder=true
        button.imagePosition = .imageTrailing
        button.cell?.lineBreakMode = .byTruncatingTail
        button.setAccessibilityIdentifier("island-gpt-model-picker")
        return button
    }
    func updateNSView(_ button:NSButton,context:Context) {
        let label=selectionLabel
        let color=plan.model==nil && !plan.busy ? NSColor.controlAccentColor:ChatAppearance.secondaryColor
        button.attributedTitle=NSAttributedString(string:label,attributes:[.font:Self.font,.foregroundColor:color])
        button.contentTintColor=color
        button.image=NSImage(systemSymbolName:symbol,accessibilityDescription:nil)?
            .withSymbolConfiguration(.init(pointSize:9,weight:.medium))
        button.toolTip=label
        button.setAccessibilityLabel(plan.models.isEmpty ? modelName:"ChatGPT 模型与推理强度")
        button.setAccessibilityValue(label)
        button.isEnabled=enabled && !plan.busy && (!plan.models.isEmpty || !plan.locked)
        context.coordinator.update(enabled:enabled,animates:!reduceMotion)
    }
    func sizeThatFits(_ proposal:ProposedViewSize,nsView:NSButton,context:Context)->CGSize? {
        let width=max(56,ceil((selectionLabel as NSString).size(withAttributes:[.font:Self.font]).width)+29)
        return CGSize(width:max(56,min(width,proposal.width ?? width)),height:32)
    }
    static func dismantleNSView(_ button:NSButton,coordinator:Coordinator) {coordinator.close()}

    private final class AnchorButton:NSButton {
        override func acceptsFirstMouse(for event:NSEvent?)->Bool {isEnabled}
    }

    @MainActor final class Coordinator:NSObject,NSPopoverDelegate {
        private let store:IslandStore
        private let plan:ChatGPTPlan
        private var popover:NSPopover?
        private weak var parent:NSWindow?
        private var accountID:String?
        private var enabled=true
        private var animates=true

        init(store:IslandStore,plan:ChatGPTPlan) {
            self.store=store;self.plan=plan
        }
        private var canStayOpen:Bool {
            enabled && store.expanded && store.showingGPT && store.choosingModel &&
                parent?.isVisible==true && accountID==plan.account?.id && !plan.models.isEmpty
        }

        func update(enabled:Bool,animates:Bool) {
            self.enabled=enabled;self.animates=animates
            guard let popover else{return}
            guard canStayOpen else{
                DispatchQueue.main.async { [weak self,weak popover] in
                    guard let self,let popover,self.popover === popover,!self.canStayOpen else{return}
                    self.close()
                }
                return
            }
            let size=GPTModelPickerContent.size(for:plan)
            if popover.contentSize != size {popover.contentSize=size}
        }

        @objc func toggle(_ button:NSButton) {
            if popover != nil {close();return}
            guard button.isEnabled,let parent=button.window,parent.isVisible,store.expanded,
                  store.showingGPT,!store.choosingModel,let account=plan.account else{return}
            guard !plan.models.isEmpty else{plan.recover();return}
            let popup=NSPopover()
            popup.behavior = .transient
            popup.animates=animates
            popup.appearance=parent.effectiveAppearance
            popup.delegate=self
            popup.contentViewController=NSHostingController(rootView:GPTModelPickerContent(plan:plan,close:{[weak self] in self?.close()}))
            popup.contentSize=GPTModelPickerContent.size(for:plan)
            self.popover=popup;self.parent=parent;accountID=account.id
            store.choosingModel=true
            popup.show(relativeTo:.zero,of:button,preferredEdge:button.isFlipped ? .maxY:.minY)
            if popup.isShown {prepareWindow(for:popup)}
            else {release(popup)}
        }

        func popoverDidShow(_ notification:Notification) {
            if let popup=notification.object as? NSPopover,popover === popup {prepareWindow(for:popup)}
        }
        private func prepareWindow(for popup:NSPopover) {
            guard let parent,let window=popup.contentViewController?.view.window,window !== parent else{return}
            // AppKit owns positioning and dismissal. Keep its actual event window above the island.
            if window.level.rawValue<=parent.level.rawValue {window.level=NSWindow.Level(rawValue:parent.level.rawValue+1)}
            window.ignoresMouseEvents=false
            window.acceptsMouseMovedEvents=true
            if NSApp.isActive,parent.isKeyWindow,window.canBecomeKey {window.makeKey()}
        }

        func popoverWillClose(_ notification:Notification) {
            if let popup=notification.object as? NSPopover {release(popup)}
        }
        func close() {
            guard let popup=popover else{return}
            popup.close()
            release(popup)
        }
        private func release(_ popup:NSPopover) {
            guard popover === popup else{return}
            popover=nil;parent=nil;accountID=nil
            if store.choosingModel {store.choosingModel=false}
        }
    }
}

struct GPTModelPickerContent:View {
    @ObservedObject var plan:ChatGPTPlan
    var close:()->Void

    private static let width:CGFloat=254
    private static let effortHeight:CGFloat=19
    private static func listHeight(_ count:Int)->CGFloat {min(192,max(0,CGFloat(count)*34-2))}
    private static func levels(for plan:ChatGPTPlan)->[PlanModel] {
        PlanModel.chatLevels(in:plan.models,slug:plan.model?.slug ?? "").filter{$0.effort != nil}
    }
    static func size(for plan:ChatGPTPlan)->CGSize {
        let count=PlanModel.chatChoices(in:plan.models).count
        var heights:[CGFloat]=[1,28]
        if count>0 {heights.append(listHeight(count))}
        if plan.model != nil {heights.append(effortHeight)}
        if levels(for:plan).count>1 {heights.append(32)}
        return CGSize(width:width,height:24+heights.reduce(0,+)+6*CGFloat(heights.count-1))
    }

    var body:some View {
        let choices=PlanModel.chatChoices(in:plan.models)
        let names=Dictionary(grouping:choices,by:\.displayName)
        let owner=plan.account?.id
        let levels=Self.levels(for:plan)
        return VStack(spacing:6) {
            if choices.count>1 {
                ScrollView {
                    VStack(spacing:2) {
                        ForEach(choices,id:\.slug) {choice in
                            row(choice,single:false,showID:(names[choice.displayName]?.count ?? 0)>1,owner:owner)
                        }
                    }
                }.frame(height:Self.listHeight(choices.count))
            } else if let choice=choices.first {
                row(choice,single:true,showID:false,owner:owner)
            }
            if let selection=plan.model {
                if levels.count>1 {
                    GPTEffortSlider(options:levels.compactMap{$0.effort.map{ReasoningOption(id:$0)}},
                        selected:selection.effort,enabled:!plan.busy,commit:{id in
                            guard let owner,plan.account?.id==owner,
                                  let current=plan.model,current.slug==selection.slug else{return nil}
                            if let choice=levels.first(where:{$0.effort==id}),choice.id != current.id {plan.choose(choice)}
                            return plan.model?.effort
                        },confirm:close).frame(width:230,height:57).id([owner ?? "",selection.slug])
                } else {
                    Text(selection.effort.map(ReasoningOption.name) ?? "默认")
                        .font(.system(size:16,weight:.medium)).foregroundStyle(Color.blue)
                        .frame(height:Self.effortHeight)
                }
            }
            Divider().frame(height:1)
            Button {
                guard let owner,plan.account?.id==owner else{return}
                plan.reload()
            } label:{
                Label(plan.busy ? "正在刷新…" : "刷新模型列表",systemImage:"arrow.clockwise")
                    .frame(maxWidth:.infinity,alignment:.leading).frame(height:28).contentShape(Rectangle())
            }.buttonStyle(IslandHoverStyle()).foregroundStyle(ChatAppearance.secondaryInk)
             .disabled(plan.locked).accessibilityIdentifier("island-gpt-model-refresh")
        }.font(.system(size:12)).foregroundStyle(ChatAppearance.ink)
         .padding(12).frame(width:Self.width).background(ChatAppearance.canvas)
         .onExitCommand(perform:close)
    }

    @ViewBuilder private func row(_ choice:PlanModel,single:Bool,showID:Bool,owner:String?)->some View {
        let selected=plan.model?.slug==choice.slug
        let label=HStack(spacing:6) {
            VStack(alignment:.leading,spacing:1) {
                Text(choice.displayName).lineLimit(1)
                if showID {Text(choice.slug).font(.system(size:9)).foregroundStyle(ChatAppearance.secondaryInk).lineLimit(1)}
            }
            Spacer(minLength:8)
            if !choice.acceptsImages {Text("仅文字").font(.system(size:10)).foregroundStyle(ChatAppearance.secondaryInk)}
            if selected {Image(systemName:"checkmark").font(.system(size:10,weight:.medium)).foregroundStyle(Color.accentColor).accessibilityHidden(true)}
        }.padding(.horizontal,7).frame(maxWidth:.infinity).frame(height:32).contentShape(Rectangle())
        if single && selected {
            label.accessibilityElement(children:.combine).accessibilityIdentifier("island-gpt-model-current")
        } else {
            Button {
                guard let owner,plan.account?.id==owner else{return}
                plan.chooseModel(choice.slug)
            } label:{label}
            .buttonStyle(IslandHoverStyle()).disabled(plan.busy)
            .accessibilityIdentifier("island-gpt-model-option-"+choice.slug)
            .accessibilityValue(selected ? "已选":"未选").accessibilityAddTraits(selected ? .isSelected:[])
        }
    }
}
