import AppKit
import SwiftUI

final class SubmitTextView:NSTextView {
    var returnInsertsNewline=false
    var onSend:(()->Void)?
    var onImages:((NSPasteboard)->Bool)?
    var onLayout:(()->Void)?
    var onFocusChange:((Bool)->Void)?
    var maximumVisibleHeight:CGFloat=84
    var placeholder="询问任何问题"
    var documentHeight:CGFloat {
        guard let layout=layoutManager,let container=textContainer else{return 24}
        layout.ensureLayout(for:container)
        return max(24,ceil(max(layout.usedRect(for:container).maxY,layout.extraLineFragmentRect.maxY))+textContainerInset.height*2)
    }
    func restoreVisibleText(){
        guard let scroll=enclosingScrollView else{return}
        if documentHeight<=maximumVisibleHeight+0.5 {
            // Grow from the top. AppKit otherwise scrolls the just-wrapped caret
            // into a one-line viewport before SwiftUI commits the taller frame.
            if abs(scroll.contentView.bounds.minY)>0.5 {
                scroll.contentView.scroll(to:.zero);scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
    }
    override func scrollRangeToVisible(_ range:NSRange){
        if documentHeight<=maximumVisibleHeight+0.5 {restoreVisibleText()}
        else {super.scrollRangeToVisible(range)}
    }
    // Injectable only for isolated clipboard tests; production uses the system
    // pasteboard when the person invokes Paste in this input.
    var clipboard:NSPasteboard = .general
    static let messageFont=NSFont.systemFont(ofSize:13)
    static var messageStyle:NSParagraphStyle {
        let style=NSMutableParagraphStyle();style.lineBreakMode = .byWordWrapping
        style.lineSpacing=3;return style
    }
    func configure(){
        isRichText=false;isEditable=true;isSelectable=true;allowsUndo=true
        drawsBackground=false;font=Self.messageFont
        textColor=ChatAppearance.inkColor;insertionPointColor = ChatAppearance.inkColor
        defaultParagraphStyle=Self.messageStyle
        typingAttributes=[.font:Self.messageFont,.foregroundColor:textColor!,.paragraphStyle:Self.messageStyle]
        textContainerInset=NSSize(width:1,height:3)
        textContainer?.lineFragmentPadding=0
        isVerticallyResizable=true;isHorizontallyResizable=false
        autoresizingMask=[.width];minSize=NSSize(width:0,height:24)
        maxSize=NSSize(width:CGFloat.greatestFiniteMagnitude,height:CGFloat.greatestFiniteMagnitude)
        // The scroll view supplies the only wrapping width.
        textContainer?.widthTracksTextView=false;textContainer?.heightTracksTextView=false
        registerForDraggedTypes([.fileURL,.png,.tiff,NSPasteboard.PasteboardType("public.jpeg")])
    }
    override func setFrameSize(_ size:NSSize){
        super.setFrameSize(size)
        let width=max(1,size.width-textContainerInset.width*2)
        if abs((textContainer?.containerSize.width ?? 0)-width)>0.5 {
            textContainer?.containerSize=NSSize(width:width,height:CGFloat.greatestFiniteMagnitude)
            onLayout?()
        }
    }
    override func setMarkedText(_ string:Any,selectedRange:NSRange,replacementRange:NSRange){
        super.setMarkedText(string,selectedRange:selectedRange,replacementRange:replacementRange)
        onLayout?()
    }
    override func unmarkText(){
        super.unmarkText()
        onLayout?()
    }
    override func paste(_ sender:Any?){
        if onImages?(clipboard) == true {return}
        if let text=clipboard.string(forType:.string) {insertText(text,replacementRange:NSRange(location:NSNotFound,length:0))}
    }
    override func copy(_ sender:Any?){
        guard selectedRange().length>0 else{return}
        clipboard.clearContents()
        clipboard.setString((string as NSString).substring(with:selectedRange()),forType:.string)
    }
    func handlePasteShortcut(_ event:NSEvent)->Bool {
        let modifiers=event.modifierFlags.intersection([.command,.shift,.control,.option])
        guard event.type == .keyDown,modifiers == [.command],event.keyCode==9 else{return false}
        if !event.isARepeat {paste(nil)}
        return true
    }
    override func performKeyEquivalent(with event:NSEvent)->Bool {
        if window?.firstResponder === self,IslandEditingShortcuts.handle(event,responder:self) {return true}
        return super.performKeyEquivalent(with:event)
    }
    override func validateUserInterfaceItem(_ item:NSValidatedUserInterfaceItem)->Bool {
        if item.action == #selector(paste(_:)),ImageAttachment.canRead(clipboard) {return isEditable}
        return super.validateUserInterfaceItem(item)
    }
    override func draggingEntered(_ sender:NSDraggingInfo)->NSDragOperation {
        ImageAttachment.canRead(sender.draggingPasteboard) ? .copy:super.draggingEntered(sender)
    }
    override func draggingUpdated(_ sender:NSDraggingInfo)->NSDragOperation {draggingEntered(sender)}
    override func prepareForDragOperation(_ sender:NSDraggingInfo)->Bool {
        ImageAttachment.canRead(sender.draggingPasteboard) || super.prepareForDragOperation(sender)
    }
    override func performDragOperation(_ sender:NSDraggingInfo)->Bool {
        if onImages?(sender.draggingPasteboard) == true {return true}
        return super.performDragOperation(sender)
    }
    override func acceptsFirstMouse(for event:NSEvent?)->Bool {true}
    override func becomeFirstResponder()->Bool {
        let accepted=super.becomeFirstResponder()
        if accepted {onFocusChange?(true)}
        return accepted
    }
    override func resignFirstResponder()->Bool {
        let accepted=super.resignFirstResponder()
        if accepted {onFocusChange?(false)}
        return accepted
    }
    override func mouseDown(with event:NSEvent){
        // A keyboard editor must activate its own window, even if it was
        // opened by a background notification while another app was active.
        NSApp.activate(ignoringOtherApps:true)
        window?.makeKeyAndOrderFront(nil);window?.makeFirstResponder(self)
        super.mouseDown(with:event)
    }
    override func keyDown(with event:NSEvent){
        if IslandEditingShortcuts.handle(event,responder:self) {return}
        let isReturn=event.keyCode==36 || event.keyCode==76
        if isReturn && !hasMarkedText() {
            guard isEditable else{return}
            if returnInsertsNewline || event.modifierFlags.contains(.shift) || event.modifierFlags.contains(.option) {
                insertNewlineIgnoringFieldEditor(nil)
                return
            }
            if !event.isARepeat {onSend?()}
            return
        }
        // Let the input method consume Return while a Chinese candidate is marked.
        super.keyDown(with:event)
    }
    override func viewDidChangeEffectiveAppearance(){
        super.viewDidChangeEffectiveAppearance();needsDisplay=true
    }
    override func draw(_ dirtyRect:NSRect){
        super.draw(dirtyRect)
        if string.isEmpty {
            (placeholder as NSString).draw(at:textContainerOrigin,withAttributes:[.font:Self.messageFont,.foregroundColor:NSColor.secondaryLabelColor,.paragraphStyle:Self.messageStyle])
        }
    }
}
final class MessageScrollView:NSScrollView {
    // SwiftUI can request focus before the editor has a window, or while
    // the panel is still becoming key. Consume each request only once.
    private var focusPending=false
    private var focusRequested=false
    func requestFocus(_ requested:Bool){
        if requested != focusRequested {
            focusRequested=requested
            focusPending=requested
        }
        applyFocus()
    }
    override func viewDidMoveToWindow(){
        super.viewDidMoveToWindow()
        let center=NotificationCenter.default
        center.removeObserver(self,name:NSWindow.didBecomeKeyNotification,object:nil)
        guard let window else{return}
        center.addObserver(self,selector:#selector(windowBecameKey(_:)),name:NSWindow.didBecomeKeyNotification,object:window)
        applyFocus()
    }
    @objc private func windowBecameKey(_ notification:Notification){applyFocus()}
    private func applyFocus(){
        guard focusPending,let window,window.isKeyWindow,!isHiddenOrHasHiddenAncestor,
              let editor=documentView as? SubmitTextView,editor.isEditable else{return}
        focusPending=false
        // Do not interrupt an active project name, search or title edit on a late draft focus request.
        if editor.accessibilityIdentifier()=="island-native-gpt-draft",
           (window.firstResponder as? NSTextView)?.isFieldEditor==true {return}
        if window.firstResponder !== editor {window.makeFirstResponder(editor)}
    }
    override var intrinsicContentSize:NSSize {NSSize(width:NSView.noIntrinsicMetric,height:NSView.noIntrinsicMetric)}
    override func layout(){
        super.layout()
        guard let editor=documentView as? SubmitTextView else{return}
        if abs(editor.frame.width-contentSize.width)>0.5 {editor.setFrameSize(NSSize(width:contentSize.width,height:editor.frame.height))}
        editor.restoreVisibleText()
    }
}
struct MessageEditor:NSViewRepresentable {
    @Binding var text:String
    @Binding var height:CGFloat
    var focusRequested:Bool
    var onSend:()->Void
    var onImages:(NSPasteboard)->Bool
    var maximumVisibleHeight:CGFloat=84
    var placeholder="询问任何问题"
    var inputIdentifier="island-message-input"
    var inputLabel="消息输入框，⌘V直接粘贴图片，回车发送，Shift回车换行"
    var enabled=true
    var returnInsertsNewline=false
    var onTextSend:((String)->Void)?
    var onFocusChange:(Bool)->Void={_ in}
    func makeCoordinator()->Coordinator {Coordinator(self)}
    func makeNSView(context:Context)->NSScrollView {
        let scroll=MessageScrollView()
        scroll.drawsBackground=false;scroll.borderType = .noBorder
        // macOS can choose a legacy scroller even when overlay was requested.
        // Keep its gutter reserved so showing it cannot rewrap the draft.
        scroll.hasVerticalScroller=true;scroll.autohidesScrollers=false
        scroll.hasHorizontalScroller=false
        scroll.scrollerStyle = .overlay
        scroll.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        scroll.setContentHuggingPriority(.defaultLow,for:.horizontal)
        let editor=SubmitTextView(frame:NSRect(x:0,y:0,width:1,height:24));editor.configure()
        editor.maximumVisibleHeight=maximumVisibleHeight
        editor.placeholder=placeholder;editor.isEditable=enabled;editor.returnInsertsNewline=returnInsertsNewline
        editor.setAccessibilityIdentifier(inputIdentifier)
        editor.setAccessibilityLabel(inputLabel)
        editor.delegate=context.coordinator
        editor.onSend={[weak editor] in if let onTextSend=onTextSend,let editor=editor {onTextSend(editor.string)}else{onSend()}}
        editor.onImages=onImages
        editor.onFocusChange={focused in DispatchQueue.main.async{onFocusChange(focused)}}
        editor.onLayout={[weak editor,weak coordinator=context.coordinator] in if let editor=editor {coordinator?.measure(editor)}}
        scroll.documentView=editor
        return scroll
    }
    func sizeThatFits(_ proposal:ProposedViewSize,nsView:NSScrollView,context:Context)->CGSize? {
        guard let width=proposal.width,width.isFinite else{return nil}
        // A compact window may allot less height than the draft's preferred
        // height. Keep the scroll view inside that allotment; its document can
        // continue growing and scroll normally without covering the send row.
        let available=proposal.height.flatMap{$0.isFinite ? $0:nil} ?? height
        return CGSize(width:max(1,width),height:max(24,min(height,available)))
    }
    func updateNSView(_ scroll:NSScrollView,context:Context){
        context.coordinator.parent=self
        guard let editor=scroll.documentView as? SubmitTextView else{return}
        editor.maximumVisibleHeight=maximumVisibleHeight
        editor.placeholder=placeholder;editor.isEditable=enabled;editor.returnInsertsNewline=returnInsertsNewline
        editor.onSend={[weak editor] in if let onTextSend=onTextSend,let editor=editor {onTextSend(editor.string)}else{onSend()}}
        editor.onImages=onImages
        editor.onFocusChange={focused in DispatchQueue.main.async{onFocusChange(focused)}}
        // Assign restored text only after the scroll view owns its document.
        // At the initial 1 pt placeholder width AppKit can otherwise keep a
        // stale, offscreen document origin after wrapping.
        if editor.string != text && !editor.hasMarkedText(){
            let selection=editor.selectedRange();editor.string=text
            let caret=context.coordinator.initialUpdate ? text.utf16.count:min(selection.location,text.utf16.count)
            editor.setSelectedRange(NSRange(location:caret,length:0))
            editor.needsDisplay=true
        }
        context.coordinator.initialUpdate=false
        (scroll as? MessageScrollView)?.requestFocus(focusRequested && enabled)
        context.coordinator.measure(editor)
    }
    final class Coordinator:NSObject,NSTextViewDelegate {
        var parent:MessageEditor
        var initialUpdate=true
        private var measurementScheduled=false
        init(_ parent:MessageEditor){self.parent=parent}
        func textDidChange(_ notification:Notification){
            guard let editor=notification.object as? SubmitTextView else{return}
            // Publish the live text before a height update can re-enter SwiftUI.
            // Otherwise that update can restore the previous draft/caret mid-edit.
            let latest=editor.string
            parent.text=latest
            measure(editor)
            editor.needsDisplay=true;editor.restoreVisibleText()
        }
        private func commitHeight(_ editor:SubmitTextView){
            guard (editor.textContainer?.containerSize.width ?? 0)>20 else{return}
            let measured=editor.documentHeight
            // Reserve the gutter to keep wrapping stable. An inactive legacy
            // scroll bar otherwise paints a grey rectangle in an empty field.
            if let bar=editor.enclosingScrollView?.verticalScroller {
                bar.alphaValue=measured>editor.maximumVisibleHeight+0.5 ? 1:0
            }
            // A Chinese input candidate can grow or shrink before it is
            // committed. Allow it to reveal a new line without bouncing back.
            let height=min(editor.maximumVisibleHeight,editor.hasMarkedText() ? max(parent.height,measured):measured)
            if abs(parent.height-height)>0.5 {
                var transaction=Transaction();transaction.disablesAnimations=true
                withTransaction(transaction){parent.height=height}
            }
            editor.restoreVisibleText()
        }
        func measure(_ editor:SubmitTextView){
            // Collapse all intermediate layout proposals into one measurement
            // of the final native width. Never enqueue a captured, stale height.
            guard !measurementScheduled else{return};measurementScheduled=true
            DispatchQueue.main.async{[weak self,weak editor] in
                guard let self=self else{return};self.measurementScheduled=false
                guard let editor=editor else{return};self.commitHeight(editor)
            }
        }
    }
}
