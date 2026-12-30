import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum IslandChatMode:Hashable { case gpt, codex }

// Each page is scoped to a ChatGPT registration, never to a Codex thread.
// A tab owns its local draft. Closing it releases only its temporary copies.
final class IslandGPTSession:ObservableObject,Identifiable {
    struct PendingSave {
        let owner:String
        let record:GPTRecord
        let photos:[Data]
        let checkpoint:GPTDraftReply
        var canSave=true
        var draft:String {checkpoint.draft}
    }
    var id:UUID {record.id}
    @Published var record:GPTRecord
    @Published var streaming=""
    @Published var pendingText=""
    // Partial answers stay paired with the images actually submitted, even
    // while their editable draft is being revised for the next request.
    private(set) var submittedImages=[ImageAttachment]()
    func setSubmitted(_ pictures:[ImageAttachment],retaining:[ImageAttachment]=[]) {
        let previous=submittedImages
        submittedImages=pictures
        releaseSubmitted(previous,retaining:retaining)
    }
    func releaseSubmitted(_ previous:[ImageAttachment],retaining:[ImageAttachment]=[]) {
        for image in previous where !images.contains(image) && !submittedImages.contains(image) && !retaining.contains(image) {
            discardFile(image)
        }
    }
    @Published var sending=false
    @Published var deliveryUncertain=false
    @Published var pendingSave:PendingSave?
    var unsaved:Bool {pendingSave != nil}
    var job:Task<Void,Never>?
    var checkpointBeforeSend:(()->Bool)?
    var checkpointReply:(()->Bool)?
    var transcriptSelection=TranscriptSelectionGroup()
    @Published private(set) var destination:GPTDestination
    var name:String {destination.projectID==nil ? "新聊天":destination.title}
    func updateManagedTitle(_ title:String) {
        guard case .managed(let id,let owner,let old)=destination,old != title else{return}
        destination = .managed(id:id,owner:owner,title:title)
    }
    func updateMirrorDestination(_ project:GPTDestination) {
        guard let id=destination.projectID,GPTDestination.isMirrorID(id),project.projectID==id,project != destination else{return}
        destination=project
    }
    @Published var draft="" {
        didSet {if draft.isEmpty {suppressTextReference=false}}
    }
    @Published var style:GPTWritingStyle
    @Published var projectContext=GPTProjectRequestContext() {
        didSet {if !projectContext.includeHistory {selectedHistoryImage=nil}}
    }
    @Published var dictating=false
    var preserveDictation:(()->Void)?

    var historyLimitNotice:String? {
        guard record.project==nil || projectContext.includeHistory else{return nil}
        let count=GPTChatRequest.historyWindow(record.turns).count
        guard count<record.turns.count else{return nil}
        // An explicitly referenced photo can still be sent independently of the text window.
        if count==0 {return "历史文字超出上限，下次不附旧消息。本机记录仍保留。"}
        return "历史文字超出上限，下次仅附最近 \(count) 轮文字。本机记录仍保留。"
    }
    @Published private var statusHint=""
    // Imports and reference changes can clear a transient error while the
    // fragment is still visible. Only a completed reply has a save checkpoint.
    var hint:String {
        get {
            guard !sending,!unsaved,!streaming.isEmpty else{return statusHint}
            return statusHint+"回复片段未保存，重启后不恢复。"
        }
        set {statusHint=newValue}
    }
    @Published private(set) var images:[ImageAttachment]=[]
    @Published private(set) var selectedHistoryImage:GPTImageReference?
    private var unavailableDraftImages=[String:GPTDraftImage]()
    private var suppressTextReference=false
    var imageReference:GPTImageReference? {
        guard projectContext.includeHistory else{return nil}
        return selectedHistoryImage ?? (suppressTextReference || !images.isEmpty ? nil:GPTImageReference.inDraft(draft))
    }
    var canSelectHistoryImage:Bool {projectContext.includeHistory && !sending && !unsaved && !dictating && !importing}
    @discardableResult
    func selectHistoryImage(_ reference:GPTImageReference)->Bool {
        guard canSelectHistoryImage,case .archived(let turn,let image)=reference,
              record.containsImage(image,in:turn) else{return false}
        selectedHistoryImage=reference;hint=""
        return true
    }
    func clearHistoryImage() {
        selectedHistoryImage=nil;suppressTextReference=true
    }
    func finishHistoryImage() {
        selectedHistoryImage=nil;suppressTextReference=false
    }
    @Published private(set) var importing=false
    private let folder=FileManager.default.temporaryDirectory
        .appendingPathComponent("island-local-draft-"+UUID().uuidString,isDirectory:true)
    var hasDraft:Bool {!draft.isEmpty || !images.isEmpty || selectedHistoryImage != nil || importing || dictating}
    var prepared:String {
        guard !draft.isEmpty || !images.isEmpty else{return ""}
        return style.prompt(draft)
    }

    init(destination:GPTDestination = .chat,existing:GPTRecord?=nil) {
        record=existing ?? GPTRecord(project:destination.projectID)
        self.destination=destination
        style = .plain
    }

    // Called before the tab is published, so a failed photo copy leaves the
    // original draft visible and no partially prepared tab can send.
    func prepareEditedQuestion(_ turn:GPTTurn,source:GPTRecord,archive:GPTHistory)throws {
        let replay=projectContext.includeHistory ? turn.replayedImage:nil
        guard turn.attachments.count+(replay==nil ? 0:1)<=10 else{throw PlanError("原提问图片超过 10 张，无法完整载入。")}
        do {
            if let replay {
                guard record.containsImage(replay.image,in:replay.turn) else{throw PlanError("原引用图片已不可用。")}
                let bytes=try archive.referencedPhoto(replay,record:source)
                _=try GPTChatRequest.imageData(bytes,label:"引用的历史图片")
            }
            images=try turn.attachments.enumerated().map { index,image in
                let bytes=try archive.referencedPhoto(GPTArchivedImage(turn:turn.id,image:image),record:source)
                return try ImageAttachment.store(data:bytes,name:"原提问图片 \(index+1)",root:folder,preserveOriginal:true)
            }
        } catch {throw PlanError("原提问图片无法完整载入。"+error.localizedDescription)}
        draft=turn.question
        // Reuse only the exact recorded reference. Removing it must not fall back to the old wording.
        suppressTextReference=true
        selectedHistoryImage=replay?.reference
        hint="已载入原提问，可编辑后发送。原对话和草稿已保留。"
    }

    func snapshotDraft(interrupting:Bool,finalImports:[GPTDraftImage]=[])->GPTDraftTab {
        var reference:GPTArchivedImage?
        if case .archived(let turn,let image)?=selectedHistoryImage {reference=GPTArchivedImage(turn:turn,image:image)}
        let reply=pendingSave?.checkpoint
        return GPTDraftTab(id:id,project:destination.projectID,hadHistory:reply.map{$0.precedingTurn != nil} ?? !record.turns.isEmpty,
            text:draft,style:style,
            images:images.compactMap {image in
                unavailableDraftImages[image.id] ?? UUID(uuidString:image.id).map{GPTDraftImage(id:$0,name:image.name,unavailable:false)}
            }+finalImports,reference:reference,suppressTextReference:suppressTextReference,
            interrupted:interrupting || sending || deliveryUncertain || unsaved,
            projectContext:destination.projectID==nil ? nil:projectContext,reply:reply)
    }

    func restoreDraft(_ tab:GPTDraftTab,archive:GPTHistory,historyMissing:Bool) {
        // Older checkpoints may have accepted a blank reply. Keep the
        // draft protected, even if that turn is also in local history.
        let reply=tab.reply.flatMap {PlanChat.hasBody($0.turn.answer) ? $0:nil}
        let committed=reply.map{record.turns.contains($0.turn)} ?? false
        let archivedDraftImages=Set(committed ? reply?.images ?? []:[])
        draft=committed && tab.text==reply?.draft ? "":tab.text
        style=tab.style
        if destination.projectID != nil {projectContext=tab.projectContext ?? GPTProjectRequestContext()}
        suppressTextReference=tab.suppressTextReference
        if !committed,projectContext.includeHistory,let reference=tab.reference {
            if record.containsImage(reference.image,in:reference.turn) {selectedHistoryImage=reference.reference}
            else {suppressTextReference=true;hint="原引用图片不可用，已恢复文字草稿。"}
        }
        images=tab.images.filter{!archivedDraftImages.contains($0.id)}.map {image in
            let id=image.id.uuidString
            var retry = !image.unavailable || image.retryOnRestore==true
            if retry {
                do {
                    let data=try archive.readDraftImage(image.id)
                    if let restored=try? ImageAttachment.store(data:data,name:image.name,root:folder,preserveOriginal:true,identifier:image.id) {
                        return restored
                    }
                } catch {
                    // A missing original stays unavailable. Other I/O errors can be temporary.
                    retry=(error as? POSIXError)?.code != .ENOENT
                }
            }
            unavailableDraftImages[id]=GPTDraftImage(id:image.id,name:image.name,unavailable:true,retryOnRestore:retry ? true:nil)
            return ImageAttachment(id:id,path:folder.appendingPathComponent(id).appendingPathComponent("unavailable.image").path,name:image.name)
        }
        deliveryUncertain=reply==nil && (tab.interrupted || tab.reply != nil)
        var notices=[String]()
        if !hint.isEmpty {notices.append(hint)}
        if let reply,!committed {
            restoreReply(reply,archive:archive,historyMissing:historyMissing)
            if pendingSave?.canSave==true {notices.append("已恢复待保存的回复。可重试保存。")}
            else {notices.append("已恢复回复，但原对话或图片无法核对。可复制回复。")}
        } else if historyMissing {notices.append("原对话不可用，草稿已在新标签恢复。")}
        if unavailableDraftImages.values.contains(where:{$0.retryOnRestore==true}) {
            notices.append("部分草稿图片暂时无法载入，重开后会重试。")
        } else if !unavailableDraftImages.isEmpty {notices.append("部分草稿图片不可用，请移除后重新添加。")}
        if deliveryUncertain {notices.append("重启前的发送状态未确认，请先查看本机历史。")}
        hint=notices.joined(separator:" ")
    }

    private func restoreReply(_ reply:GPTDraftReply,archive:GPTHistory,historyMissing:Bool) {
        var pictures=[ImageAttachment](),photos=[Data]()
        for (id,hash) in zip(reply.images,reply.photoHashes) {
            guard let data=try? archive.readDraftImage(id),GPTDraftReply.photoHash(data)==hash else{continue}
            let existing=images.first{$0.id==id.uuidString && unavailableDraftImages[$0.id]==nil}
            if let picture=existing ?? (try? ImageAttachment.store(data:data,name:"已发送图片",root:folder,
                                                                   preserveOriginal:true,identifier:id)) {
                pictures.append(picture);photos.append(data)
            }
        }
        let sameHistory = !historyMissing && record.turns.last?.id==reply.precedingTurn &&
            !record.turns.contains{$0.id==reply.turn.id}
        var updated=record
        if sameHistory {updated.turns.append(reply.turn);updated.updated=reply.updated}
        pendingSave=PendingSave(owner:archive.root.lastPathComponent,record:updated,photos:photos,checkpoint:reply,
                                canSave:sameHistory && photos.count==reply.images.count)
        submittedImages=pictures
        pendingText=reply.turn.question;streaming=reply.turn.answer
    }
    deinit {
        let url=folder
        DispatchQueue.global(qos:.utility).async {try? FileManager.default.removeItem(at:url)}
    }
    private var pendingDrop:UUID?
    private var waitingImports=[([URL],Data?)]()
    private var importingBitmap:Data?

    // At normal shutdown main-queue completion blocks may never run. Only use
    // bytes already in memory. Never wait for a provider or reopen an external URL.
    func terminationImports(paths:inout [UUID:String])->[GPTDraftImage] {
        guard importing else{return []}
        let batches=[importingBitmap]+waitingImports.map{$0.1}
        return batches.prefix(max(0,10-images.count)).map { bytes in
            let id=UUID()
            if let bytes,let image=try? ImageAttachment.store(data:bytes,name:"粘贴图片.png",root:folder,preserveOriginal:true,identifier:id) {
                paths[id]=image.path
                return GPTDraftImage(id:id,name:image.name,unavailable:false)
            }
            return GPTDraftImage(id:id,name:"未完成的图片导入",unavailable:true)
        }
    }

    private func finishImport() {
        importingBitmap=nil
        guard !waitingImports.isEmpty else {importing=false;return}
        let next=waitingImports.removeFirst()
        readBatch(next.0,bitmap:next.1)
    }
    func drop(_ providers:[NSItemProvider]) {
        guard !importing,!sending,!unsaved else{return}
        // Reserve the draft before the providers resolve, so Return cannot
        // send a text-only message while a Finder drop is still in flight.
        let ticket=UUID()
        pendingDrop=ticket;importing=true;hint=""
        DispatchQueue.main.asyncAfter(deadline:.now()+15){[weak self] in
            guard let self,self.pendingDrop==ticket else{return}
            self.pendingDrop=nil;self.finishImport()
            self.hint="读取拖入的图片超时，请重新拖入。"
        }
        let expectedCount=providers.count
        ImageAttachment.loadDroppedFiles(providers){[weak self] urls in
            guard let self,self.pendingDrop==ticket else{return}
            pendingDrop=nil
            if urls.isEmpty {hint="未能读取拖入的图片。";finishImport();return}
            guard urls.count==expectedCount else {
                hint="部分图片未能读取，这批图片未添加。请重新拖入。"
                finishImport();return
            }
            readBatch(urls,bitmap:nil)
        }
    }
    func paste(_ board:NSPasteboard)->Bool {
        let urls=ImageAttachment.fileURLs(board)
        if !urls.isEmpty {load(urls);return true}
        guard let data=ImageAttachment.bitmapData(board) else{return false}
        load([],bitmap:data)
        return true
    }
    func load(_ urls:[URL],bitmap:Data?=nil) {
        guard !sending,!unsaved else{return}
        if importing {
            guard (bitmap?.count ?? 0)<=LocalImageFile.maximumBytes else {
                hint=GPTImageImportIssue.tooManyBytes.localizedDescription;return
            }
            guard waitingImports.count<9 else{hint="待添加的图片过多，请分批粘贴。";return}
            waitingImports.append((Array(urls.prefix(11)),bitmap))
            return
        }
        importing=true;hint=""
        readBatch(urls,bitmap:bitmap)
    }
    private func readBatch(_ urls:[URL],bitmap:Data?) {
        let room=10-images.count
        guard room>0 else {
            hint="每份草稿最多 10 张图片。";waitingImports.removeAll();importing=false;return
        }
        importingBitmap=bitmap
        // Keep the originating tab alive until its worker returns, even if the
        // user closes it. A delayed import can never attach to the next tab.
        DispatchQueue.global(qos:.userInitiated).async { [self] in
            var added:[ImageAttachment]=[]
            var issues:[GPTImageImportIssue]=[]
            if let bitmap {
                do {added=[try ImageAttachment.store(data:bitmap,name:"粘贴图片.png",root:folder,preserveOriginal:true)]}
                catch {issues.append((error as? GPTImageImportIssue) ?? .couldNotSave)}
            } else {
                for url in urls.prefix(room) {
                    guard let data=LocalImageFile.data(url.path) else{
                        let size=(try? url.resourceValues(forKeys:[.fileSizeKey]))?.fileSize ?? 0
                        issues.append(size>LocalImageFile.maximumBytes ? .tooManyBytes:.unreadable)
                        continue
                    }
                    do {added.append(try ImageAttachment.store(data:data,name:url.lastPathComponent,root:folder,preserveOriginal:true))}
                    catch {issues.append((error as? GPTImageImportIssue) ?? .couldNotSave)}
                }
            }
            let result=added,failures=issues
            DispatchQueue.main.async { [self] in
                images.append(contentsOf:result)
                defer {finishImport()}
                if !failures.isEmpty {
                    var seen=Set<GPTImageImportIssue>()
                    let reasons=failures.filter{seen.insert($0).inserted}.map(\.rawValue).joined(separator:"、")
                    hint="未添加 \(failures.count) 张图片（"+reasons+"）。请重新添加。"
                }
                else if urls.count>room {hint="每份草稿最多 10 张图片，已添加前 \(room) 张。"}
            }
        }
    }
    func remove(_ image:ImageAttachment) {
        guard images.contains(image) else{return}
        images.removeAll{$0.id==image.id}
        unavailableDraftImages.removeValue(forKey:image.id)
        if !submittedImages.contains(image) {discardFile(image)}
        if streaming.isEmpty {hint=""}
    }
    private func discardFile(_ image:ImageAttachment) {
        let dir=folder.appendingPathComponent(image.id)
        DispatchQueue.global(qos:.utility).async {try? FileManager.default.removeItem(at:dir)}
    }
}

