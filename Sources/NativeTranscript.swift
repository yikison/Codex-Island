import AppKit
import SwiftUI

struct GPTReadingScope:Equatable {
    let archive:URL
    let project:String?
    let managedOwner:String?
    let conversation:String
}

struct GPTReadingPosition {
    let scope:GPTReadingScope
    let rowID:String
    let offset:CGFloat
    let width:CGFloat
    let character:Int?
    let viewportOffset:CGFloat?
    let textHash:Int?
    let pageID:ObjectIdentifier?
    let turnID:UUID?
    let wasSending:Bool
}

// Keep SwiftUI message content, but let AppKit own long-history scrolling and
// row reuse. Scrolling no longer invalidates a LazyVStack's entire layout graph.
struct NativeTranscript:NSViewRepresentable {
    let chat:Conversation
    let lines:[ChatLine]
    let items:[PendingMessage]
    var expanded=true
    let selection:TranscriptSelectionGroup
    let rowWidth:CGFloat
    let thumbnailRevision:Int
    let loadingEarlier:Bool
    let readError:String
    var preview:(ImageAttachment)->Void
    var retry:(String)->Void
    var loadEarlier:()->Void
    var plainReplies=false
    var gptTurnID:UUID?=nil
    var gptReadingScope:GPTReadingScope?=nil
    var gptPositions:GPTReadingPositions?=nil
    var gptPageID:ObjectIdentifier?=nil
    var sourceCounts:[String:Int]=[:]
    var showSources:((String)->Void)?=nil
    var editableQuestions:Set<String>=[]
    var editQuestion:((String)->Void)?=nil
    func makeCoordinator()->Coordinator {Coordinator()}
    func makeNSView(context:Context)->NativeTranscriptScrollView {
        let scroll=NativeTranscriptScrollView()
        scroll.owner=context.coordinator
        scroll.drawsBackground=false;scroll.contentView.drawsBackground=false
        scroll.borderType = .noBorder;scroll.hasVerticalScroller=true;scroll.hasHorizontalScroller=false
        scroll.autohidesScrollers=true;scroll.scrollerStyle = .overlay
        let table=NSTableView(frame:.zero)
        table.headerView=nil;table.backgroundColor = .clear;table.focusRingType = .none
        table.style = .plain;table.rowSizeStyle = .custom
        table.intercellSpacing = .zero;table.selectionHighlightStyle = .none
        table.allowsTypeSelect=false;table.allowsColumnResizing=false;table.usesAutomaticRowHeights=false
        let column=NSTableColumn(identifier:NSUserInterfaceItemIdentifier("messages"))
        column.resizingMask = .autoresizingMask;table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource=context.coordinator;table.delegate=context.coordinator
        table.autoresizingMask=[.width]
        scroll.documentView=table
        context.coordinator.attach(scroll,table:table)
        return scroll
    }
    func updateNSView(_ scroll:NativeTranscriptScrollView,context:Context){context.coordinator.update(self)}
    static func dismantleNSView(_ view:NativeTranscriptScrollView,coordinator:Coordinator){coordinator.stop();view.documentView=nil}

    final class Coordinator:NSObject,NSTableViewDataSource,NSTableViewDelegate {
        private enum Content {case earlier,message(Int,TranscriptMessageLayout),sources(String,Int),bottom}
        private struct Row {var id:String;let content:Content;let height:CGFloat;let top:CGFloat}
        private enum Destination {
            case bottom,anchor(String,CGFloat),offset(CGFloat)
            case text(String,character:Int,viewportOffset:CGFloat,rowOffset:CGFloat)
        }
        private struct CachedLayout {
            let line:ChatLine
            let pending:PendingMessage?
            let layout:TranscriptMessageLayout
        }
        private var layouts:[String:CachedLayout]=[:]
        private var rows:[Row]=[]
        private var imageSizes:[String:CGSize]=[:]
        private var value:NativeTranscript?
        private weak var scroll:NativeTranscriptScrollView?
        private weak var table:NSTableView?
        private var observer:Any?
        private var followsBottom=true
        private var updating=false
        private var destination:Destination?
        private var earlierAnchor:String?
        private var deferredTail:NativeTranscript?
        private var tailTimer:Timer?
        private var deferredClip:CGRect?
        private let tailDelay:TimeInterval=0.16
        private var viewportSize=NSSize.zero
        private let topFade=TranscriptTopFade()
        func attach(_ scroll:NativeTranscriptScrollView,table:NSTableView){
            self.scroll=scroll;self.table=table
            scroll.contentView.postsBoundsChangedNotifications=true
            observer=NotificationCenter.default.addObserver(forName:NSView.boundsDidChangeNotification,object:scroll.contentView,queue:.main){[weak self] _ in
                guard let self=self,let scroll=self.scroll,let document=scroll.documentView else{return}
                self.topFade.update(in:scroll.contentView)
                guard !self.updating else{return}
                self.followsBottom=document.bounds.height-scroll.contentView.bounds.maxY<=2
                if let timer=self.tailTimer,self.deferredClip != scroll.contentView.bounds {
                    self.deferredClip=scroll.contentView.bounds
                    timer.fireDate=self.tailIsDistant ? Date().addingTimeInterval(self.tailDelay):Date()
                }
            }
        }
        private var tailIsDistant:Bool {
            guard rows.count>=2,let scroll,let table,scroll.contentView.bounds.height>0 else{return false}
            let visible=scroll.contentView.bounds
            return table.rect(ofRow:rows.count-2).minY-visible.maxY>visible.height
        }
        private func clearDeferredTail(){
            tailTimer?.invalidate();tailTimer=nil;deferredTail=nil;deferredClip=nil
        }
        private func needsImageRefresh(_ next:NativeTranscript,after previous:NativeTranscript)->Bool {
            guard previous.thumbnailRevision != next.thumbnailRevision else{return false}
            // Only the most recent publication has a known set of changed paths.
            let cache=ImageThumbnailStore.shared
            guard previous.thumbnailRevision &+ 1 == next.thumbnailRevision,
                  cache.revision==next.thumbnailRevision else{return true}
            return next.lines.contains {line in line.imagePaths.contains(where:cache.lastPublishedPaths.contains)}
        }
        private func flushDeferredTail(){
            guard let latest=deferredTail else{return}
            clearDeferredTail();apply(latest)
        }
        private func rememberGPTReading() {
            guard let value,let scope=value.gptReadingScope,let table,let scroll,
                  scroll.contentView.bounds.height>0 else{return}
            if followsBottom || rows.isEmpty {
                value.selection.gptReadingPosition=nil
                value.gptPositions?[scope]=nil
                return
            }
            let origin=scroll.contentView.bounds.minY
            let index=table.row(at:NSPoint(x:1,y:max(0,origin)))
            guard rows.indices.contains(index) else{return}
            let row=rows[index]
            let cell=table.view(atColumn:0,row:index,makeIfNecessary:false) as? NativeMessageCell
            let point=cell?.readingPosition(in:table,near:origin+40)
            let textHash:Int?
            if case .message(let line,_)=row.content,value.lines.indices.contains(line) {
                textHash=value.lines[line].text.hashValue
            } else {textHash=nil}
            value.selection.gptReadingPosition=GPTReadingPosition(scope:scope,rowID:row.id,
                offset:origin-table.rect(ofRow:index).minY,width:value.rowWidth,
                character:point?.character,viewportOffset:point.map{$0.y-origin},textHash:textHash,
                pageID:value.gptPageID,turnID:value.gptTurnID,wasSending:value.chat.active)
            value.gptPositions?[scope]=value.selection.gptReadingPosition
        }

        func stop(){
            if observer != nil {rememberGPTReading()}
            clearDeferredTail()
            if let observer=observer {NotificationCenter.default.removeObserver(observer);self.observer=nil}
            topFade.remove()
            table?.dataSource=nil;table?.delegate=nil
        }
        deinit {stop()}
        func update(_ next:NativeTranscript){
            // The reply below the next viewport cannot affect the reader's position.
            // Coalesce its text measurement while the user scrolls older messages.
            // Copy always sees the latest content, and nearing the tail flushes it.
            if let old=value,old.chat.id==next.chat.id,old.selection === next.selection,
               old.gptReadingScope==next.gptReadingScope,old.rowWidth==next.rowWidth,
               old.plainReplies==next.plainReplies,old.expanded==next.expanded,
               old.gptTurnID==next.gptTurnID,old.gptPageID==next.gptPageID,
               !needsImageRefresh(next,after:deferredTail ?? old),old.chat.historyLimit==next.chat.historyLimit,
               old.chat.hasEarlierMessages==next.chat.hasEarlierMessages,old.loadingEarlier==next.loadingEarlier,
               old.items.filter({$0.threadID==next.chat.id})==next.items.filter({$0.threadID==next.chat.id}),
               old.sourceCounts==next.sourceCounts,old.editableQuestions==next.editableQuestions,old.lines.count==next.lines.count,
               let last=next.lines.last,let previous=old.lines.last,last.id==previous.id,
               last.role=="assistant",last.role==previous.role,last.text != previous.text,
               last.imagePaths==previous.imagePaths,last.pendingID==previous.pendingID,
               tailIsDistant,old.lines.dropLast().elementsEqual(next.lines.dropLast()) {
                next.selection.setTranscript(next.lines,conversationID:next.chat.id)
                // Keep the latest callbacks without postponing layout on identical redraws.
                let changed=deferredTail?.lines.last?.text != last.text
                deferredTail=next
                guard changed else{return}
                deferredClip=scroll?.contentView.bounds
                if let tailTimer {tailTimer.fireDate=Date().addingTimeInterval(tailDelay)}
                else {
                    let timer=Timer(timeInterval:tailDelay,repeats:false){[weak self] _ in self?.flushDeferredTail()}
                    tailTimer=timer;RunLoop.main.add(timer,forMode:.common)
                }
                return
            }
            // A cancelled tail can revert to the displayed lines. Its selection
            // snapshot still contains the intermediate text, even without reflow.
            let resyncSelection=deferredTail?.selection === next.selection
            clearDeferredTail();apply(next,resyncSelection:resyncSelection)
        }
        private func stable(_ previous:ChatLine,_ current:ChatLine,_ character:Int)->Bool {
            if previous==current {return true}
            // Streaming Markdown may rewrite earlier glyphs as delimiters
            // arrive. TextKit indexes the rendered string in UTF-16.
            guard previous.role=="assistant",current.role=="assistant",
                  current.text.utf8.starts(with:previous.text.utf8) else{return false}
            let before=SelectableMessageText.attributed(previous.displayText,markdown:true).string.utf16
            let after=SelectableMessageText.attributed(current.displayText,markdown:true).string.utf16
            return character<before.count && after.starts(with:before.prefix(character+1))
        }
        // The current pair can only become the last pair. Matching the previous
        // history also rules out a later turn that happens to repeat both texts.
        private func savedPair(_ lines:[ChatLine],_ next:NativeTranscript,turnID:UUID?,allowAppend:Bool)->Bool {
            guard !next.chat.active,let turn=next.gptTurnID,turnID==nil || turnID==turn,
                  lines.count==next.lines.count,lines.count>=2 else{return false}
            let i=lines.count-2
            let question=lines[i],answer=lines[i+1],saved=next.lines[i],reply=next.lines[i+1]
            guard question.id=="current-q",answer.id=="current-a",
                  saved.id==turn.uuidString+"-q",reply.id==turn.uuidString+"-a",
                  question.text.utf8.elementsEqual(saved.text.utf8),question.imagePaths.count==saved.imagePaths.count,
                  answer.text.utf8.elementsEqual(reply.text.utf8) ||
                    (allowAppend && !answer.text.isEmpty && reply.text.utf8.starts(with:answer.text.utf8)),
                  !lines.contains(where:{$0.id==reply.id}) else{return false}
            return lines.prefix(i).elementsEqual(next.lines.prefix(i))
        }
        private func savedReply(_ old:NativeTranscript,_ next:NativeTranscript)->Bool {
            old.plainReplies && next.plainReplies && old.selection === next.selection &&
                old.chat.id==next.chat.id && old.gptReadingScope==next.gptReadingScope &&
                (old.chat.active || old.gptTurnID != nil) &&
                savedPair(old.lines,next,turnID:old.gptTurnID,allowAppend:false)
        }
        private func returningRow(_ mark:GPTReadingPosition,_ lines:[ChatLine],_ next:NativeTranscript)->String? {
            guard mark.rowID=="current-q" || mark.rowID=="current-a" else{return mark.rowID}
            guard let page=mark.pageID,page==next.gptPageID,lines.count==next.lines.count,
                  lines.count>=2,lines.last?.id=="current-a" else{return nil}
            if next.lines.last?.id=="current-a" {
                guard mark.turnID==nil || mark.turnID==next.gptTurnID,
                      lines.dropLast().elementsEqual(next.lines.dropLast()) else{return nil}
                return mark.rowID
            }
            guard mark.wasSending || mark.turnID != nil,
                  savedPair(lines,next,turnID:mark.turnID,allowAppend:mark.turnID==nil) else{return nil}
            return next.lines[lines.count-(mark.rowID=="current-q" ? 2:1)].id
        }
        private func apply(_ next:NativeTranscript,resyncSelection:Bool=false){
            guard let table=table,let scroll=scroll else{return}
            let old=value
            let switched=old?.chat.id != next.chat.id || old?.gptReadingScope != next.gptReadingScope ||
                (next.plainReplies && old?.selection !== next.selection)
            if switched {
                rememberGPTReading()
                if old?.selection === next.selection,old?.gptReadingScope != next.gptReadingScope {
                    next.selection.clear()
                }
            }
            value=next
            let linesChanged=switched || old?.lines != next.lines
            // The tab already owns its last transcript for copy. Use that snapshot
            // before replacing it, without retaining message bodies in bookmarks.
            let previousLines=switched && next.gptReadingScope != nil ? next.selection.transcriptLines : []
            if linesChanged || resyncSelection {next.selection.setTranscript(next.lines,conversationID:next.chat.id)}
            let widthChanged=old?.rowWidth != next.rowWidth
            let earlierChanged=old?.chat.hasEarlierMessages != next.chat.hasEarlierMessages
            let pageChanged=old?.chat.historyLimit != next.chat.historyLimit
            let revisionChanged=old?.thumbnailRevision != next.thumbnailRevision
            let pending=Dictionary(next.items.filter{$0.threadID==next.chat.id}.map{($0.id,$0)},uniquingKeysWith:{_,last in last})
            let previousPending=old?.items.filter{$0.threadID==next.chat.id} ?? []
            let pendingChanged=previousPending.count != pending.count || previousPending.contains{pending[$0.id] != $0}
            guard linesChanged || widthChanged || earlierChanged || pageChanged || pendingChanged || old?.sourceCounts != next.sourceCounts ||
                    revisionChanged || old?.loadingEarlier != next.loadingEarlier || old?.editableQuestions != next.editableQuestions else{return}
            let paths=Set(next.lines.flatMap(\.imagePaths))
            let cache=ImageThumbnailStore.shared
            let refreshed:Set<String>
            if revisionChanged && !switched {
                refreshed=old?.thumbnailRevision==next.thumbnailRevision-1 ? paths.intersection(cache.lastPublishedPaths):paths
            } else {refreshed=[]}
            let oldSizes=imageSizes
            imageSizes=imageSizes.filter{paths.contains($0.key)}
            for path in paths where switched || refreshed.contains(path) || imageSizes[path]==nil {
                if let image=cache.cachedImage(path),image.size.width>0,image.size.height>0 {
                    imageSizes[path]=MessageImageGeometry.scaledSize(image.size)
                }
            }
            let resized=Set(paths.filter{oldSizes[$0] != imageSizes[$0]})
            let oldY=scroll.contentView.bounds.minY
            var oldRows=rows
            // Keep AppKit's existing rows in place during the handoff. Reloading
            // the entire table can move the clip again after anchor restoration.
            if linesChanged,let old,savedReply(old,next) {
                for i in oldRows.indices.suffix(3) {
                    if case .message(let index,_)=oldRows[i].content {
                        let id=next.lines[index].id
                        // A resize may already be waiting for the next layout.
                        switch destination {
                        case .text(oldRows[i].id,let character,let offset,let fallback):
                            destination = .text(id,character:character,viewportOffset:offset,rowOffset:fallback)
                        case .anchor(oldRows[i].id,let offset):destination = .anchor(id,offset)
                        default:break
                        }
                        oldRows[i].id=id
                    }
                }
            }
            if !switched,destination==nil,earlierAnchor==nil,!oldRows.isEmpty {
                followsBottom=table.rect(ofRow:oldRows.count-1).maxY-scroll.contentView.bounds.maxY<=2
            }
            let visibleRow=table.row(at:NSPoint(x:1,y:max(0,oldY)))
            var reader:Destination = oldRows.indices.contains(visibleRow) ?
                .anchor(oldRows[visibleRow].id,oldY-table.rect(ofRow:visibleRow).minY):.offset(oldY)
            // A deferred stream update can arrive with the resize. Only the
            // message under the reader needs to keep its character positions.
            if widthChanged,next.plainReplies,!switched,!followsBottom,
               oldRows.indices.contains(visibleRow),case .message(let index,_)=oldRows[visibleRow].content,
               next.lines.indices.contains(index),let previous=old?.lines[index],oldRows[visibleRow].id==next.lines[index].id {
                let current=next.lines[index]
                if case .text(let id,let character,_,_) = destination,id==current.id,stable(previous,current,character) {
                    reader=destination ?? reader
                } else if let cell=table.view(atColumn:0,row:visibleRow,makeIfNecessary:false) as? NativeMessageCell,
                        let position=cell.readingPosition(in:table,near:oldY+40),stable(previous,current,position.character) {
                    // A point offset inside the same message can lead to a different
                    // paragraph when a long reply wraps at the new width.
                    reader = .text(oldRows[visibleRow].id,character:position.character,
                                   viewportOffset:position.y-oldY,rowOffset:oldY-table.rect(ofRow:visibleRow).minY)
                }
            }
            // Streaming usually keeps the same unique keys. Replace only measured
            // entries then. Rebuild on key changes to drop obsolete messages.
            let reuseLayouts = !switched && layouts.count==next.lines.count &&
                old?.lines.elementsEqual(next.lines,by:{$0.id==$1.id}) == true
            var changed=IndexSet(),heights=IndexSet(),newLayouts=[String:CachedLayout]()
            if !reuseLayouts {newLayouts.reserveCapacity(next.lines.count)}
            var newRows=[Row]()
            newRows.reserveCapacity(next.lines.count+2)
            func append(_ id:String,_ content:Content,_ height:CGFloat,redraw:Bool){
                let index=newRows.count,top:CGFloat=index==0 ? 6:0
                let row=Row(id:id,content:content,height:height+13+top,top:top)
                newRows.append(row)
                if redraw {changed.insert(index)}
                if oldRows.indices.contains(index),oldRows[index].id==id,oldRows[index].height != row.height {heights.insert(index)}
            }
            if next.chat.hasEarlierMessages {append("earlier",.earlier,26,redraw:old?.loadingEarlier != next.loadingEarlier)}
            for (index,line) in next.lines.enumerated(){
                let item=line.pendingID.flatMap{pending[$0]}
                let prior=switched ? nil:layouts[line.id]
                let entry:CachedLayout
                var measure=prior?.line != line || prior?.pending != item || line.imagePaths.contains(where:resized.contains)
                if widthChanged,!measure,let prior,let old {
                    let was=MessageBubble.limit(line.role,rowWidth:old.rowWidth)
                    let limit=MessageBubble.limit(line.role,rowWidth:next.rowWidth)
                    let used=prior.layout.contentWidth+MessageBubble.padding*2
                    measure=was != limit && (used>=was || used>limit)
                }
                if !measure,let prior {entry=prior}
                else {
                    let layout=TranscriptMessageLayout(line:line,pending:item,rowWidth:next.rowWidth,imageSize:{self.imageSizes[$0] ?? CGSize(width:120,height:80)})
                    entry=CachedLayout(line:line,pending:item,layout:layout)
                }
                if !reuseLayouts {newLayouts[line.id]=entry}
                else if measure {layouts[line.id]=entry}
                let editsChanged=old?.editableQuestions.contains(line.id) != next.editableQuestions.contains(line.id)
                append(line.id,.message(index,entry.layout),entry.layout.height,
                       redraw:widthChanged || measure || editsChanged || line.imagePaths.contains(where:refreshed.contains))
                if let count=next.sourceCounts[line.id],count>0 {
                    append(line.id+"-sources",.sources(line.id,count),20,redraw:old?.sourceCounts[line.id] != count)
                }
            }
            newRows.append(Row(id:"bottom",content:.bottom,height:7,top:0))
            let structureChanged=switched || !newRows.elementsEqual(oldRows,by:{$0.id==$1.id})
            guard structureChanged || !changed.isEmpty || !heights.isEmpty || pageChanged else{return}
            updating=true;defer{updating=false}
            rows=newRows
            if !reuseLayouts {layouts=newLayouts}
            let addedAtEnd = !switched && newRows.count>oldRows.count && oldRows.count>0 &&
                zip(oldRows.dropLast(),newRows).allSatisfy{$0.id==$1.id}
            if structureChanged && !addedAtEnd {
                #if CODEX_ISLAND_CHECKS || ISLAND_SCROLL_BENCH
                HistoryScrollWork.reloads+=1
                #endif
                table.reloadData()
            } else {
                if addedAtEnd {
                    let added=IndexSet(integersIn:oldRows.count-1..<newRows.count-1)
                    table.insertRows(at:added,withAnimation:[]);changed.subtract(added)
                }
                NSAnimationContext.runAnimationGroup { context in
                    context.duration=0;context.allowsImplicitAnimation=false
                    if !heights.isEmpty {table.noteHeightOfRows(withIndexesChanged:heights)}
                    let mounted=IndexSet(changed.filter{table.rowView(atRow:$0,makeIfNecessary:false) != nil})
                    if !mounted.isEmpty {table.reloadData(forRowIndexes:mounted,columnIndexes:IndexSet(integer:0))}
                }
            }
            if widthChanged {
                table.setFrameSize(NSSize(width:max(1,next.rowWidth+24),height:table.frame.height))
                table.tableColumns.first?.width=max(1,next.rowWidth+24)
            }
            if switched {
                earlierAnchor=nil
                if let scope=next.gptReadingScope,
                   let bookmark=next.selection.gptReadingPosition ?? next.gptPositions?[scope],bookmark.scope==scope,
                   let id=returningRow(bookmark,previousLines,next),
                   let row=rows.first(where:{$0.id==id}) {
                    followsBottom=false
                    let offset=min(bookmark.offset,max(0,row.height-1))
                    if bookmark.width != next.rowWidth,case .message(let index,_)=row.content,
                       let character=bookmark.character,let viewportOffset=bookmark.viewportOffset,
                       next.lines[index].text.hashValue==bookmark.textHash ||
                        (bookmark.rowID=="current-a" && previousLines.indices.contains(index) &&
                         stable(previousLines[index],next.lines[index],character)) {
                        destination = .text(row.id,character:character,viewportOffset:viewportOffset,rowOffset:offset)
                    } else {
                        destination = .anchor(row.id,offset)
                    }
                } else {
                    next.selection.gptReadingPosition=nil
                    followsBottom=true
                    destination = .bottom
                }
            }
            else if let anchor=earlierAnchor,pageChanged {destination = .anchor(anchor,0);earlierAnchor=nil}
            else if followsBottom {destination = .bottom}
            else if structureChanged || !heights.isEmpty {destination=reader}
            scroll.needsLayout=true
        }
        func layoutCompleted(){
            if !updating,deferredTail != nil,!tailIsDistant {flushDeferredTail()}
            guard !updating,let scroll=scroll,let table=table,scroll.contentView.bounds.height>0 else{return}
            defer{topFade.update(in:scroll.contentView)}
            // A representable can resize the clip from zero after reloadData.
            // AppKit may temporarily extend the document by that viewport delta;
            // anchor scrolling to the actual final row, never to empty space.
            let contentHeight=table.numberOfRows>0 ? table.rect(ofRow:table.numberOfRows-1).maxY:0
            if abs(table.frame.height-contentHeight)>0.5 {
                updating=true;table.setFrameSize(NSSize(width:table.frame.width,height:contentHeight));updating=false
            }
            let size=scroll.contentView.bounds.size
            if size != viewportSize {viewportSize=size;if followsBottom {destination = .bottom}}
            guard let target=destination else{return}
            destination=nil;updating=true;defer{updating=false}
            let y:CGFloat
            switch target {
            case .bottom:y=max(0,table.bounds.height-size.height)
            case .offset(let offset):y=min(offset,max(0,table.bounds.height-size.height))
            case .anchor(let id,let offset):y=rows.firstIndex(where:{$0.id==id}).map{table.rect(ofRow:$0).minY+offset} ?? scroll.contentView.bounds.minY
            case .text(let id,let character,let viewportOffset,let rowOffset):
                if let index=rows.firstIndex(where:{$0.id==id}) {
                    let cell=table.view(atColumn:0,row:index,makeIfNecessary:true) as? NativeMessageCell
                    y=cell?.lineTop(for:character,in:table).map{$0-viewportOffset} ?? (table.rect(ofRow:index).minY+rowOffset)
                } else {y=scroll.contentView.bounds.minY}
            }
            // A truncated reply can be shorter than the previous in-row offset.
            let targetY=max(0,min(y,contentHeight-size.height))
            if abs(targetY-scroll.contentView.bounds.minY)>0.25 {scroll.contentView.scroll(to:NSPoint(x:0,y:targetY));scroll.reflectScrolledClipView(scroll.contentView)}
        }
        func requestEarlier(){
            guard let value,value.chat.hasEarlierMessages,!value.loadingEarlier else{return}
            followsBottom=false;earlierAnchor=value.lines.first?.id;value.loadEarlier()
        }
        func numberOfRows(in tableView:NSTableView)->Int {rows.count}
        func tableView(_ tableView:NSTableView,heightOfRow row:Int)->CGFloat {rows[row].height}
        func tableView(_ tableView:NSTableView,shouldSelectRow row:Int)->Bool {false}
        func tableView(_ tableView:NSTableView,viewFor tableColumn:NSTableColumn?,row index:Int)->NSView? {
            guard let value=value else{return nil}
            let row=rows[index],root:AnyView,bodyHeight=row.height-row.top-13
            switch row.content {
            case .message(let index,let layout):
                let line=value.lines[index]
                let pending=line.pendingID.flatMap{id in value.items.first(where:{$0.id==id})}
                let identifier=NSUserInterfaceItemIdentifier("native-message")
                let cell=(tableView.makeView(withIdentifier:identifier,owner:nil) as? NativeMessageCell) ?? NativeMessageCell()
                cell.identifier=identifier
                cell.update(line:line,pending:pending,layout:layout,rowWidth:value.rowWidth,top:row.top,selection:value.selection,conversationID:value.chat.id,index:index,preview:value.preview,retry:value.retry,plainReplies:value.plainReplies)
                cell.setEditAction(value.editableQuestions.contains(line.id) ? {[weak self] in
                    self?.value?.editQuestion?(line.id)
                }:nil)
                return cell
            case .earlier:
                root=AnyView(Button(value.loadingEarlier ? "正在加载…":"加载更早消息"){[weak self] in
                    self?.requestEarlier()
                }.font(.system(size:11)).buttonStyle(.plain).foregroundStyle(.secondary).disabled(value.loadingEarlier)
                    .frame(maxWidth:.infinity).padding(.vertical,6).accessibilityIdentifier("island-load-earlier"))
            case .sources(let id,let count):
                root=AnyView(Button("查看出处（\(count)）"){[weak self] in
                    self?.value?.showSources?(id)
                }.font(.system(size:11)).buttonStyle(.link)
                    .frame(maxWidth:.infinity,alignment:.leading).accessibilityIdentifier("island-answer-sources"))
            case .bottom:root=AnyView(Color.clear)
            }
            let cell=(tableView.makeView(withIdentifier:NSUserInterfaceItemIdentifier("accessory"),owner:nil) as? NativeTranscriptCell) ?? NativeTranscriptCell()
            cell.identifier=NSUserInterfaceItemIdentifier("accessory")
            cell.update(root:root,rowWidth:value.rowWidth,height:max(1,bodyHeight),top:row.top)
            return cell
        }
    }
}

final class NativeTranscriptScrollView:NSScrollView {
    weak var owner:NativeTranscript.Coordinator?
    override func layout(){super.layout();owner?.layoutCompleted()}
}

private final class NativeTranscriptCell:NSTableCellView {
    private var host:NSHostingView<AnyView>?
    override var isFlipped:Bool {true}
    func update(root:AnyView,rowWidth:CGFloat,height:CGFloat,top:CGFloat){
        let content=AnyView(root.frame(width:rowWidth,height:height,alignment:.topLeading).foregroundStyle(ChatAppearance.ink))
        if let host=host {host.rootView=content}
        else {let view=NSHostingView(rootView:content);view.sizingOptions=[];addSubview(view);host=view}
        host?.frame=NSRect(x:12,y:top,width:rowWidth,height:height)
    }
}

// Recycled message cells contain no hosting/layout graph. Native text retains
// selection, links and the same TextKit renderer used for cached measurement.
private final class NativeMessageCell:NSTableCellView {
    private let bubble=NativeFlippedView()
    private let surface=NativeFlippedView()
    private let text=TranscriptTextView(frame:.zero)
    private var images:NSScrollView?
    private var status:NSView?
    private var paths:[String]=[]
    private var preview:((ImageAttachment)->Void)?
    private var retry:((String)->Void)?
    private var retryID=""
    private var editButton:NSButton?
    private var editAction:(()->Void)?
    private var representedID:String?
    private var isUser=false
    override var isFlipped:Bool {true}
    override init(frame:NSRect){
        super.init(frame:frame)
        bubble.wantsLayer=true;surface.wantsLayer=true;surface.layer?.cornerRadius=18;surface.layer?.cornerCurve = .continuous
        addSubview(bubble);bubble.addSubview(surface);text.configure();bubble.addSubview(text)
    }
    required init?(coder:NSCoder){fatalError("init(coder:) is not used")}
    func setEditAction(_ action:(()->Void)?) {
        editAction=action
        guard action != nil else{editButton?.isHidden=true;return}
        if editButton==nil {
            let button=NSButton(title:"",target:self,action:#selector(editMessage))
            button.image=NSImage(systemSymbolName:"pencil",accessibilityDescription:nil)
            button.imagePosition = .imageOnly
            button.isBordered=false;button.contentTintColor=ChatAppearance.secondaryColor
            button.toolTip="在新标签编辑重发"
            button.setAccessibilityLabel("在新标签编辑重发")
            button.setAccessibilityIdentifier("island-gpt-edit-question")
            addSubview(button);editButton=button
        }
        editButton?.frame=NSRect(x:bubble.frame.minX-27,y:bubble.frame.minY,width:25,height:28)
        editButton?.isHidden=false
    }
    @objc private func editMessage(){editAction?()}
    func readingPosition(in table:NSTableView,near y:CGFloat)->(character:Int,y:CGFloat)? {
        guard !text.isHidden,let manager=text.layoutManager,let container=text.textContainer else{return nil}
        let local=text.convert(NSPoint(x:0,y:y),from:table).y-text.textContainerOrigin.y
        guard local>=0,local<text.bounds.height else{return nil}
        manager.ensureLayout(for:container)
        var glyph=manager.glyphIndex(for:NSPoint(x:0,y:local),in:container)
        guard glyph<manager.numberOfGlyphs else{return nil}
        var range=NSRange()
        let line=manager.lineFragmentRect(forGlyphAt:glyph,effectiveRange:&range)
        if line.minY<local,NSMaxRange(range)<manager.numberOfGlyphs {glyph=NSMaxRange(range)}
        let character=manager.characterIndexForGlyph(at:glyph)
        guard let top=lineTop(for:character,in:table) else{return nil}
        return (character,top)
    }
    func lineTop(for character:Int,in table:NSTableView)->CGFloat? {
        guard !text.isHidden,let manager=text.layoutManager,let container=text.textContainer,
              character<(text.string as NSString).length else{return nil}
        manager.ensureLayout(for:container)
        let glyph=manager.glyphIndexForCharacter(at:character)
        guard glyph<manager.numberOfGlyphs else{return nil}
        let line=manager.lineFragmentRect(forGlyphAt:glyph,effectiveRange:nil)
        return text.convert(NSPoint(x:0,y:line.minY+text.textContainerOrigin.y),to:table).y
    }
    func update(line:ChatLine,pending:PendingMessage?,layout:TranscriptMessageLayout,rowWidth:CGFloat,top:CGFloat,selection:TranscriptSelectionGroup,conversationID:String,index:Int,preview:@escaping(ImageAttachment)->Void,retry:@escaping(String)->Void,plainReplies:Bool=false){
        self.preview=preview;self.retry=retry;paths=line.imagePaths
        let user=line.role=="user",width=layout.contentWidth+MessageBubble.padding*2
        // Both providers use real message bubbles. Keep the GPT reading-position
        // behavior (plainReplies) independent of the visual bubble style.
        text.keepsScrollPositionOnResize = plainReplies
        bubble.frame=NSRect(x:12+(user ? rowWidth-width:0),y:top,width:width,height:layout.height)
        isUser=user;updateBubbleAppearance()
        if representedID != line.id || text.conversationID != conversationID {
            if text.selectedRange().length>0 {text.selectionGroup?.clear()}
            text.setSelectedRange(NSRange(location:0,length:0));representedID=line.id
        }
        if text.selectionGroup !== selection {text.selectionGroup?.clear();text.selectionGroup=selection}
        selection.register(text,conversationID:conversationID,index:index)
        let textLayout=SelectableMessageText.layout(layout.displayText,markdown:!user)
        text.apply(textLayout)
        text.isHidden=layout.displayText.isEmpty
        images?.removeFromSuperview();images=nil;status?.removeFromSuperview();status=nil
        var y=paths.isEmpty ? MessageBubble.padding:0
        var surfaceTop:CGFloat=0
        let surfaceWidth=layout.textContentWidth+MessageBubble.padding*2
        let surfaceX=user ? width-surfaceWidth:0
        if !paths.isEmpty {
            let scroll=NSScrollView(),document=NativeFlippedView()
            scroll.drawsBackground=false;scroll.contentView.drawsBackground=false;scroll.borderType = .noBorder
            scroll.hasVerticalScroller=false;scroll.hasHorizontalScroller=false;scroll.scrollerStyle = .overlay
            scroll.verticalScrollElasticity = .none;scroll.horizontalScrollElasticity = .allowed
            scroll.setAccessibilityIdentifier("island-message-images")
            var x:CGFloat=0,height:CGFloat=0
            for (index,path) in paths.enumerated(){
                let image=ImageAttachment.thumbnail(path)
                let size=MessageImageGeometry.thumbnailSize(image),button=NSButton()
                height=max(height,size.height)
                button.frame=NSRect(x:x,y:0,width:size.width,height:size.height)
                button.isBordered=false;button.focusRingType = .none;button.setButtonType(.momentaryChange)
                button.imageScaling = .scaleProportionallyUpOrDown
                if let image {button.image=image;button.imagePosition = .imageOnly}
                else {
                    // A symbol scaled like a real thumbnail fills the entire
                    // button and hides its status label. Keep the placeholder
                    // symbol at text-icon size so its explanation remains visible.
                    button.image=NSImage(systemSymbolName:"photo",accessibilityDescription:nil)?.withSymbolConfiguration(.init(pointSize:18,weight:.regular))
                    button.imageScaling = .scaleNone
                    button.title=ImageThumbnailStore.shared.isLoading(path) ? "正在加载图片":"图片暂不可用"
                    button.font = .systemFont(ofSize:10);button.contentTintColor=ChatAppearance.secondaryColor;button.imagePosition = .imageAbove
                }
                button.wantsLayer=true;button.layer?.cornerRadius=11;button.layer?.masksToBounds=true
                if image==nil {button.layer?.backgroundColor=ChatAppearance.resolved(ChatAppearance.assistantColor,in:effectiveAppearance)}
                button.target=self;button.action=#selector(openImage(_:));button.tag=index
                button.toolTip="点开查看图片";button.setAccessibilityLabel("查看图片 \(index+1)")
                document.addSubview(button);x += size.width+5
            }
            let mediaWidth=min(width,max(1,x-5))
            document.frame=NSRect(x:0,y:0,width:max(mediaWidth,x-5),height:height)
            scroll.documentView=document;scroll.frame=NSRect(x:user ? width-mediaWidth:0,y:y,width:mediaWidth,height:height)
            bubble.addSubview(scroll);images=scroll;y += height
            if !layout.displayText.isEmpty || pending != nil {surfaceTop=y+7;y=surfaceTop+MessageBubble.padding}
        }
        if !layout.displayText.isEmpty {
            let size=textLayout.size(width:layout.textContentWidth)
            text.frame=NSRect(x:surfaceX+MessageBubble.padding,y:y,width:layout.textContentWidth,height:size.height);y += size.height
        }
        let hasStatus=pending.map{$0.state == .queued || ($0.state == .local && $0.lastError != nil)} ?? false
        surface.isHidden=layout.displayText.isEmpty && !hasStatus
        surface.frame=NSRect(x:surfaceX,y:surfaceTop,width:surfaceWidth,height:max(0,layout.height-surfaceTop))
        if let pending=pending {
            let color=user ? NSColor.white.withAlphaComponent(0.85):ChatAppearance.secondaryColor
            let statusY=y+(y>MessageBubble.padding ? 7:0)
            if pending.state == .queued {
                let label=NSTextField(labelWithString:"排队中");label.font = .systemFont(ofSize:9);label.textColor=color
                label.frame=NSRect(x:surfaceX+MessageBubble.padding,y:statusY,width:layout.textContentWidth,height:11);bubble.addSubview(label);status=label
            } else if pending.state == .local,pending.lastError != nil {
                let button=NSButton(title:"发送失败 · 重试",target:self,action:#selector(retryMessage(_:)))
                button.isBordered=false;button.font = .systemFont(ofSize:9);button.contentTintColor=color;button.alignment = .left
                button.toolTip=pending.lastError;button.frame=NSRect(x:surfaceX+MessageBubble.padding,y:statusY,width:layout.textContentWidth,height:11)
                retryID=pending.id;bubble.addSubview(button);status=button
            }
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBubbleAppearance()
    }
    private func updateBubbleAppearance(){
        surface.layer?.backgroundColor=ChatAppearance.resolved(isUser ? ChatAppearance.userColor:ChatAppearance.assistantColor,in:effectiveAppearance)
        // Neutral surface itself distinguishes messages; avoid a visible outline.
        surface.layer?.borderWidth=0
    }
    @objc private func openImage(_ sender:NSButton){guard sender.superview === images?.documentView,paths.indices.contains(sender.tag) else{return};let path=paths[sender.tag];preview?(ImageAttachment(id:path,path:path,name:"图片 \(sender.tag+1)"))}
    @objc private func retryMessage(_ sender:NSButton){guard status === sender,!retryID.isEmpty else{return};retry?(retryID)}
}
private final class NativeFlippedView:NSView {override var isFlipped:Bool {true}}


