import SwiftUI
import AppKit
import QuartzCore

private let secondaryInk=ChatAppearance.secondaryInk

struct TranscriptPane:View,Equatable {
    @ObservedObject var imageThumbnails=ImageThumbnailStore.shared
    let chat:Conversation
    var activity=DesktopActivity()
    let items:[PendingMessage]
    let expanded:Bool
    let transcriptSelection:TranscriptSelectionGroup
    var preview:(ImageAttachment)->Void
    var retry:(String)->Void
    var openOriginal:()->Void
    var loadEarlier:()->Void={}
    var loadingEarlier=false
    var readError=""
    var compact=false
    static func ==(lhs:Self,rhs:Self)->Bool {
        lhs.activity === rhs.activity && lhs.chat==rhs.chat && lhs.items==rhs.items && lhs.expanded==rhs.expanded && lhs.transcriptSelection === rhs.transcriptSelection && lhs.loadingEarlier==rhs.loadingEarlier && lhs.readError==rhs.readError && lhs.compact==rhs.compact
    }
    var body:some View {
        VStack(spacing:0){
            HStack(alignment:.center){
                VStack(alignment:.leading,spacing:compact ? 2:4){
                    if !compact {Text(chat.project).font(.system(size:9)).foregroundStyle(secondaryInk).lineLimit(1)}
                    Text(chat.displayTitle.replacingOccurrences(of:"\n",with:" ")).font(.system(size:11,weight:.semibold)).lineLimit(1)
                }
                Spacer(minLength:6)
                Button{openOriginal()} label:{Image(systemName:"arrow.up.forward.square").font(.system(size:11))}.buttonStyle(.plain).help("打开原对话")
            }.padding(.horizontal,compact ? 9:16).padding(.vertical,compact ? 4:12)
            GeometryReader{viewport in
                let lines=ConversationTimeline.visibleLines(chat,items:items)
                NativeTranscript(chat:chat,lines:lines,items:items,expanded:expanded,selection:transcriptSelection,rowWidth:max(1,viewport.size.width-24),thumbnailRevision:imageThumbnails.revision,loadingEarlier:loadingEarlier,readError:readError,preview:preview,retry:retry,loadEarlier:loadEarlier)
                    .frame(width:viewport.size.width,height:viewport.size.height)
            }
            // Outside the scroller so streaming and browsing history never move the status.
            DesktopActivityBadge(activity:activity,chat:chat,expanded:expanded,readError:readError,compact:compact)
                .id(chat.id)
                .frame(maxWidth:.infinity,alignment:.leading)
                .padding(.horizontal,compact ? 9:16)
                .layoutPriority(1)
        }
    }
}

enum MessageImageGeometry {
    static func size(_ path:String)->CGSize {
        thumbnailSize(ImageAttachment.thumbnail(path))
    }
    static func thumbnailSize(_ image:NSImage?)->CGSize {
        guard let image,image.size.width>0,image.size.height>0 else{return CGSize(width:120,height:80)}
        return scaledSize(image.size)
    }
    static func scaledSize(_ size:CGSize)->CGSize {
        let scale=min(180/size.width,100/size.height)
        return CGSize(width:max(1,size.width*scale),height:max(1,size.height*scale))
    }
}

// Clip the messages with a fixed viewport mask. The scroll bar and controls
// stay outside this layer, and scrolling never needs to invalidate SwiftUI.
final class TranscriptTopFade {
    private let mask:CAGradientLayer={
        let layer=CAGradientLayer()
        layer.startPoint=CGPoint(x:0.5,y:0)
        layer.endPoint=CGPoint(x:0.5,y:1)
        layer.colors=[NSColor.clear.cgColor,NSColor.black.withAlphaComponent(0.32).cgColor,NSColor.black.cgColor]
        return layer
    }()
    private weak var clippedLayer:CALayer?

    func update(in clip:NSClipView) {
        guard clip.bounds.minY>3,clip.bounds.height>0 else{remove();return}
        if !clip.wantsLayer {clip.wantsLayer=true}
        guard let layer=clip.layer else{return}
        let bounds=layer.bounds
        guard bounds.height>0,layer.mask==nil || layer.mask===mask else{return}
        if layer.mask===mask,mask.frame==bounds {return}
        if clippedLayer !== layer {remove();clippedLayer=layer}
        let end=min(38/bounds.height,1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mask.frame=bounds
        mask.locations=[0,NSNumber(value:Double(end*0.35)),NSNumber(value:Double(end))]
        if layer.mask == nil {layer.mask=mask}
        CATransaction.commit()
    }

    func remove() {
        if clippedLayer?.mask === mask {clippedLayer?.mask=nil}
        clippedLayer=nil
    }
}

// The same row is used in short SwiftUI histories and recycled native rows.
struct TranscriptMessageLayout {
    let displayText:String
    let contentWidth:CGFloat
    let textContentWidth:CGFloat
    let height:CGFloat
    init(line:ChatLine,pending:PendingMessage?,rowWidth:CGFloat,imageSize:(String)->CGSize=MessageImageGeometry.size){
        #if CODEX_ISLAND_CHECKS || ISLAND_SCROLL_BENCH
        HistoryScrollWork.layouts+=1
        #endif
        displayText=line.displayText
        contentWidth=MessageBubble.width(line,rowWidth:rowWidth,displayText:displayText,imageSize:imageSize)-MessageBubble.padding*2
        var textOnly=line;textOnly.imagePaths=[]
        let hasStatus=pending.map{$0.state == .queued || ($0.state == .local && $0.lastError != nil)} ?? false
        textContentWidth=hasStatus || displayText.isEmpty ? contentWidth:min(contentWidth,MessageBubble.width(textOnly,rowWidth:rowWidth,displayText:displayText,imageSize:imageSize)-MessageBubble.padding*2)
        var parts:[CGFloat]=[]
        if !line.imagePaths.isEmpty {parts.append(line.imagePaths.map{imageSize($0).height}.max() ?? 0)}
        if !displayText.isEmpty {parts.append(SelectableMessageText.layout(displayText,markdown:line.role=="assistant").size(width:textContentWidth).height)}
        if let pending=pending,pending.state == .queued || (pending.state == .local && pending.lastError != nil) {parts.append(11)}
        let onlyImages = !line.imagePaths.isEmpty && displayText.isEmpty && parts.count==1
        height=(onlyImages ? 0:MessageBubble.padding*2)+parts.reduce(0,+)+CGFloat(max(0,parts.count-1))*7
    }
}
