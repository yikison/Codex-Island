import SwiftUI
import AppKit

enum MessageBubble {
    static let padding:CGFloat=12
    static let userFill=Color(nsColor:ChatAppearance.userColor)
    static let assistantFill=ChatAppearance.assistant
    static func limit(_ role:String,rowWidth:CGFloat)->CGFloat {
        max(24,min(ChatAppearance.readingWidth,rowWidth-20,rowWidth*(role=="user" ? 0.85:0.94)))
    }
    static func width(_ line:ChatLine,rowWidth:CGFloat,displayText:String?=nil,imageSize:(String)->CGSize=MessageImages.size)->CGFloat {
        let limit=limit(line.role,rowWidth:rowWidth)
        // Measure with the same native font/paragraph attributes as the visible
        // transcript. Explicit newlines use the widest line, not total length.
        let textWidth=SelectableMessageText.layout(displayText ?? line.displayText,markdown:line.role=="assistant").naturalWidth
        let mediaWidth=line.imagePaths.reduce(CGFloat.zero){$0+ceil(imageSize($1).width)}+CGFloat(max(0,line.imagePaths.count-1))*5
        return min(limit,max(1,textWidth,mediaWidth)+padding*2)
    }
}

struct MessageText:View,Equatable {
    var text:String
    var markdown:Bool
    var selectionGroup:TranscriptSelectionGroup?
    var conversationID=""
    var messageIndex=0
    var contentWidth:CGFloat?
    static func ==(lhs:Self,rhs:Self)->Bool {
        lhs.text==rhs.text && lhs.markdown==rhs.markdown && lhs.selectionGroup === rhs.selectionGroup && lhs.conversationID==rhs.conversationID && lhs.messageIndex==rhs.messageIndex && lhs.contentWidth==rhs.contentWidth
    }
    static func formatted(_ text:String)->AttributedString {
        (try? AttributedString(markdown:text,options:.init(interpretedSyntax:.inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
    var body:some View {
        SelectableMessageText(text:text,markdown:markdown,selectionGroup:selectionGroup,conversationID:conversationID,messageIndex:messageIndex,contentWidth:contentWidth)
            .frame(maxWidth:.infinity,alignment:.leading)
            .fixedSize(horizontal:false,vertical:true)

    }
}

// A conversation is rendered as separate text views to retain message bubbles,
// and images. Share selection explicitly instead of letting Cmd-A stop
// at one native text view. Weak membership never retains removed conversations.
final class TranscriptSelectionGroup:ObservableObject {
    private let members=NSHashTable<TranscriptTextView>.weakObjects()
    private let selectedViews=NSHashTable<TranscriptTextView>.weakObjects()
    private var conversationID=""
    private var copiedText:String?
    private(set) var transcriptLines:[ChatLine]=[]
    var gptReadingPosition:GPTReadingPosition?
    func setTranscript(_ lines:[ChatLine],conversationID:String){
        if self.conversationID != conversationID {clear();self.conversationID=conversationID}
        transcriptLines=lines
    }
    private(set) var changingSelection=false
    func register(_ view:TranscriptTextView,conversationID:String,index:Int) {
        if self.conversationID != conversationID {clear();self.conversationID=conversationID;transcriptLines=[]}
        view.conversationID=conversationID;view.messageIndex=index;members.add(view)
    }
    func selectAll(from source:TranscriptTextView) {
        clear()
        let views=members.allObjects.filter{$0.window === source.window && $0.conversationID==source.conversationID && !$0.string.isEmpty}
            .sorted{$0.messageIndex<$1.messageIndex}
        guard !views.isEmpty else{return}
        // Freeze exactly the selected text. A streaming reply must not silently
        // add unselected content to a later Cmd-C.
        copiedText=transcriptLines.isEmpty ? views.map(\.string).joined(separator:"\n\n"):
            transcriptLines.filter{!$0.displayText.isEmpty}.map{SelectableMessageText.attributed($0.displayText,markdown:$0.role=="assistant").string}.joined(separator:"\n\n")
        changingSelection=true
        for view in views {selectedViews.add(view);view.setSelectedRange(NSRange(location:0,length:(view.string as NSString).length))}
        changingSelection=false
    }
    func copy(from source:TranscriptTextView,to board:NSPasteboard)->Bool {
        guard let text=copiedText,selectedViews.contains(source) else{return false}
        board.clearContents();board.setString(text,forType:.string);return true
    }
    func clear() {
        guard !changingSelection else{return}
        changingSelection=true
        for view in selectedViews.allObjects {view.setSelectedRange(NSRange(location:min(view.selectedRange().location,(view.string as NSString).length),length:0))}
        selectedViews.removeAllObjects();copiedText=nil;changingSelection=false
    }
}

// Immutable presentation content survives lazy view destruction. Keep only a
// bounded set of widths per entry; resized and streaming content has its own key.
final class TranscriptTextLayout {
    let attributed:NSAttributedString
    private var sizes:[CGFloat:NSSize]=[:]
    init(_ attributed:NSAttributedString){self.attributed=attributed}
    lazy var naturalWidth:CGFloat = {
        guard attributed.length>0 else{return 0}
        var table=false
        attributed.enumerateAttribute(.paragraphStyle,in:NSRange(location:0,length:attributed.length)){value,_,stop in
            if let p=value as? NSParagraphStyle,p.textBlocks.contains(where:{$0 is NSTextTableBlock}) {table=true;stop.pointee=true}
        }
        if table {return 10000}
        // A complete paragraph already wider than the bubble cap proves that
        // no later paragraph can affect its width. Avoid sizing a growing reply.
        if attributed.length>1024 {
            let first=(attributed.string as NSString).paragraphRange(for:NSRange(location:0,length:0))
            if first.length<=512,attributed.attributedSubstring(from:first).size().width>=ChatAppearance.readingWidth {
                return ChatAppearance.readingWidth
            }
        }
        return ceil(attributed.size().width)+2
    }()
    func size(width:CGFloat)->NSSize {
        let width=max(1,width)
        if let cached=sizes[width] {return cached}
        let result=TranscriptTextMeasurer.shared.size(attributed,width:width)
        if sizes.count>=8 {sizes.removeAll(keepingCapacity:true)}
        sizes[width]=result;return result
    }
}

// One measuring engine, rather than a second TextKit graph for every native
// message view. It never touches the visible text container or its selection.
private final class TranscriptTextMeasurer {
    static let shared=TranscriptTextMeasurer()
    private let storage=NSTextStorage()
    private let layout=NSLayoutManager()
    private let container=NSTextContainer(containerSize:NSSize(width:1,height:CGFloat.greatestFiniteMagnitude))
    private var previous:NSAttributedString?
    private(set) var count=0
    private init(){container.lineFragmentPadding=0;layout.addTextContainer(container);storage.addLayoutManager(layout)}
    func size(_ value:NSAttributedString,width:CGFloat)->NSSize {
        count += 1
        if previous !== value {storage.setAttributedString(value);previous=value}
        container.containerSize=NSSize(width:width,height:CGFloat.greatestFiniteMagnitude)
        layout.ensureLayout(for:container)
        return NSSize(width:width,height:max(18,ceil(layout.usedRect(for:container).height)))
    }
}

final class TranscriptTextView:NSTextView,NSTextViewDelegate {
    private var renderedLayout:TranscriptTextLayout?
    private var applyingContent=false
    private var measuredSizes:[CGFloat:NSSize]=[:]
    private(set) var measurementCount=0
    static var totalMeasurementCount:Int {TranscriptTextMeasurer.shared.count}
    func invalidateMeasurements(){renderedLayout=nil;measuredSizes.removeAll(keepingCapacity:true)}
    func apply(_ content:TranscriptTextLayout){
        guard renderedLayout !== content else{return}
        let selection=selectedRange()
        // Preserve selection on status-only updates, and avoid a deep attributed
        // comparison whenever SwiftUI updates an unchanged native view.
        if textStorage?.isEqual(to:content.attributed) != true {
            // TextKit moves the insertion point while loading a row. That must
            // not cancel a selection in other rows when a thumbnail resizes.
            let previous=applyingContent
            applyingContent=true
            defer {applyingContent=previous}
            textStorage?.setAttributedString(content.attributed)
            if NSMaxRange(selection)<=content.attributed.length {setSelectedRange(selection)}
        }
        measuredSizes.removeAll(keepingCapacity:true);renderedLayout=content
    }
    // Named pasteboards in regression tests keep the user's clipboard intact.
    var copyPasteboard:NSPasteboard = .general
    weak var selectionGroup:TranscriptSelectionGroup?
    var conversationID=""
    var messageIndex=0
    override init(frame frameRect:NSRect) {
        // NSTextView(frame:) defaults to TextKit 2. Its viewport layout can
        // independently resize/reposition the view after SwiftUI has measured
        // a TextKit 1 height, clipping paragraphs inside the bubble's mask.
        // Use the same complete TextKit 1 layout as contentSize(width:).
        let storage=NSTextStorage(),layout=NSLayoutManager()
        let container=NSTextContainer(containerSize:NSSize(width:max(1,frameRect.width),height:CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding=0
        layout.addTextContainer(container);storage.addLayoutManager(layout)
        super.init(frame:frameRect,textContainer:container)
    }
    required init?(coder:NSCoder){super.init(coder:coder)}
    var keepsScrollPositionOnResize = false
    private var resizingWithoutScrolling = false

    override func setFrameSize(_ newSize: NSSize) {
        // TextKit can scroll the enclosing transcript to reveal text during
        // relayout. The native transcript owns restoration of that viewport.
        let previous = resizingWithoutScrolling
        resizingWithoutScrolling = previous || keepsScrollPositionOnResize
        defer { resizingWithoutScrolling = previous }
        super.setFrameSize(newSize)
    }

    override func scrollToVisible(_ rect: NSRect) -> Bool {
        guard !resizingWithoutScrolling else { return false }
        return super.scrollToVisible(rect)
    }

    override func viewDidChangeEffectiveAppearance(){
        super.viewDidChangeEffectiveAppearance()
        if let textStorage {layoutManager?.invalidateDisplay(forCharacterRange:NSRange(location:0,length:textStorage.length))}
        needsDisplay=true
    }
    func configure(){
        delegate=self
        isEditable=false;isSelectable=true;isRichText=true;drawsBackground=false
        // Transcript text is read-only; linguistic checking adds background work
        // to every historical message without providing an editing benefit.
        isContinuousSpellCheckingEnabled=false;isGrammarCheckingEnabled=false
        isAutomaticSpellingCorrectionEnabled=false;isAutomaticTextReplacementEnabled=false
        isAutomaticLinkDetectionEnabled=false;isAutomaticDataDetectionEnabled=false
        textContainerInset = .zero;textContainer?.lineFragmentPadding=0
        // SwiftUI owns the view's entire frame. AppKit must not replace its
        // height with a partial viewport estimate during scrolling or updates.
        isHorizontallyResizable=false;isVerticallyResizable=false
        textContainer?.widthTracksTextView=true;textContainer?.heightTracksTextView=false
        setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        setContentHuggingPriority(.defaultLow,for:.horizontal)
        setAccessibilityLabel("聊天正文，⌘A 全选本对话，⌘C 复制")
    }
    func textView(_ textView:NSTextView,clickedOnLink link:Any,at charIndex:Int)->Bool {
        TranscriptLinks.openFromClick(link)
    }
    override func selectAll(_ sender:Any?) {
        if let group=selectionGroup {group.selectAll(from:self)} else {super.selectAll(sender)}
    }
    override func setSelectedRange(_ charRange:NSRange,affinity:NSSelectionAffinity,stillSelecting flag:Bool) {
        if !applyingContent,charRange != selectedRange(),selectionGroup?.changingSelection==false {selectionGroup?.clear()}
        super.setSelectedRange(charRange,affinity:affinity,stillSelecting:flag)
    }
    override func copy(_ sender:Any?){
        if selectionGroup?.copy(from:self,to:copyPasteboard)==true {return}
        guard selectedRange().length>0 else{return}
        copyPasteboard.clearContents()
        copyPasteboard.setString((string as NSString).substring(with:selectedRange()),forType:.string)
    }
    override func performKeyEquivalent(with event:NSEvent)->Bool {
        if window?.firstResponder === self,IslandEditingShortcuts.handle(event,responder:self){return true}
        return super.performKeyEquivalent(with:event)
    }
    override func keyDown(with event:NSEvent){
        if !IslandEditingShortcuts.handle(event,responder:self){selectionGroup?.clear();super.keyDown(with:event)}
    }
    override func mouseDown(with event:NSEvent){selectionGroup?.clear();super.mouseDown(with:event)}
    override func resignFirstResponder()->Bool {
        let result=super.resignFirstResponder()
        if result {selectionGroup?.clear()}
        return result
    }
    func contentSize(width:CGFloat)->NSSize {
        let width=max(1,width)
        if let content=renderedLayout {
            let before=Self.totalMeasurementCount
            let result=content.size(width:width)
            measurementCount += Self.totalMeasurementCount-before
            return result
        }
        if let cached=measuredSizes[width] {return cached}
        guard let storage=textStorage else{return NSSize(width:width,height:18)}
        measurementCount += 1
        let result=TranscriptTextMeasurer.shared.size(NSAttributedString(attributedString:storage),width:width)
        if measuredSizes.count>=8 {measuredSizes.removeAll(keepingCapacity:true)}
        measuredSizes[width]=result;return result
    }
}

struct SelectableMessageText:NSViewRepresentable {
    var text:String
    var markdown:Bool
    var selectionGroup:TranscriptSelectionGroup?
    var conversationID=""
    var messageIndex=0
    var contentWidth:CGFloat?
    static func attributed(_ text:String,markdown:Bool)->NSAttributedString {
        layout(text,markdown:markdown).attributed
    }
    static func layout(_ text:String,markdown:Bool)->TranscriptTextLayout {
        let key=((markdown ? "md:":"plain:")+text) as NSString
        if let value=layoutCache.object(forKey:key) {return value}
        // Transport messages often end in a newline. TextKit gives that empty
        // last paragraph a full line of height. Trim only the display tail;
        // retain leading indentation, internal paragraphs and raw chat history.
        let end=text.lastIndex(where:{!$0.isWhitespace}).map{text.index(after:$0)} ?? text.startIndex
        let displayText=String(text[..<end])
        let value=markdown ? MarkdownBlocks.attributed(displayText):inline(displayText,markdown:false)
        let styled=NSMutableAttributedString(attributedString:value)
        if !markdown {styled.addAttribute(.foregroundColor,value:NSColor.white,range:NSRange(location:0,length:styled.length))}
        let content=TranscriptTextLayout(NSAttributedString(attributedString:styled));layoutCache.setObject(content,forKey:key,cost:key.length*2)
        return content
    }
    private static let layoutCache:NSCache<NSString,TranscriptTextLayout> = {
        let cache=NSCache<NSString,TranscriptTextLayout>();cache.countLimit=256;cache.totalCostLimit=4_000_000;return cache
    }()
    static func inline(_ text:String,markdown:Bool)->NSAttributedString {
        let result=NSMutableAttributedString(string:"")
        let content=markdown ? MessageText.formatted(text):AttributedString(text)
        let paragraph=NSMutableParagraphStyle();paragraph.lineBreakMode = .byWordWrapping;paragraph.lineBreakStrategy = .standard;paragraph.lineSpacing=5
        for run in content.runs {
            var font=NSFont.systemFont(ofSize:14)
            if run.inlinePresentationIntent?.contains(.code)==true {font=NSFont.monospacedSystemFont(ofSize:13,weight:.regular)}
            if run.inlinePresentationIntent?.contains(.stronglyEmphasized)==true {font=NSFontManager.shared.convert(font,toHaveTrait:.boldFontMask)}
            if run.inlinePresentationIntent?.contains(.emphasized)==true {font=NSFontManager.shared.convert(font,toHaveTrait:.italicFontMask)}
            var attributes:[NSAttributedString.Key:Any]=[.font:font,.foregroundColor:ChatAppearance.textColor,.paragraphStyle:paragraph]
            if let link=run.link {attributes[.link]=TranscriptLinks.localURL(link) ?? link}
            if run.inlinePresentationIntent?.contains(.strikethrough)==true {attributes[.strikethroughStyle]=NSUnderlineStyle.single.rawValue}
            result.append(NSAttributedString(string:String(content[run.range].characters),attributes:attributes))
        }
        return result
    }
    func makeNSView(context:Context)->TranscriptTextView {
        let view=TranscriptTextView(frame:.zero)
        view.configure()
        return view
    }
    func updateNSView(_ view:TranscriptTextView,context:Context){
        if view.selectionGroup !== selectionGroup {view.selectionGroup?.clear();view.selectionGroup=selectionGroup}
        selectionGroup?.register(view,conversationID:conversationID,index:messageIndex)
        view.apply(Self.layout(text,markdown:markdown))
    }
    func sizeThatFits(_ proposal:ProposedViewSize,nsView:TranscriptTextView,context:Context)->CGSize? {
        guard let width=contentWidth ?? proposal.width,width.isFinite else{return nil}
        return nsView.contentSize(width:width)
    }
}
