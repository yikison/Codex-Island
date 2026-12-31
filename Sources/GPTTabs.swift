import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

struct GPTRuleEdit:Identifiable {
    let id=UUID()
    let owner:String
    let project:UUID?
    let preview:GPTDestination
}

struct GPTProjectFilesTarget:Identifiable {
    let id=UUID()
    let destination:GPTDestination
}

final class GPTTabs:ObservableObject {
    @Published private(set) var list=GPTTabList(IslandGPTSession()) {
        didSet {
            if let id=current.destination.projectID {lastConversation[id]=current.id}
            if current.id != oldValue.current.id {
                if !workspaceLoading {cancelNavigation()}
                if !explicitHistoryScope {scopeHistory(to:current.destination)}
            }
            workspaceChanged()
        }
    }
    private var lastConversation=[String:UUID]()
    @Published var showOpen=true
    @Published var history=[GPTRecord]()
    @Published private(set) var owner:String?
    @Published var sidebar=true
    @Published var showHistory=false
    @Published var showParked=false

    @Published private(set) var projects=[GPTDestination]()
    @Published private(set) var recoveryCandidates=[GPTMirrorRecoveryCandidate]()
    @Published private(set) var localProjects=[GPTLocalProject]()
    @Published private(set) var localProjectError=""
    @Published private(set) var historyProject:UUID?
    @Published private(set) var historyMirror:String?
    @Published var showArchivedProjects=false
    @Published var ruleEdit:GPTRuleEdit?
    @Published var filePanel:GPTProjectFilesTarget?
    @Published private(set) var parked=[IslandGPTSession]() {didSet {workspaceChanged()}}
    @Published private(set) var workspaceIssue=""
    @Published private(set) var workspaceLoading=false
    @Published private(set) var deferredHistoryID:UUID?
    @Published private(set) var deferredWorkspaceSave=false
    var canRetryWorkspaceSave:Bool {archive != nil && !workspaceLoading && !workspaceIssue.isEmpty}
    var workspaceRetryTitle:String {workspaceWritable ? "重试保存":"重试读取"}
    var hasDeferredWorkspaceSave:Bool {
        deferredWorkspaceSave || retainedWorkspaces.values.contains{!$0.writable || $0.hasPendingReply}
    }
    private struct RetainedWorkspace {
        let archive:GPTHistory
        let open:GPTTabList<IslandGPTSession>
        var parked:[IslandGPTSession]
        var inFlight:Set<ObjectIdentifier>
        var imports=[ObjectIdentifier:AnyCancellable]()
        let loadedPages:Set<ObjectIdentifier>
        let writable:Bool
        var hasPendingReply:Bool {(open.pages+parked).contains{$0.unsaved || $0.deliveryUncertain}}
    }
    // Keep unread edits and in-flight sessions attached to their original registration.
    private var retainedWorkspaces=[String:RetainedWorkspace]()
    private var restoringPages=Set<ObjectIdentifier>()
    private var unreadableWorkspaces=Set<String>()
    private static let unsentWorkspaceHint="本机草稿尚未恢复，未发送。请重试读取。"
    private var scan=UUID()
    private var mirrorRevision=UUID()
    private var archive:GPTHistory?
    private static let workspaceIO=DispatchQueue(label:"local.mac.codexisland.gpt-drafts",qos:.utility)
    private var workspaceEpoch=UUID()
    private var workspaceWritable=false
    private var workspaceWrite:DispatchWorkItem?
    private var draftChanges=[ObjectIdentifier:AnyCancellable]()
    private var termination:AnyCancellable?
    // Access on workspaceIO so a rebound registration sees the last outgoing write.
    private var failedWorkspaceWrites=[String:WorkspaceSnapshot]()

    private struct WorkspaceSnapshot {
        let archive:GPTHistory
        let state:GPTDraftWorkspace
        let paths:[UUID:String]
        // The sessions own the temporary image directories used by paths.
        let open:[IslandGPTSession]
        let parked:[IslandGPTSession]
    }

    init() {
        termination=NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification).sink { [weak self] _ in
            guard let self else{return}
            self.workspaceWrite?.cancel()
            for page in self.list.pages+self.parked where page.dictating {page.preserveDictation?()}
            if self.workspaceWritable,let archive=self.archive,archive.root.lastPathComponent==self.owner {
                self.saveWorkspaceInBackground(self.workspaceSnapshot(archive:archive,list:self.list,parked:self.parked,terminating:true))
            }
            for workspace in self.retainedWorkspaces.values where workspace.writable && !workspace.imports.isEmpty {
                self.saveWorkspaceInBackground(self.workspaceSnapshot(archive:workspace.archive,list:workspace.open,
                    parked:workspace.parked,terminating:true))
            }
            Self.workspaceIO.sync {}
        }
    }

    func bind(_ profile:PlanRegistration?) {
        let changing=owner != profile?.id
        if changing {
            workspaceWrite?.cancel();workspaceWrite=nil
            // onDisappear may run after the outgoing draft has already been captured.
            let pages=list.pages+parked
            for page in pages where page.dictating {page.preserveDictation?()}
            if workspaceWritable,let outgoing=workspaceSnapshot() {
                saveWorkspaceInBackground(outgoing)
            }
            if let owner,let archive {
                let importing=pages.filter(\.importing)
                let inFlight=Set(pages.filter(\.sending).map(ObjectIdentifier.init))
                let needsMerge = !workspaceWritable && (!restoringPages.isEmpty || pages.contains{$0.hasDraft || $0.unsaved || $0.deliveryUncertain})
                if !inFlight.isEmpty || !importing.isEmpty || needsMerge {
                    // All loaded tabs can be edited during recovery. Only senders may checkpoint a late reply.
                    let loaded=workspaceWritable ? Set(pages.map(ObjectIdentifier.init)):restoringPages
                    var retained=RetainedWorkspace(archive:archive,open:list,parked:parked,
                        inFlight:inFlight,loadedPages:loaded,writable:workspaceWritable)
                    // Observe the end of each whole batch. Imports never gain reply checkpoint rights.
                    for page in importing {
                        let key=ObjectIdentifier(page)
                        retained.imports[key]=page.$importing.dropFirst().first(where:{!$0}).sink { [weak self] _ in
                            guard let self,var workspace=self.retainedWorkspaces[owner],
                                  workspace.imports.removeValue(forKey:key) != nil else{return}
                            self.saveRetained(workspace,owner:owner)
                        }
                    }
                    retainedWorkspaces[owner]=retained
                }
            }
            // The list and parked observers must not rebind departing pages to the new epoch.
            archive=nil
            restoringPages=[]
            workspaceEpoch=UUID();workspaceWritable=false;workspaceLoading=profile != nil;deferredHistoryID=nil
            draftChanges.removeAll();workspaceIssue=""
            scan=UUID()
            if owner != nil {list=GPTTabList(IslandGPTSession())}
            projects=[];recoveryCandidates=[]
            lastConversation.removeAll();showOpen=true
            history=[];parked=[];localProjects=[];localProjectError="";historyProject=nil;historyMirror=nil;owner=profile?.id
            showHistory=false;showParked=false;showArchivedProjects=false;ruleEdit=nil;filePanel=nil
            cancelNavigation();historyReady=false;historyReadFailed=false
        }
        archive=profile.map{GPTHistory($0)}
        if changing,let archive {
            if let retained=retainedWorkspaces.removeValue(forKey:archive.root.lastPathComponent) {
                restoringPages=retained.loadedPages
                list=retained.open
                parked=retained.parked
            }
            workspaceChanged()
            restoreWorkspace(in:archive)
        }
        let ticket=UUID(),mirrorRevision=self.mirrorRevision
        scan=ticket
        DispatchQueue.global(qos:.utility).async {
            let registry=profile.map{GPTLocalProjects(history:GPTHistory($0))}
            let projects=registry?.importedProjects() ?? []
            let loaded=Result{try profile.map{try GPTHistory($0).list()} ?? []}
            let recovery=(try? loaded.get()).flatMap{registry?.recoveryCandidates(from:$0)} ?? []
            let local=Result{try registry?.list() ?? []}
            DispatchQueue.main.async { [weak self] in
                guard let self,self.scan==ticket,self.owner==profile?.id else{return}
                if self.mirrorRevision==mirrorRevision {
                    self.applyImportedProjects(projects)
                    self.recoveryCandidates=recovery
                } else if self.projects==projects {
                    self.recoveryCandidates=recovery
                }
                switch local {
                case .success(let entries):self.applyLocalProjects(entries);self.localProjectError=""
                case .failure:self.applyLocalProjects([]);self.localProjectError="本机项目读取失败。"
                }
                switch loaded {
                case .success(let records):
                    self.history=records
                    self.historyReadFailed=false
                case .failure:
                    self.historyReadFailed=true
                    self.current.hint="历史读取失败。"
                }
                self.historyReady=true
                self.resumeProject()
            }
        }
    }

    private func workspaceSnapshot(interrupting:UUID?=nil,omittingParked:UUID?=nil)->WorkspaceSnapshot? {
        guard let archive,owner==archive.root.lastPathComponent else{return nil}
        return workspaceSnapshot(archive:archive,list:list,parked:parked.filter{$0.id != omittingParked},interrupting:interrupting)
    }

    private func workspaceSnapshot(archive:GPTHistory,list:GPTTabList<IslandGPTSession>,parked:[IslandGPTSession],interrupting:UUID?=nil,
                                   terminating:Bool=false)->WorkspaceSnapshot {
        let open=list.pages
        var paths=[UUID:String]()
        func snapshot(_ page:IslandGPTSession)->GPTDraftTab {
            let imports=terminating ? page.terminationImports(paths:&paths):[]
            return page.snapshotDraft(interrupting:page.id==interrupting,finalImports:imports)
        }
        let state=GPTDraftWorkspace(owner:archive.root.lastPathComponent,active:list.current.id,
            tabs:open.map(snapshot),parked:parked.map(snapshot))
        for page in open+parked {
            for image in page.images+page.submittedImages where FileManager.default.fileExists(atPath:image.path) {
                if let id=UUID(uuidString:image.id) {paths[id]=image.path}
            }
        }
        return WorkspaceSnapshot(archive:archive,state:state,paths:paths,open:open,parked:parked)
    }

    private func retainedWorkspace(for page:IslandGPTSession,owner:String)->RetainedWorkspace? {
        guard self.owner != owner,let workspace=retainedWorkspaces[owner],
              workspace.inFlight.contains(ObjectIdentifier(page)) else{return nil}
        return workspace
    }

    private func persistWorkspace(_ snapshot:WorkspaceSnapshot,retainOnFailure:Bool=true)throws {
        defer {
            let deferred = !failedWorkspaceWrites.isEmpty
            DispatchQueue.main.async { [weak self] in self?.deferredWorkspaceSave=deferred }
        }
        do {
            try withExtendedLifetime(snapshot) {try snapshot.archive.saveDraftWorkspace(snapshot.state,paths:snapshot.paths)}
            failedWorkspaceWrites.removeValue(forKey:snapshot.state.owner)
        } catch {
            if retainOnFailure {failedWorkspaceWrites[snapshot.state.owner]=snapshot}
            throw error
        }
    }

    private func saveWorkspaceInBackground(_ snapshot:WorkspaceSnapshot,epoch:UUID?=nil) {
        Self.workspaceIO.async {
            let result=Result{try self.persistWorkspace(snapshot)}
            if let epoch {
                DispatchQueue.main.async { [weak self] in
                    guard let self,self.workspaceEpoch==epoch else{return}
                    self.workspaceIssue=(try? result.get()) == nil ? "本机草稿保存失败，当前草稿仍可用。":""
                }
            }
        }
    }

    private func workspaceChanged() {
        guard let owner,archive?.root.lastPathComponent==owner else{return}
        let pages=list.pages+parked,epoch=workspaceEpoch
        let ids=Set(pages.map{ObjectIdentifier($0)})
        draftChanges=draftChanges.filter{ids.contains($0.key)}
        for page in pages where draftChanges[ObjectIdentifier(page)]==nil {
            page.checkpointBeforeSend={ [weak self,weak page] in
                guard let self,let page,self.workspaceEpoch==epoch else{return false}
                if self.workspaceLoading {page.hint="正在恢复本机草稿，请稍候。";return false}
                guard self.workspaceWritable else{page.hint=Self.unsentWorkspaceHint;return false}
                return self.flushWorkspace(interrupting:page.id)
            }
            page.checkpointReply={ [weak self,weak page] in
                guard let self,let page else{return false}
                if self.workspaceEpoch==epoch,self.owner==owner {return self.flushWorkspace()}
                guard let retained=self.retainedWorkspace(for:page,owner:owner),retained.writable else{return false}
                let snapshot=self.workspaceSnapshot(archive:retained.archive,list:retained.open,parked:retained.parked)
                return (try? Self.workspaceIO.sync {try self.persistWorkspace(snapshot)}) != nil
            }
            // Only fields stored in snapshotDraft need a disk write. Streaming tokens are display-only.
            func change<T>(_ value:Published<T>.Publisher)->AnyPublisher<Void,Never> {
                value.dropFirst().map{_ in ()}.eraseToAnyPublisher()
            }
            draftChanges[ObjectIdentifier(page)]=Publishers.MergeMany([
                change(page.$record),change(page.$destination),change(page.$draft),change(page.$style),
                change(page.$images),change(page.$selectedHistoryImage),change(page.$projectContext),
                change(page.$sending),change(page.$deliveryUncertain),change(page.$pendingSave)
            ]).sink { [weak self] _ in
                DispatchQueue.main.async {if self?.workspaceEpoch==epoch {self?.scheduleWorkspace()}}
            }
        }
        scheduleWorkspace()
    }

    private func scheduleWorkspace() {
        guard workspaceWritable,workspaceWrite==nil else{return}
        let epoch=workspaceEpoch
        let work=DispatchWorkItem { [weak self] in
            guard let self,self.workspaceEpoch==epoch else{return}
            self.workspaceWrite=nil
            guard let snapshot=self.workspaceSnapshot() else{return}
            self.saveWorkspaceInBackground(snapshot,epoch:epoch)
        }
        workspaceWrite=work
        DispatchQueue.main.asyncAfter(deadline:.now()+0.25,execute:work)
    }

    @discardableResult func flushWorkspace(interrupting:UUID?=nil)->Bool {
        guard workspaceWritable,let snapshot=workspaceSnapshot(interrupting:interrupting) else{return false}
        workspaceWrite?.cancel();workspaceWrite=nil
        do {
            try Self.workspaceIO.sync {try persistWorkspace(snapshot)}
            workspaceIssue=""
            return true
        } catch {
            workspaceIssue="本机草稿保存失败，当前草稿仍可用。"
            if let interrupting,let page=list.pages.first(where:{$0.id==interrupting}) {
                page.hint="本机草稿未能保存，尚未发送。"
            }
            return false
        }
    }

    func retryWorkspaceSave() {
        guard canRetryWorkspaceSave,let archive,archive.root.lastPathComponent==owner else{return}
        if workspaceWritable {
            flushWorkspace()
        } else {
            workspaceLoading=true
            restoreWorkspace(in:archive)
        }
    }

    private func restoreWorkspace(in archive:GPTHistory) {
        let epoch=workspaceEpoch
        let registration=archive.root.lastPathComponent
        let needsExistingSnapshot=unreadableWorkspaces.contains(registration)
        // Compare the original IDs before a missing history can be assigned a fresh one.
        let liveScopes=Dictionary((list.pages+parked).map{($0.id,$0.destination)},uniquingKeysWith:{first,_ in first})
        let placeholder=list.pages.count==1 && current.destination.projectID==nil && !current.shouldParkOnClose && current.record.turns.isEmpty ? current.id:nil
        Self.workspaceIO.async {
            let result=Result {() throws -> (open:[IslandGPTSession],parked:[IslandGPTSession],selected:UUID,recovered:Bool)? in
                if let retained=self.failedWorkspaceWrites[archive.root.lastPathComponent] {
                    do {try self.persistWorkspace(retained)}
                    catch {return (retained.open,retained.parked,retained.state.active,true)}
                }
                guard let saved=try archive.loadDraftWorkspace() else {
                    if needsExistingSnapshot {throw PlanError("未找到需要恢复的本机标签草稿。")}
                    return nil
                }
                let registry=GPTLocalProjects(history:archive)
                let local=(try? registry.list()) ?? []
                let mirrors=registry.importedProjects()
                func restore(_ tab:GPTDraftTab)throws->IslandGPTSession {
                    let destination=tab.project.map { id -> GPTDestination in
                        if id.hasPrefix("local-"),let uuid=UUID(uuidString:String(id.dropFirst(6))) {
                            return .managed(id:uuid,owner:saved.owner,title:local.first{$0.id==uuid}?.name ?? "本机项目不可用")
                        }
                        return mirrors.first{$0.projectID==id} ?? .project(id,"项目不可用")
                    } ?? .chat
                    let record=try? archive.read(tab.id)
                    let missing=tab.hadHistory && record==nil
                    if let record,record.project != tab.project {
                        throw PlanError("本机标签与历史所属项目不一致。")
                    }
                    if let scope=liveScopes[tab.id],scope.projectID != tab.project || missing {
                        throw PlanError("无法核对当前标签的项目和历史。")
                    }
                    var fresh=GPTRecord(project:tab.project)
                    if !missing || tab.reply != nil {fresh.id=tab.id}
                    let page=IslandGPTSession(destination:destination,existing:record ?? fresh)
                    page.restoreDraft(tab,archive:archive,historyMissing:missing)
                    return page
                }
                let open=try saved.tabs.map(restore)
                let index=saved.tabs.firstIndex{$0.id==saved.active} ?? 0
                return (open,try saved.parked.map(restore),open[index].id,false)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self,self.workspaceEpoch==epoch else{return}
                switch result {
                case .success(let saved):
                    self.unreadableWorkspaces.remove(registration)
                    self.workspaceIssue=""
                    if let saved {
                        let active=self.current.id
                        let live=self.list.pages.filter{$0.id != placeholder || $0.shouldParkOnClose || self.restoringPages.contains(ObjectIdentifier($0))}
                        let liveIDs=Set(live.map(\.id))
                        // While reading, a live page may have moved between open and parked.
                        // Keep the loaded object even after a clear or a context-only edit.
                        let parkedIDs=Set(self.parked.map(\.id))
                        let pages=saved.open.compactMap { restored -> IslandGPTSession? in
                            guard !parkedIDs.contains(restored.id) else{return nil}
                            return live.first { page in
                                page.id==restored.id && page.destination.projectID==restored.destination.projectID &&
                                    (page.hasDraft || page.unsaved || page.deliveryUncertain || self.restoringPages.contains(ObjectIdentifier(page)))
                            } ?? restored
                        }
                            + live.filter{page in !saved.open.contains{$0.id==page.id}}
                        var list=GPTTabList(pages.first ?? self.current)
                        for page in pages.dropFirst() {list.append(page)}
                        list.select(liveIDs.contains(active) ? active:saved.selected)
                        self.list=list
                        let openIDs=Set(list.pages.map(\.id))
                        self.parked+=saved.parked.filter{!openIDs.contains($0.id) && !parkedIDs.contains($0.id)}
                        self.updateMirrorDestinations()
                        self.applyLocalProjects(self.localProjects)
                        if saved.recovered {self.workspaceIssue="已恢复本机草稿，保存仍失败。"}
                    }
                    self.restoringPages=[]
                    self.workspaceWritable=true
                    for page in self.list.pages+self.parked where page.hint==Self.unsentWorkspaceHint {page.hint=""}
                case .failure:
                    self.unreadableWorkspaces.insert(registration)
                    self.workspaceIssue="本机标签草稿读取失败。请重试读取，当前编辑仍在本机内存中。"
                }
                self.workspaceLoading=false
                if self.workspaceWritable {
                    self.resumeProject()
                    if let requested=self.deferredHistoryID {
                        let project=self.deferredHistoryProject
                        self.cancelNavigation()
                        if let item=self.history.first(where:{$0.id==requested && $0.project==project && $0.registration==self.owner}) {
                            self.reopen(item)
                        } else {self.current.hint="所选对话已不可用。"}
                    }
                    self.workspaceChanged()
                }
            }
        }
    }
    func reopen(_ item:GPTRecord) {
        guard let archive,item.registration==archive.root.lastPathComponent,
              history.contains(where:{$0.registration==owner && $0.id==item.id && $0.project==item.project}) else{return}
        cancelNavigation()
        if !workspaceWritable {
            // Opening from archived turns could replace an unrestored draft of the same ID.
            deferredHistoryProject=item.project
            deferredHistoryID=item.id
            return
        }
        // Reuse the live editor and pending reply before consulting the archive.
        if let page=list.pages.first(where:{$0.id==item.id}) ?? parked.first(where:{$0.id==item.id}) {
            guard page.destination.projectID==item.project,page.record.project==item.project else {
                current.hint="对话所属项目不一致。"
                return
            }
            if list.pages.contains(where:{$0===page}) {select(page.id)} else {restore(page)}
            return
        }
        guard let record=try? archive.read(item.id),record.project==item.project,record.registration==owner else {
            current.hint="历史读取失败。"
            return
        }
        let selected=record.project.map { id -> GPTDestination in
            if id.hasPrefix("local-"),let uuid=UUID(uuidString:String(id.dropFirst("local-".count))),let owner {
                if let project=localProjects.first(where:{$0.id==uuid}),let local=self.destination(for:project) {return local}
                return .managed(id:uuid,owner:owner,title:"本机项目不可用")
            }
            return projects.first{$0.projectID==id} ?? .project(id,"项目不可用")
        } ?? .chat
        guard selected.projectID==record.project else {current.hint="对话所属项目不一致。";return}
        list.append(IslandGPTSession(destination:selected,existing:record))
    }
    @MainActor func editQuestion(_ turnID:UUID,from page:IslandGPTSession,store:IslandStore)async throws {
        guard current===page,store.showingGPT,store.expanded else{return}
        guard let archive,let owner,archive.root.lastPathComponent==owner,
              page.record.registration==owner,!workspaceLoading else {
            throw PlanError("当前本机对话的归属无法核对，请重新打开对话。")
        }
        cancelNavigation()
        let navigation=navigationID
        let sourceID=page.id,destination=page.destination,context=page.projectContext
        if case .managed(_,let registration,_)=destination,registration != owner {
            throw PlanError("当前项目的账号归属无法核对。")
        }
        let branch=try await Task.detached(priority:.utility) {
            let source=try archive.read(sourceID)
            guard source.project==destination.projectID,
                  let index=source.turns.firstIndex(where:{$0.id==turnID}) else {
                throw PlanError("原提问已不可用，请重新打开对话。")
            }
            let turn=source.turns[index]
            var record=GPTRecord(project:source.project,turns:Array(source.turns.prefix(index)))
            if !record.turns.isEmpty {
                let title=source.title.split(whereSeparator:\.isWhitespace).joined(separator:" ")
                record.customTitle="重发 · "+String(title.prefix(54)).trimmingCharacters(in:.whitespaces)
            }
            let edited=IslandGPTSession(destination:destination,existing:record)
            edited.projectContext=context
            try edited.prepareEditedQuestion(turn,source:source,archive:archive)
            try archive.saveEditBranch(edited.record,from:source)
            if !record.turns.isEmpty {edited.record=try archive.read(record.id)}
            return edited
        }.value
        guard navigationID==navigation,self.owner==owner,current===page,store.showingGPT,store.expanded else {
            if !branch.record.turns.isEmpty {Task.detached(priority:.utility){try? archive.remove(branch.id)}}
            return
        }
        list.append(branch)
    }
    @MainActor func renameHistory(_ item:GPTRecord,to title:String,profile:PlanRegistration) async throws {
        guard let archive,owner==profile.id,item.registration==owner,history.contains(where:{$0.id==item.id}) else {
            throw PlanError("当前本机对话不可用。")
        }
        let renamed=try await Task.detached(priority:.utility){try archive.rename(item,to:title)}.value
        guard owner==profile.id else{return}
        if let index=history.firstIndex(where:{$0.id==renamed.id}) {history[index].customTitle=renamed.customTitle}
        for page in list.pages+parked where page.id==renamed.id {page.record.customTitle=renamed.customTitle}
        bind(profile)
    }
    var current:IslandGPTSession {list.current}
    func destination(for project:GPTLocalProject)->GPTDestination? {
        owner.map{.managed(id:project.id,owner:$0,title:project.name)}
    }
    func localProject(for destination:GPTDestination)->GPTLocalProject? {
        guard case .managed(let id,let registration,_)=destination,owner==registration else{return nil}
        return localProjects.first{$0.id==id}
    }
    private func applyLocalProjects(_ projects:[GPTLocalProject]) {
        localProjects=projects
        for page in list.pages+parked {
            if let project=localProject(for:page.destination) {page.updateManagedTitle(project.name)}
        }
    }
    private func updateMirrorDestinations() {
        for page in list.pages+parked {
            guard let id=page.destination.projectID,GPTDestination.isMirrorID(id) else{continue}
            page.updateMirrorDestination(projects.first{$0.projectID==id} ?? .project(id,"项目不可用"))
        }
    }
    private func applyImportedProjects(_ entries:[GPTDestination]) {
        projects=entries

        updateMirrorDestinations()
    }
    @MainActor func recoverMirror(_ id:String,profile:PlanRegistration)throws {
        guard owner==profile.id,ChatGPTPlan.shared.account?.id==profile.id,let archive else {
            throw PlanError("当前账号已变更，请重新操作。")
        }
        guard let candidate=recoveryCandidates.first(where:{$0.id==id}) else {
            throw PlanError("无法核对这个项目与当前账号的本机历史。")
        }
        let registry=GPTLocalProjects(history:archive)
        let project=try registry.recoverMirror(candidate.id,from:candidate.anchor)
        mirrorRevision=UUID()
        applyImportedProjects(registry.importedProjects())
        recoveryCandidates=registry.recoveryCandidates(from:history)
        openImportedProject(project)
    }
    private func scopeHistory(to destination:GPTDestination) {
        let project:UUID?,mirror:String?
        if case .managed(let id,let registration,_)=destination {
            project=registration==owner ? id:nil
            mirror=nil
        } else {
            project=nil
            mirror=destination.projectID
        }
        if historyProject != project {historyProject=project}
        if historyMirror != mirror {historyMirror=mirror}
    }

    func allHistory() {
        cancelNavigation()
        explicitHistoryScope=true
        scopeHistory(to:.chat)
    }

    func browseArchived(_ project:GPTLocalProject) {
        guard project.archived,let target=destination(for:project) else{return}
        cancelNavigation()
        explicitHistoryScope=true
        scopeHistory(to:target)
        showHistory=true
    }

    private var deferredHistoryProject:String?
    private var navigationID=UUID()
    private var explicitHistoryScope=false
    private func cancelNavigation() {
        navigationID=UUID()
        explicitHistoryScope=false
        if deferredHistoryID != nil {deferredHistoryID=nil}
        deferredHistoryProject=nil
        pendingProject=nil
    }

    private var pendingProject:(destination:GPTDestination,newChat:Bool)?
    private var historyReady=false
    private var historyReadFailed=false
    private func resumeProject() {
        guard workspaceWritable,!workspaceLoading,historyReady,let request=pendingProject else{return}
        pendingProject=nil
        enterProject(request.destination,newChat:request.newChat)
    }

    func openImportedProject(_ destination:GPTDestination) {
        guard projects.contains(destination) else{return}
        enterProject(destination)
    }

    func enterProject(_ destination:GPTDestination,newChat:Bool=false) {
        guard let owner,archive?.root.lastPathComponent==owner,let id=destination.projectID,
              projects.contains(destination) || localProject(for:destination)?.archived==false else{return}
        cancelNavigation()
        if !workspaceWritable || workspaceLoading || !historyReady {
            pendingProject=(destination,newChat)
            return
        }
        scopeHistory(to:destination)
        if !showHistory {showHistory=true}
        if !showOpen {showOpen=true}
        if !newChat,current.destination.projectID==id {return}
        let open=list.pages.filter{$0.destination.projectID==id}
        if newChat {
            // A context-only edit belongs to its original tab too.
            if let blank=open.first(where:{
                $0.record.turns.isEmpty && !$0.shouldParkOnClose && $0.pendingText.isEmpty &&
                $0.projectContext==GPTProjectRequestContext() && !restoringPages.contains(ObjectIdentifier($0))
            }) {
                select(blank.id)
            } else {add(destination)}
            return
        }
        let recent=lastConversation[id]
        if let page=open.first(where:{$0.id==recent}) {select(page.id)}
        else if let page=parked.first(where:{$0.id==recent && $0.destination.projectID==id}) {restore(page)}
        else if let item=history.first(where:{$0.registration==owner && $0.id==recent && $0.project==id}) {reopen(item)}
        else if let page=open.last {select(page.id)}
        else if let page=parked.first(where:{$0.destination.projectID==id}) {restore(page)}
        else if let item=history.first(where:{$0.registration==owner && $0.project==id}) {reopen(item)}
        else if historyReadFailed {current.hint="历史读取失败，请稍后重试。"}
        else {add(destination)}
    }
    private func updateProjects(_ profile:PlanRegistration,change:(GPTLocalProjects)throws->GPTLocalProject)throws {
        guard owner==profile.id else{throw PlanError("当前账号已变更，请重新操作。")}
        let project=try change(GPTLocalProjects(history:GPTHistory(profile)))
        var entries=localProjects
        if let index=entries.firstIndex(where:{$0.id==project.id}) {entries[index]=project}
        else {entries.append(project)}
        applyLocalProjects(entries)
        bind(profile)
    }
    func createProject(_ name:String,profile:PlanRegistration)throws {
        try updateProjects(profile){try $0.create(name:name)}
    }
    func renameProject(_ id:UUID,to name:String,profile:PlanRegistration)throws {
        try updateProjects(profile){try $0.rename(id,to:name)}
    }
    func editRules(for project:GPTLocalProject?=nil) {
        guard let owner,ruleEdit==nil,filePanel==nil else{return}
        let preview=project.flatMap{destination(for:$0)} ?? current.destination
        ruleEdit=GPTRuleEdit(owner:owner,project:project?.id,preview:preview)
    }
    func openProjectFiles(_ project:GPTLocalProject) {
        guard filePanel==nil,ruleEdit==nil,let destination=destination(for:project),
              localProject(for:destination) != nil else{return}
        filePanel=GPTProjectFilesTarget(destination:destination)
    }
    func saveRules(_ text:String,edit:GPTRuleEdit,profile:PlanRegistration)throws {
        guard ruleEdit?.id==edit.id,owner==profile.id,edit.owner==profile.id else {
            throw PlanError("当前账号已变更，请重新操作。")
        }
        if let project=edit.project {
            try updateProjects(profile){try $0.saveRules(text,for:project)}
        } else {
            try GPTLocalProjects(history:GPTHistory(profile)).savePreferences(text)
        }
    }
    func archiveProject(_ id:UUID,profile:PlanRegistration)throws {
        guard !(list.pages+parked).contains(where:{localProject(for:$0.destination)?.id==id && $0.sending}) else {
            throw PlanError("请等项目中的回复结束后再归档。")
        }
        try updateProjects(profile){try $0.archive(id)}
        showArchivedProjects=true
    }
    func add(_ destination:GPTDestination = .chat) {
        switch destination {
        case .managed:guard localProject(for:destination)?.archived == false else{return}
        case .project:guard projects.contains(destination) else{return}
        case .chat:break
        }
        cancelNavigation()
        list.append(IslandGPTSession(destination:destination))
    }
    func select(_ id:UUID) {
        guard let page=list.pages.first(where:{$0.id==id}),page.record.project==page.destination.projectID else{return}
        cancelNavigation()
        if current===page {scopeHistory(to:page.destination)}
        else {list.select(id)}
    }
    func step(_ delta:Int) {cancelNavigation();list.step(delta)}
    func restore(_ page:IslandGPTSession) {
        guard let index=parked.firstIndex(where:{$0===page}),page.record.project==page.destination.projectID,
              !list.pages.contains(where:{$0.id==page.id}) else{return}
        cancelNavigation()
        parked.remove(at:index)
        list.append(page)
    }
    private func saveRetained(_ workspace:RetainedWorkspace,owner:String) {
        guard workspace.writable else{retainedWorkspaces[owner]=workspace;return}
        saveWorkspaceInBackground(workspaceSnapshot(archive:workspace.archive,list:workspace.open,parked:workspace.parked))
        if workspace.inFlight.isEmpty && workspace.imports.isEmpty && !workspace.hasPendingReply {
            retainedWorkspaces.removeValue(forKey:owner)
        } else {retainedWorkspaces[owner]=workspace}
    }

    func finished(_ page:IslandGPTSession,profile:PlanRegistration?) {
        let settled = !page.hasDraft && !page.unsaved && !page.deliveryUncertain && page.streaming.isEmpty
        if profile?.id != owner {
            guard let owner=profile?.id,var retained=retainedWorkspace(for:page,owner:owner) else{return}
            // An unread workspace must be merged on return before any disk write.
            guard retained.writable else{return}
            if settled {retained.parked.removeAll{$0===page}}
            retained.inFlight.remove(ObjectIdentifier(page))
            saveRetained(retained,owner:owner)
            return
        }
        // Keep the cleared object until it has displaced the stale interrupted draft.
        if settled && workspaceWritable {parked.removeAll{$0===page}}
        else {objectWillChange.send()}
        bind(profile)
    }
    func inUse(_ id:UUID)->Bool {list.pages.contains{$0.id==id} || parked.contains{$0.id==id}}

    func canDiscardParked(_ page:IslandGPTSession,owner:String?,sending:Set<UUID>)->Bool {
        owner != nil && owner==self.owner && workspaceWritable && !workspaceLoading &&
            parked.contains{$0===page} && (page.deliveryUncertain || page.unsaved) &&
            !page.sending && !page.importing && !page.dictating && !sending.contains(page.id)
    }

    @MainActor func discardParked(_ page:IslandGPTSession,owner:String?,sending:Set<UUID>)throws {
        guard canDiscardParked(page,owner:owner,sending:sending),let snapshot=workspaceSnapshot(omittingParked:page.id) else {
            throw PlanError("暂存标签当前不可放弃。")
        }
        workspaceWrite?.cancel();workspaceWrite=nil
        do {
            // Commit the removal before releasing the page and its temporary images.
            try Self.workspaceIO.sync {try persistWorkspace(snapshot,retainOnFailure:false)}
        } catch {
            scheduleWorkspace()
            throw PlanError("暂存清理失败，原内容已保留。")
        }
        workspaceIssue=""
        parked.removeAll{$0===page}
    }

    func canDeleteHistory(_ record:GPTRecord,owner:String?,sending:Set<UUID>)->Bool {
        // An unreadable workspace can hide a parked reply that still needs this history.
        workspaceWritable && owner != nil && owner==self.owner && record.registration==owner && !workspaceLoading &&
            history.contains{$0.id==record.id && $0.project==record.project} &&
            !inUse(record.id) && !sending.contains(record.id)
    }

    @MainActor func deleteHistory(_ record:GPTRecord,profile:PlanRegistration,sending:Set<UUID>)throws {
        guard canDeleteHistory(record,owner:profile.id,sending:sending),let archive else {
            throw PlanError("本机对话当前不可删除。")
        }
        try archive.remove(record.id)
        history.removeAll{$0.id==record.id}
        bind(profile)
    }

    @discardableResult func close(_ page:IslandGPTSession)->Bool {
        guard list.pages.contains(where:{$0===page}) else{return false}
        if current===page {cancelNavigation()}
        if page.shouldParkOnClose ||
            restoringPages.contains(ObjectIdentifier(page)) {parked.insert(page,at:0)}
        let last=list.pages.count==1
        if last {add()}
        list.remove(page.id)
        return last
    }
}

struct IslandGPTPane:View {
    @ObservedObject var tabs:GPTTabs
    let store:IslandStore
    let expanded:Bool
    let choosingModel:Bool
    let displaySleeping:Bool
    @ObservedObject private var plan=ChatGPTPlan.shared
    let collapse:()->Void
    var chooseProjectFiles:GPTProjectFilePicker?
    @State private var deleting:GPTRecord?
    @State private var discarding:IslandGPTSession?
    var body:some View {
        GeometryReader { area in
            HStack(spacing:0) {
                if tabs.sidebar {
                    sidebar(narrow:area.size.width<640).frame(width:area.size.width<640 ? 144:196)
                    ChatAppearance.separator.frame(width:1)
                }
                detail.disabled(tabs.ruleEdit != nil || tabs.filePanel != nil || tabs.workspaceLoading)
                    .accessibilityHidden(tabs.ruleEdit != nil || tabs.filePanel != nil)
                    .overlay {
                        if let edit=tabs.ruleEdit,let account=plan.account,account.id==edit.owner {
                            GPTRuleEditor(tabs:tabs,edit:edit,account:account).id(edit.id)
                        } else if let panel=tabs.filePanel,let account=plan.account,account.id==tabs.owner {
                            GPTProjectFilesPane(tabs:tabs,target:panel,account:account,chooseFiles:chooseProjectFiles).id(panel.id)
                        }
                    }
            }
        }.onAppear {plan.restore();tabs.bind(plan.account)}
        .islandChange(of:plan.account?.id){_,_ in tabs.bind(plan.account);deleting=nil;discarding=nil}
        .alert("删除这条本机对话和附图？",isPresented:Binding(get:{deleting != nil},set:{if !$0 {deleting=nil}}),presenting:deleting){record in
            Button("取消",role:.cancel){}
            Button("删除",role:.destructive){
                guard let profile=plan.account else{return}
                do {try tabs.deleteHistory(record,profile:profile,sending:plan.sending)}
                catch {plan.report("本机对话删除失败。")}
            }
        } message:{record in Text(record.title)}
        .alert("放弃这条暂存对话？",isPresented:Binding(get:{discarding != nil},set:{if !$0 {discarding=nil}}),presenting:discarding){page in
            Button("取消",role:.cancel){}
            Button("放弃暂存",role:.destructive){
                do {try tabs.discardParked(page,owner:plan.account?.id,sending:plan.sending)}
                catch {plan.report(PlanError.describe(error))}
            }
        } message:{_ in Text("将清除当前标签的草稿、图片和未归档回复。已归档的本机记录仍可在历史中查看或删除。")}
    }

    private func sidebar(narrow:Bool)->some View {
        VStack(alignment:.leading,spacing:6) {
            Button {tabs.add()} label:{
                HStack(spacing:8) {
                    Image(systemName:"square.and.pencil").foregroundStyle(Color.accentColor).frame(width:16)
                    Text("新聊天").font(.system(size:13,weight:.medium))
                    Spacer(minLength:0)
                    if !narrow {Text("⌘T").foregroundStyle(ChatAppearance.secondaryInk).font(.system(size:11))}
                }
                    .padding(.horizontal,8).frame(maxWidth:.infinity,minHeight:32,alignment:.leading)

            }.buttonStyle(IslandHoverStyle())
                .help("新建普通对话（⌘T）")
            if let owner=tabs.owner,plan.account?.id==owner {
                Button {tabs.editRules()} label:{
                    HStack(spacing:8) {
                        Image(systemName:"slider.horizontal.3").foregroundStyle(ChatAppearance.secondaryInk).frame(width:16)
                        Text("全局偏好")
                        Spacer(minLength:0)
                    }.padding(.horizontal,8).frame(maxWidth:.infinity,minHeight:30,alignment:.leading)
                        .contentShape(Rectangle())
                }.accessibilityIdentifier("island-gpt-preferences")
                    .disabled(tabs.ruleEdit != nil || tabs.filePanel != nil)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    GPTSidebarList(tabs:tabs,narrow:narrow,deleting:$deleting,collapse:collapse,requestDiscard:{discarding=$0})
                }.islandChange(of:tabs.current.id,initial:true){_,id in proxy.scrollTo(id)}
            }
        }.font(.system(size:12)).lineLimit(1).buttonStyle(IslandHoverStyle()).padding(.horizontal,8).padding(.vertical,10)
            .background(ChatAppearance.sidebar)
    }
    private var detail:some View {
        VStack(spacing:0) {
            if !tabs.sidebar {
            HStack(spacing:6) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal,showsIndicators:false) {
                        HStack(spacing:4) {
                            ForEach(tabs.list.pages) {page in
                                GPTTabButton(page:page,selected:tabs.current.id==page.id,vertical:false,
                                    select:{tabs.select(page.id)},close:{if tabs.close(page) {collapse()}}).id(page.id)
                            }
                        }
                    }.islandChange(of:tabs.current.id,initial:true){_,id in
                        proxy.scrollTo(id,anchor:.center)
                    }
                }
                Button {tabs.add()} label:{Image(systemName:"plus").font(.system(size:13)).frame(width:28,height:28)}.buttonStyle(IslandHoverStyle())
                    .help("新聊天（⌘T）").accessibilityLabel("新聊天")
            }.buttonStyle(.plain).font(.system(size:11,weight:.medium)).lineLimit(1)
                .frame(height:38).padding(.horizontal,9)
            }
            if !plan.notice.isEmpty && (plan.account==nil || plan.model != nil || plan.recovery==nil) {
                HStack {
                    Text(plan.notice).font(.system(size:11)).foregroundStyle(ChatAppearance.secondaryInk)
                    if plan.recovery == .retry,plan.model != nil {
                        Button("重试"){plan.recover()}.controlSize(.small).disabled(plan.locked)
                    }
                }
                    .padding(.horizontal,10).padding(.top,5).textSelection(.enabled)
            }
            if tabs.workspaceLoading || !tabs.workspaceIssue.isEmpty || tabs.hasDeferredWorkspaceSave {
                HStack {
                    Text(tabs.workspaceLoading ? (tabs.deferredHistoryID==nil ? "正在恢复本机标签草稿…":"正在恢复草稿，完成后打开所选对话。"):
                         tabs.workspaceIssue.isEmpty ?
                         "有本机草稿尚未保存。切回原账号可恢复。":tabs.workspaceIssue)
                        .font(.system(size:11)).foregroundStyle(ChatAppearance.secondaryInk)
                    if tabs.canRetryWorkspaceSave {Button(tabs.workspaceRetryTitle){tabs.retryWorkspaceSave()}.controlSize(.small)}
                }.frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,10).padding(.top,5)
            }
            GPTNativePage(page:tabs.current,store:store,tabs:tabs,expanded:expanded,
                          choosingModel:choosingModel,displaySleeping:displaySleeping).id(tabs.current.id)
        }
    }
}

struct GPTSidebarList:View {
    @ObservedObject var tabs:GPTTabs
    @ObservedObject private var plan=ChatGPTPlan.shared
    let narrow:Bool
    @Binding var deleting:GPTRecord?
    let collapse:()->Void
    var requestDiscard:((IslandGPTSession)->Void)?
    private enum ProjectEdit {case create,rename(UUID),recover}
    @State private var edit:ProjectEdit?
    @State private var projectName=""
    @State private var recoveryID:String?
    @State private var projectMessage=""
    @State private var actions:UUID?
    @State private var titleEdit:UUID?
    @FocusState private var nameFocused:Bool
    init(tabs:GPTTabs,narrow:Bool,deleting:Binding<GPTRecord?>,collapse:@escaping()->Void,
         requestDiscard:((IslandGPTSession)->Void)?=nil) {
        self.tabs=tabs;self.narrow=narrow;_deleting=deleting;self.collapse=collapse;self.requestDiscard=requestDiscard
    }
    private var profile:PlanRegistration? {
        guard let account=plan.account,account.id==tabs.owner else{return nil}
        return account
    }
    var body:some View {
        VStack(alignment:.leading,spacing:2) {
            projectSection
            if !tabs.list.pages.isEmpty {
                disclosure("打开的对话",expanded:$tabs.showOpen,identifier:"island-gpt-open")
                ForEach(tabs.list.pages.filter{tabs.showOpen || $0.id==tabs.current.id}) {page in
                    GPTTabButton(page:page,selected:tabs.current.id==page.id,vertical:true,
                        select:{tabs.select(page.id)},close:{if tabs.close(page) {collapse()}}).id(page.id)
                }
            }
            if !tabs.parked.isEmpty {
                disclosure("暂存 · "+String(tabs.parked.count),expanded:$tabs.showParked,identifier:"island-gpt-parked")
                if tabs.showParked {
                    ForEach(tabs.parked) { page in
                        HStack(spacing:2) {
                            GPTParkedButton(page:page){tabs.restore(page)}
                                .accessibilityIdentifier("island-gpt-parked-row-"+page.id.uuidString)
                            if let requestDiscard,page.deliveryUncertain || page.unsaved {
                                Button {requestDiscard(page)} label:{
                                    Image(systemName:"xmark.circle").frame(width:26,height:30)
                                }.accessibilityLabel("放弃暂存").help("放弃暂存的草稿和未归档回复")
                                    .accessibilityIdentifier("island-gpt-parked-discard-"+page.id.uuidString)
                                    .disabled(!tabs.canDiscardParked(page,owner:profile?.id,sending:plan.sending))
                            }
                        }.id("parked-"+page.id.uuidString)
                    }
                }
            }
            disclosure("历史",expanded:$tabs.showHistory,identifier:"island-gpt-history")
            if tabs.showHistory {
                let filter=tabs.localProjects.first{$0.id==tabs.historyProject}
                let mirror=tabs.projects.first{$0.projectID==tabs.historyMirror}
                let projectID=tabs.historyProject.map{"local-"+$0.uuidString.lowercased()} ?? tabs.historyMirror
                if projectID != nil {
                    let name=mirror?.title ?? filter?.name ?? "项目不可用"
                    HStack(spacing:4) {
                        Text(name).lineLimit(1).truncationMode(.middle).help(name)
                        Spacer(minLength:0)
                        Button("全部"){tabs.allHistory()}.fixedSize().foregroundStyle(Color.accentColor)
                            .accessibilityLabel("查看全部历史")
                    }.foregroundStyle(ChatAppearance.secondaryInk)
                }
                let records=tabs.history.filter{$0.registration==tabs.owner && (projectID==nil || $0.project==projectID)}
                if records.isEmpty {
                    Text("暂无对话").foregroundStyle(ChatAppearance.secondaryInk).padding(.horizontal,8)
                }
                LazyVStack(alignment:.leading,spacing:2) {
                    ForEach(records) {record in historyRow(record)}
                }

            }
        }.islandChange(of:tabs.owner){_,_ in edit=nil;actions=nil;titleEdit=nil;projectName="";recoveryID=nil;projectMessage=""}
    }

    @ViewBuilder private func historyRow(_ record:GPTRecord)->some View {
        let selected=tabs.current.id==record.id
        HStack(spacing:2) {
            row(record.title,record.project==nil ? "bubble.left":"folder",selected){tabs.reopen(record)}
                .id("history-"+record.id.uuidString).help(record.title)
                .accessibilityIdentifier("island-gpt-history-row-"+record.id.uuidString)
            if selected {
                Button{titleEdit=record.id} label:{Image(systemName:"pencil").frame(width:24,height:30)}
                    .help("重命名对话").accessibilityLabel("重命名对话")
                    .accessibilityIdentifier("island-gpt-history-rename")
            }
        }.contextMenu {
            Button("查看对话"){tabs.reopen(record)}
            Button("重命名对话"){titleEdit=record.id}
            if let requestDiscard,let page=tabs.parked.first(where:{$0.id==record.id}),page.deliveryUncertain || page.unsaved {
                Button("放弃暂存…",role:.destructive){requestDiscard(page)}
                    .disabled(!tabs.canDiscardParked(page,owner:profile?.id,sending:plan.sending))
            }
            Button("删除本机记录",role:.destructive){deleting=record}
                .disabled(!tabs.canDeleteHistory(record,owner:profile?.id,sending:plan.sending))
        }
        if titleEdit==record.id,let profile {
            GPTHistoryTitleEditor(title:record.title,save:{try await tabs.renameHistory(record,to:$0,profile:profile)},
                                  close:{if tabs.owner==profile.id,titleEdit==record.id {titleEdit=nil}}).id(record.id)
        }
    }
    @ViewBuilder private var projectSection:some View {
        if !tabs.projects.isEmpty || profile != nil {
            HStack {
                section("项目")
                Spacer(minLength:0)
                if profile != nil {
                    Button {beginEdit(.create,name:"")} label:{
                        Image(systemName:"plus").frame(width:26,height:26)
                    }.help("新建本机项目").accessibilityLabel("新建本机项目")
                        .accessibilityIdentifier("island-gpt-project-create").padding(.top,6)
                }
            }
            ForEach(tabs.projects,id:\.projectID) { destination in
                row(destination.title,"folder",
                    tabs.current.destination.projectID==destination.projectID){if profile != nil {tabs.openImportedProject(destination)}}
                    .help(destination.title+" · 打开本机项目和历史")
                    .contextMenu {Button("新建项目对话"){tabs.enterProject(destination,newChat:true)}}
                    .disabled(profile==nil || tabs.workspaceLoading)
                    .accessibilityIdentifier("island-gpt-mirror-open")
                if tabs.current.destination.projectID==destination.projectID {newProjectChat(destination)}
            }
            if profile != nil,!tabs.recoveryCandidates.isEmpty {
                row("恢复本机项目","arrow.clockwise",false){beginEdit(.recover,name:"")}
                    .accessibilityIdentifier("island-gpt-mirror-recover")
            }
            ForEach(tabs.localProjects.filter{!$0.archived}) {project in
                if let destination=tabs.destination(for:project) {
                    HStack(spacing:0) {
                        row(project.name,"folder",tabs.current.destination.projectID==destination.projectID){tabs.enterProject(destination)}
                            .disabled(profile==nil || tabs.workspaceLoading)
                            .help(project.name).accessibilityIdentifier("island-gpt-project-open-"+project.id.uuidString)
                        Button {actions=actions==project.id ? nil:project.id;edit=nil;projectMessage=""} label:{
                            Image(systemName:"ellipsis").frame(width:26,height:28)
                        }.accessibilityLabel("管理"+project.name).accessibilityIdentifier("island-gpt-project-actions-"+project.id.uuidString)
                    }
                    if tabs.current.destination.projectID==destination.projectID {newProjectChat(destination)}
                    if actions==project.id {
                        HStack(spacing:6) {
                            Button("改名"){beginEdit(.rename(project.id),name:project.name)}
                                .accessibilityIdentifier("island-gpt-project-rename")
                            Button("指令"){tabs.editRules(for:project)}
                                .accessibilityLabel("编辑项目指令")
                                .accessibilityIdentifier("island-gpt-project-rules")
                                .disabled(tabs.ruleEdit != nil || tabs.filePanel != nil)
                            Button("文件"){tabs.openProjectFiles(project)}
                                .accessibilityLabel("查看项目文件")
                                .accessibilityIdentifier("island-gpt-project-files-"+project.id.uuidString)
                                .disabled(tabs.ruleEdit != nil || tabs.filePanel != nil)
                            Button("归档"){archive(project)}
                                .accessibilityIdentifier("island-gpt-project-archive")
                        }.padding(.leading,8)
                    }
                }
            }
            if let edit {
                if case .recover=edit {mirrorRecovery}
                else {
                    VStack(alignment:.leading,spacing:4) {
                        TextField("项目名称",text:$projectName).textFieldStyle(.roundedBorder).focused($nameFocused)
                            .accessibilityIdentifier("island-gpt-project-name").onSubmit{save(edit)}
                        HStack(spacing:6) {
                            Button("保存"){save(edit)}
                                .accessibilityIdentifier("island-gpt-project-save")
                                .disabled(projectName.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                            Button("取消"){self.edit=nil;projectMessage=""}
                        }
                    }.padding(.horizontal,4)
                }
            }
            let archived=tabs.localProjects.filter(\.archived)
            if !archived.isEmpty {
                disclosure("已归档项目",expanded:$tabs.showArchivedProjects,identifier:"island-gpt-project-archived")
                if tabs.showArchivedProjects {
                    ForEach(archived) {project in
                        HStack(spacing:0) {
                            row(project.name,"archivebox",tabs.historyProject==project.id) {
                                tabs.browseArchived(project)
                            }.help("查看 \(project.name) 的历史")
                                .accessibilityIdentifier("island-gpt-project-history-"+project.id.uuidString)
                            Button {tabs.openProjectFiles(project)} label:{
                                Image(systemName:"doc").frame(width:24,height:28)
                            }.help("查看归档项目文件").accessibilityLabel("查看 \(project.name) 的文件")
                                .accessibilityIdentifier("island-gpt-project-files-"+project.id.uuidString)
                                .disabled(tabs.ruleEdit != nil || tabs.filePanel != nil)
                        }
                    }
                }
            }
            let status=projectMessage.isEmpty ? tabs.localProjectError:projectMessage
            if !status.isEmpty {
                Text(status).font(.system(size:11)).foregroundStyle(ChatAppearance.secondaryInk).lineLimit(3)
            }
        }
    }
    private func newProjectChat(_ destination:GPTDestination)->some View {
        VStack(alignment:.leading,spacing:1) {
            row("新对话","square.and.pencil",false){tabs.enterProject(destination,newChat:true)}
                .disabled(profile==nil || tabs.workspaceLoading)
                .accessibilityLabel("在"+destination.title+"中新建对话")
                .accessibilityIdentifier("island-gpt-project-new-chat")

        }.padding(.leading,narrow ? 5:10)
            .overlay(alignment:.leading){ChatAppearance.separator.frame(width:1).padding(.vertical,4)}
            .padding(.leading,narrow ? 5:9)
    }
    private var recoveryCandidate:GPTMirrorRecoveryCandidate? {
        if tabs.recoveryCandidates.count==1 {return tabs.recoveryCandidates.first}
        return tabs.recoveryCandidates.first{$0.id==recoveryID}
    }
    private var mirrorRecovery:some View {
        VStack(alignment:.leading,spacing:4) {
            if tabs.recoveryCandidates.count>1 {
                Picker("选择项目",selection:$recoveryID) {
                    Text("选择项目").tag(nil as String?)
                    ForEach(tabs.recoveryCandidates) {candidate in
                        Text(candidate.title+" · "+String(candidate.historyCount)+" 条对话").tag(Optional(candidate.id))
                    }
                }.labelsHidden().accessibilityLabel("选择要恢复的项目")
            } else if let candidate=recoveryCandidate {
                Text(candidate.title).fontWeight(.medium).lineLimit(2).fixedSize(horizontal:false,vertical:true)
                Text("关联 \(candidate.historyCount) 条本机对话").foregroundStyle(ChatAppearance.secondaryInk)
                    .accessibilityIdentifier("island-gpt-mirror-recovery-count")
            }
            Text("确认项目属于当前 GPT 账号后恢复。")
                .font(.system(size:11)).lineLimit(nil).fixedSize(horizontal:false,vertical:true)
            HStack(spacing:6) {
                Button("确认恢复"){save(.recover)}.disabled(recoveryCandidate==nil)
                    .accessibilityIdentifier("island-gpt-mirror-confirm")
                Button("取消"){edit=nil;projectMessage=""}
            }
        }.padding(.horizontal,4)
    }
    private func beginEdit(_ edit:ProjectEdit,name:String) {
        self.edit=edit;projectName=name;projectMessage="";recoveryID=nil
        if case .recover=edit {return}
        nameFocused=true
    }
    @MainActor private func save(_ edit:ProjectEdit) {
        guard let profile else{return}
        do {
            switch edit {
            case .create:try tabs.createProject(projectName,profile:profile)
            case .rename(let id):try tabs.renameProject(id,to:projectName,profile:profile)
            case .recover:
                guard let candidate=recoveryCandidate else{return}
                try tabs.recoverMirror(candidate.id,profile:profile)
            }
            self.edit=nil;actions=nil;projectMessage=""
        } catch {projectMessage=(error as? PlanError)?.message ?? "本机项目保存失败。"}
    }
    @MainActor private func archive(_ project:GPTLocalProject) {
        guard let profile else{return}
        do {
            try tabs.archiveProject(project.id,profile:profile)
            edit=nil;actions=nil;projectMessage=""
        } catch {projectMessage=(error as? PlanError)?.message ?? "本机项目归档失败。"}
    }
    private func disclosure(_ title:String,expanded:Binding<Bool>,identifier:String)->some View {
        Button {expanded.wrappedValue.toggle()} label:{
            HStack {
                Text(title).font(.system(size:11,weight:.medium))
                Spacer(minLength:0)
                Image(systemName:expanded.wrappedValue ? "chevron.down":"chevron.right").font(.system(size:9))
            }.padding(.horizontal,8).frame(minHeight:28)
        }.buttonStyle(IslandHoverStyle()).foregroundStyle(ChatAppearance.secondaryInk).padding(.top,4)
            .accessibilityIdentifier(identifier)
            .accessibilityValue(expanded.wrappedValue ? "已展开":"已折叠")
    }
    private func section(_ name:String)->some View {
        Text(name).font(.system(size:11,weight:.medium)).foregroundStyle(ChatAppearance.secondaryInk).padding(.leading,8).padding(.top,10).padding(.bottom,3)
    }
    private func row(_ title:String,_ icon:String,_ selected:Bool,action:@escaping()->Void)->some View {
        Button(action:action){
            HStack(spacing:8) {
                Image(systemName:icon).frame(width:16).foregroundStyle(selected ? Color.accentColor:ChatAppearance.secondaryInk)
                Text(title).fontWeight(selected ? .semibold:.regular).lineLimit(1).truncationMode(.middle)
            }.padding(.horizontal,8).frame(maxWidth:.infinity,minHeight:32,alignment:.leading)
                .contentShape(Rectangle())
        }.buttonStyle(IslandHoverStyle())
            .background(selected ? ChatAppearance.sidebarSelection:Color.clear,in:RoundedRectangle(cornerRadius:7,style:.continuous))
            .accessibilityAddTraits(selected ? .isSelected:[])
    }
}

private struct GPTHistoryTitleEditor:View {
    @State private var title:String
    @State private var saving=false
    @State private var message=""
    @FocusState private var focused:Bool
    let save:(String) async throws->Void
    let close:()->Void

    init(title:String,save:@escaping (String) async throws->Void,close:@escaping ()->Void) {
        _title=State(initialValue:title);self.save=save;self.close=close
    }

    var body:some View {
        VStack(alignment:.leading,spacing:4) {
            TextField("对话标题",text:$title).textFieldStyle(.roundedBorder).focused($focused)
                .accessibilityIdentifier("island-gpt-history-title").onSubmit(apply)
            HStack {
                Button("取消",action:close)
                Button("保存",action:apply).accessibilityIdentifier("island-gpt-history-title-save")
            }
            if !message.isEmpty {Text(message).foregroundStyle(ChatAppearance.secondaryInk).lineLimit(nil)}
        }.padding(6).disabled(saving).onAppear{focused=true}
    }

    private func apply() {
        guard !saving else{return}
        saving=true;message=""
        let value=title
        Task { @MainActor in
            defer {saving=false}
            do {try await save(value);close()}
            catch {message=PlanError.describe(error)}
        }
    }
}

private struct GPTRuleEditor:View {
    private struct PreviewSource:Equatable {
        let project:GPTLocalProject?
        let imported:Bool
    }

    @ObservedObject var tabs:GPTTabs
    let edit:GPTRuleEdit
    let account:PlanRegistration
    @State private var saved:String?
    @State private var draft=""
    @State private var previewing=false
    @State private var preview:(source:PreviewSource,result:Result<String,Error>)?
    @State private var status=""

    private var local:GPTLocalProjects {GPTLocalProjects(history:GPTHistory(account))}
    private var title:String {edit.project==nil ? "全局偏好":"项目指令"}
    private var previewProject:GPTLocalProject? {tabs.localProject(for:edit.preview)}
    private var previewTitle:String {previewProject?.name ?? edit.preview.title}
    private var scope:String {
        edit.project==nil ? "当前账号的 GPT 对话":previewTitle
    }

    var body:some View {
        let source=previewing ? PreviewSource(project:previewProject,imported:tabs.projects.contains(edit.preview)):nil
        return VStack(alignment:.leading,spacing:8) {
            HStack {
                Text(title).font(.system(size:15,weight:.semibold))
                Spacer(minLength:6)
                Button(saved != nil && saved != draft ? "取消编辑":"关闭"){tabs.ruleEdit=nil}
                    .accessibilityIdentifier("island-gpt-rules-close")
            }
            Text(previewing ? "当前预览 · "+previewTitle:scope)
                .font(.system(size:11)).foregroundStyle(ChatAppearance.secondaryInk)
                .lineLimit(1).help(previewing ? previewTitle:scope)
                .accessibilityIdentifier("island-gpt-rules-scope")
            if previewing {
                // A project update invalidates the displayed result before the new read completes.
                switch preview.flatMap({$0.source==source ? $0.result:nil}) {
                case .success(let text):
                    Text("已保存的规则 · 下次发送生效").font(.system(size:11)).foregroundStyle(ChatAppearance.secondaryInk)
                        .accessibilityIdentifier("island-gpt-rules-next-send")
                    ScrollView {
                        Text(text).font(.system(size:13)).textSelection(.enabled)
                            .frame(maxWidth:.infinity,alignment:.leading)
                    }.frame(maxHeight:.infinity,alignment:.top)
                        .accessibilityElement(children:.ignore)
                        .accessibilityLabel(Text(text))
                        .accessibilityIdentifier("island-gpt-rules-effective")
                case .failure(let error):
                    Text(PlanError.describe(error)).font(.system(size:12))
                        .accessibilityIdentifier("island-gpt-rules-preview-error")
                    Spacer(minLength:0)
                case nil:ProgressView().controlSize(.small);Spacer(minLength:0)
                }
            } else if saved != nil {
                TextEditor(text:$draft)
                    .font(.system(size:13)).padding(4).background(ChatAppearance.sidebar,in:RoundedRectangle(cornerRadius:6))
                    .scrollContentBackground(.hidden)
                    .accessibilityLabel(title).accessibilityIdentifier("island-gpt-rules-editor")
            } else {Spacer(minLength:0)}
            if !status.isEmpty,!previewing {
                Text(status).font(.system(size:11)).foregroundStyle(ChatAppearance.secondaryInk)
                    .accessibilityIdentifier("island-gpt-rules-status")
            }
            HStack {
                Button(previewing ? "返回编辑":"生效预览") {
                    preview=nil;previewing.toggle()
                }.accessibilityIdentifier("island-gpt-rules-preview")
                Spacer(minLength:6)
                if !previewing {
                    Button("保存"){save()}
                        .disabled(saved==nil || saved==draft)
                        .accessibilityIdentifier("island-gpt-rules-save")
                }
            }
        }.font(.system(size:12)).controlSize(.small)
            .padding(12).frame(maxWidth:.infinity,maxHeight:.infinity).background(ChatAppearance.canvas)
            .task {load()}
            .task(id:source) {
                guard let source else{return}
                let local=local,destination=edit.preview
                let result=await Task.detached(priority:.utility) {
                    Result{try GPTChatRequest.appliedRules(for:destination,local:local).instructions}
                }.value
                if !Task.isCancelled {preview=(source,result)}
            }
    }

    private func load() {
        do {
            if let id=edit.project {
                let project=try local.project(id)
                guard !project.archived else{throw PlanError("项目已归档，无法编辑指令。")}
                draft=project.rules
            } else {
                draft=try local.preferences()
            }
            saved=draft
        } catch {status=PlanError.describe(error)}
    }

    private func save() {
        do {
            try tabs.saveRules(draft,edit:edit,profile:account)
            if draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {draft=""}
            saved=draft
            status="已保存"
        } catch {status=PlanError.describe(error)}
    }
}

private extension IslandGPTSession {
    var shouldParkOnClose:Bool {hasDraft || sending || unsaved || deliveryUncertain || !streaming.isEmpty}
}

private struct GPTParkedButton:View {
    @ObservedObject var page:IslandGPTSession
    let restore:()->Void
    private var title:String {
        if !page.record.turns.isEmpty {return page.record.title}
        let draft=page.draft.trimmingCharacters(in:.whitespacesAndNewlines)
        if !draft.isEmpty {return String(draft.prefix(36)).replacingOccurrences(of:"\n",with:" ")}
        if !page.images.isEmpty {return "图片草稿（\(page.images.count)）"}
        return page.name
    }
    var body:some View {
        let displayTitle=title
        Button(action:restore) {
            HStack(spacing:7) {
                Image(systemName:page.sending ? "ellipsis.bubble":"arrow.uturn.backward").frame(width:16).foregroundStyle(ChatAppearance.secondaryInk)
                Text(displayTitle).lineLimit(1)
            }
                .padding(.horizontal,6).frame(maxWidth:.infinity,minHeight:30,alignment:.leading).contentShape(Rectangle())
        }.help("恢复 · "+page.name+" · "+displayTitle).accessibilityLabel("恢复"+page.name+" · "+displayTitle)
    }
}

private struct GPTTabButton:View {
    @ObservedObject var page:IslandGPTSession
    var selected:Bool
    var vertical:Bool
    var grouped=false
    let select:()->Void
    let close:()->Void

    private var title:String {
        if !page.record.turns.isEmpty {return page.record.title}
        if page.sending && !page.pendingText.isEmpty {return String(page.pendingText.prefix(36))}
        let text=page.draft.trimmingCharacters(in:.whitespacesAndNewlines)
        if !text.isEmpty {return String(text.prefix(36)).replacingOccurrences(of:"\n",with:" ")}
        if !page.images.isEmpty {return "图片草稿"}
        return page.destination.projectID==nil ? page.name:"空白对话"
    }
    private var willPark:Bool {page.shouldParkOnClose}
    @State private var hovering=false
    private var symbol:String {
        if page.sending {return "ellipsis.bubble"}
        if page.unsaved || page.deliveryUncertain {return "exclamationmark.triangle"}
        if page.dictating {return "waveform"}
        if page.hasDraft {return "pencil"}
        return "bubble.left"
    }
    var body:some View {
        let displayTitle=title
        HStack(spacing:0) {
            Button(action:select) {
                HStack(spacing:7) {
                    Image(systemName:symbol).frame(width:16)
                        .foregroundStyle(selected ? Color.accentColor:ChatAppearance.secondaryInk)
                    VStack(alignment:.leading,spacing:1) {
                        Text(displayTitle).font(.system(size:12,weight:selected ? .semibold:.regular)).lineLimit(1)
                        if vertical && !grouped && page.destination.projectID != nil {
                            Text(page.name)
                                .font(.system(size:10)).foregroundStyle(ChatAppearance.secondaryInk).lineLimit(1)
                        }
                    }.padding(.vertical,4)
                }.padding(.leading,8).frame(maxWidth:vertical ? .infinity:154,minHeight:32,alignment:.leading)
                    .contentShape(Rectangle())
            }.buttonStyle(IslandHoverStyle()).accessibilityAddTraits(selected ? .isSelected:[])
                .accessibilityLabel(page.destination.title+" · "+displayTitle)
                .accessibilityValue(page.sending ? "回复中":page.hasDraft ? "有草稿":"")
                .help(page.destination.title+" · "+displayTitle)
            Button(action:close){
                Image(systemName:willPark ? "tray.and.arrow.down":"xmark").font(.system(size:11,weight:.medium)).frame(width:26,height:30)
                    .foregroundStyle(ChatAppearance.secondaryInk).contentShape(Rectangle())
            }.buttonStyle(IslandHoverStyle()).accessibilityIdentifier(selected ? "island-gpt-close-current":"island-gpt-close-other").help((willPark ? "暂存对话":"关闭对话")+(selected ? "（⌘W）":""))
                .accessibilityLabel((willPark ? "暂存":"关闭")+displayTitle)
                .opacity(selected || hovering || !vertical ? 1:0.45)
        }.onHover{hovering=$0}.background(selected ? ChatAppearance.sidebarSelection:Color.clear,in:RoundedRectangle(cornerRadius:8,style:.continuous))
    }
}

extension IslandGPTSession {
    private var voiceID:String {"gpt-"+id.uuidString}

    func beginDictation(_ voice:VoiceInput,store:IslandStore) {
        guard store.expanded,store.showingGPT,!store.liveVoiceActive,!sending,!unsaved,
              store.dictationOwner==nil || store.dictationOwner==voiceID else{return}
        store.dictationOwner=voiceID
        dictating=true
        preserveDictation={ [weak self,weak voice,weak store] in
            guard let voice,let store else{return}
            self?.endDictation(voice,store:store,preserve:true)
        }
        voice.start { [weak self,weak voice,weak store] text in
            guard let self,let voice,let store,store.dictationOwner==self.voiceID else{return}
            self.draft=VoiceSession.merging(draft:self.draft,transcript:text)
            self.endDictation(voice,store:store)
        }
    }
    func endDictation(_ voice:VoiceInput,store:IslandStore,preserve:Bool=false) {
        guard dictating,store.dictationOwner==voiceID else{return}
        if preserve,!voice.transcript.isEmpty {
            draft=VoiceSession.merging(draft:draft,transcript:voice.transcript)
        }
        preserveDictation=nil
        voice.cancel()
        store.dictationOwner=nil
        dictating=false
    }
}

private struct GPTNativePage:View {
    @ObservedObject var page:IslandGPTSession
    let store:IslandStore
    @ObservedObject var tabs:GPTTabs
    let expanded:Bool
    let choosingModel:Bool
    let displaySleeping:Bool
    @ObservedObject private var plan=ChatGPTPlan.shared
    private var managed:Bool {if case .managed=page.destination {return true};return false}
    private var localProject:GPTLocalProject? {tabs.localProject(for:page.destination)}
    private var projectReadOnly:Bool {
        if managed {return localProject?.archived != false}
        return page.destination.projectID != nil && !tabs.projects.contains(page.destination)
    }
    private var sendable:Bool {!projectReadOnly && !page.unsaved && !page.dictating && plan.canSend && plan.account?.id==tabs.owner && !page.importing && !page.sending &&
        (!page.draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || !page.images.isEmpty)}
    private var canUseComposerActions:Bool {
        store.expanded && store.showingGPT && tabs.current === page &&
            plan.account?.id==tabs.owner && !tabs.workspaceLoading && tabs.ruleEdit==nil && tabs.filePanel==nil &&
            !projectReadOnly && !page.sending && !page.unsaved && !page.dictating && !preparingEdit
    }

    private func pickComposerImages() {
        guard !store.previewOnly,canUseComposerActions,!page.importing,!store.choosingImages else{return}
        let owner=tabs.owner,target=page,destination=page.destination
        let hostWindow=NSApp.keyWindow as? IslandPanel
        store.choosingImages=true
        requestFocus=false
        let picker=NSOpenPanel()
        picker.allowedContentTypes=[.image]
        picker.allowsMultipleSelection=true
        picker.canChooseDirectories=false
        picker.prompt="添加图片"
        picker.title="添加到当前对话"
        picker.level = .modalPanel
        picker.begin {response in
            store.choosingImages=false
            guard canUseComposerActions,tabs.owner==owner,target.destination==destination else{return}
            if response == .OK,!picker.urls.isEmpty {target.load(picker.urls)}
            DispatchQueue.main.async { [weak hostWindow] in
                guard canUseComposerActions,tabs.owner==owner,target.destination==destination,
                      NSApp.isActive,let hostWindow,hostWindow.isVisible,
                      NSApp.keyWindow==nil || NSApp.keyWindow === hostWindow else{return}
                requestFocus=true
            }
        }
    }

    private func send(confirmResend:Bool=false){
        guard tabs.current === page,sendable,store.showingGPT,store.expanded,!store.choosingImages,!store.choosingModel else{return}
        let target=page,profile=plan.account,workspace=tabs
        page.submit(using:plan,owner:tabs.owner,confirmResend:confirmResend){workspace.finished(target,profile:profile)}
    }
    @StateObject private var voice=VoiceInput()
    private func startRecording() {
        guard tabs.current === page else{return}
        requestFocus=false
        page.beginDictation(voice,store:store)
    }
    private func endRecording(preserve:Bool=false) {
        page.endDictation(voice,store:store,preserve:preserve)
    }
    @State private var dropping=false
    @State private var preparingEdit=false
    @State private var editorFocused=false
    @State private var editorHeight:CGFloat=24
    @State private var requestFocus=false
    @State private var projectStatus="正在核对本机项目…"
    @State private var projectError=false

    private func inspectProject() async {
        let destination=page.destination
        let includeEvidence=page.projectContext.includeEvidence
        guard destination.projectID != nil,!projectReadOnly,!managed,store.expanded,!page.sending,
              let account=plan.account,account.id==tabs.owner else{return}
        let local=GPTLocalProjects(history:GPTHistory(account))
        let result=await Task.detached(priority:.utility) {
            Result{try GPTProjectContext.load(destination,local:local,includeEvidence:includeEvidence)}
        }.value
        guard !Task.isCancelled,account.id==tabs.owner,destination==page.destination,
              includeEvidence==page.projectContext.includeEvidence else{return}
        switch result {
        case .success(let context):
            let date=context.modified.map{ $0.formatted(Date.ISO8601FormatStyle().year().month().day()) } ?? ""
            projectStatus="本机指令 "+String(context.rules.count)+" 字符"+(date.isEmpty ? "":" · "+date)

            projectError=false
        case .failure(let error):
            projectStatus=PlanError.describe(error)
            projectError=true
        }
    }

    var body:some View {
        GeometryReader { area in
            let compact=area.size.height<360
            let empty=page.record.turns.isEmpty && !page.sending && page.streaming.isEmpty
            let centered=empty && !compact
            let historyNotice=page.sending || page.unsaved || page.dictating || page.importing || preparingEdit ||
                projectReadOnly || !page.hint.isEmpty ? nil:page.historyLimitNotice
            let tight=compact && (!page.images.isEmpty || !page.hint.isEmpty || historyNotice != nil || area.size.height<255)
            VStack(spacing:compact ? 6:12) {
                if let account=plan.account,account.id==tabs.owner,!page.record.turns.isEmpty || page.sending || !page.streaming.isEmpty {
                    if page.destination.projectID != nil && !projectReadOnly {projectTrail}
                    GPTTranscript(page:page,history:GPTHistory(account),store:store,
                        editQuestion:projectReadOnly || page.sending || page.unsaved || page.dictating || preparingEdit ? nil:{id in
                            guard !preparingEdit else{return}
                            preparingEdit=true
                            Task {
                                defer {preparingEdit=false}
                                do {try await tabs.editQuestion(id,from:page,store:store)}
                                catch {page.hint="无法载入原提问。"+PlanError.describe(error)}
                            }
                        })
                } else {
                    Spacer(minLength:0)
                    if !tight || plan.account==nil || projectError {
                        VStack(spacing:compact ? 7:12) {
                            if !compact {
                                Image(systemName:page.destination.projectID == nil ? "bubble.left.and.bubble.right":"folder")
                                    .font(.system(size:30,weight:.medium)).symbolRenderingMode(.hierarchical)
                                    .foregroundStyle(Color.accentColor).accessibilityHidden(true)
                            }
                            Text(page.destination.projectID != nil ? page.destination.title:"有什么可以帮你？")
                                .font(.system(size:compact ? 17:22,weight:.semibold)).lineLimit(2)
                            if plan.account==nil {GPTLoginView()}
                            else if let localProject,!localProject.rules.isEmpty {
                                Text("已载入项目指令")
                                    .font(.system(size:compact ? 11:12)).foregroundStyle(ChatAppearance.secondaryInk)
                            } else if page.destination.projectID != nil && !managed {
                                Text(projectStatus)
                                    .font(.system(size:compact ? 11:12)).foregroundStyle(projectError ? Color.orange:ChatAppearance.secondaryInk)
                                    .accessibilityIdentifier("island-project-status")
                            }
                        }.multilineTextAlignment(.center)
                    }
                    if !centered {Spacer(minLength:0)}
                }
                if preparingEdit {
                    ProgressView("正在载入原提问").controlSize(.small).font(.caption)
                } else if page.importing {
                    ProgressView("正在添加图片").controlSize(.small).font(.caption)
                } else if projectError && page.hint.isEmpty && !page.record.turns.isEmpty {
                    Text(projectStatus).font(.caption).foregroundStyle(.orange).lineLimit(2)
                } else if !page.hint.isEmpty {
                    Text(page.hint).font(.system(size:11)).lineLimit(2)
                        .foregroundStyle(ChatAppearance.secondaryInk)
                }
                if let historyNotice {
                    Text(historyNotice).font(.system(size:11)).lineLimit(2)
                        .foregroundStyle(ChatAppearance.secondaryInk)
                        .accessibilityIdentifier("island-gpt-history-limit")
                        .help("按完整轮次附上最近的对话文字。引用的图片单独处理。")
                }
                if page.deliveryUncertain && !page.sending {
                    Text("上次送达未确认，再次发送可能重复。")
                        .font(.system(size:11)).foregroundStyle(ChatAppearance.secondaryInk)
                }
                if !plan.notice.isEmpty,plan.account != nil,plan.model==nil,plan.recovery != nil {
                    Label(plan.notice,systemImage:plan.recovery == .login ? "person.crop.circle.badge.exclamationmark":"exclamationmark.circle")
                        .font(.system(size:12)).foregroundStyle(ChatAppearance.secondaryInk)
                        .frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,5)
                }
                if page.dictating {
                    VoiceComposer(session:voice.session,signal:voice.meter,cancel:{endRecording()},finish:voice.finish,retry:startRecording)
                        .padding(11).modifier(ComposerSurface(focused:true,dropping:false))
                } else if page.unsaved {
                    Button("重试保存（不会重新发送）"){
                        let target=page,profile=plan.account,workspace=tabs
                        target.retrySave(using:plan,owner:tabs.owner){workspace.finished(target,profile:profile)}
                    }.controlSize(.small).disabled(page.sending || page.pendingSave?.canSave != true)
                } else if projectReadOnly && !page.sending {
                    Text(localProject?.archived==true ? "项目已归档，历史可查看。":"本机项目不可用，历史可查看。")
                        .font(.system(size:12)).foregroundStyle(ChatAppearance.secondaryInk)
                        .accessibilityIdentifier("island-gpt-project-read-only")
                } else {composer(compact:compact).padding(.top,centered ? 10:0)}
                if centered {Spacer(minLength:0)}
            }.padding(.top,compact ? 6:12).padding(.bottom,compact ? 12:18)
                .padding(.horizontal,area.size.width<420 ? 12:22)
                .frame(maxWidth:690).frame(width:area.size.width,height:area.size.height)
                .contentShape(Rectangle())
                .onDrop(of:[UTType.fileURL.identifier],isTargeted:$dropping) {providers in
                    guard !projectReadOnly,!page.sending,!page.unsaved,!page.dictating,!page.importing else{return false}
                    let target=page
                    target.drop(providers)
                    return true
                }
        }.task(id:store.expanded && !page.sending && !projectReadOnly ? page.projectContext.includeEvidence:nil){await inspectProject()}
         .onAppear {focusDraft()}
         .onDisappear {endRecording(preserve:true)}
         .islandChange(of:expanded){_,expanded in if expanded {focusDraft()} else {endRecording(preserve:true)}}
         .islandChange(of:choosingModel){_,choosing in if choosing && requestFocus {requestFocus=false}}
         .islandChange(of:displaySleeping){_,sleeping in if sleeping {endRecording(preserve:true)}}
         .islandChange(of:page.dictating){_,active in if !active {focusDraft()}}
         .islandChange(of:page.sending){_,busy in if !busy {focusDraft()}}
         .islandChange(of:page.selectedHistoryImage){_,_ in focusDraft()}
    }

    private func focusDraft() {
        guard tabs.current===page,store.showingGPT,store.expanded,!store.choosingModel,!page.sending,!page.dictating else{return}
        requestFocus=true
    }

    private var projectTrail:some View {
        HStack(spacing:7) {
            Image(systemName:"folder")
                .foregroundStyle(Color.accentColor)
            Text(page.name)
                .fontWeight(.semibold).truncationMode(.middle).help(page.name)
            Image(systemName:"chevron.right").font(.system(size:9,weight:.semibold))
                .foregroundStyle(ChatAppearance.tertiaryInk)
            Text(page.record.turns.isEmpty ? "新对话":page.record.title)
                .foregroundStyle(ChatAppearance.secondaryInk).help(page.record.turns.isEmpty ? "新对话":page.record.title)
            Spacer(minLength:0)
            Button {tabs.enterProject(page.destination,newChat:true)} label:{
                Image(systemName:"square.and.pencil").font(.system(size:14)).frame(width:28,height:28)
            }.buttonStyle(IslandHoverStyle()).help("在当前项目中新建对话")
                .accessibilityLabel("在当前项目中新建对话")
                .accessibilityIdentifier("island-gpt-current-project-new")
        }.font(.system(size:12)).lineLimit(1).padding(.horizontal,2)
    }

    private var projectContextMenu:some View {
        let context=page.projectContext
        let scope=[context.includeHistory ? "对话历史":nil,context.includeEvidence ? "项目资料":nil].compactMap{$0}
        let label=scope.isEmpty ? "仅本轮消息":scope.joined(separator:"、")
        return Menu {
            Toggle("带上本对话历史和引用图片",isOn:$page.projectContext.includeHistory)
            Toggle("检索并带上项目资料摘录",isOn:$page.projectContext.includeEvidence)
        } label: {
            Text("上下文 · "+label)
        }.menuStyle(.borderlessButton).fixedSize().controlSize(.small)
            .accessibilityLabel("项目上下文").accessibilityValue(label)
            .accessibilityIdentifier("island-gpt-project-context")
            .help("仅适用于此标签。项目指令和全局偏好仍会生效。")
            .frame(maxWidth:.infinity,alignment:.leading)
    }

    private var composerAddLabel:some View {
        Image(systemName:"plus").font(.system(size:15,weight:.medium))
            .foregroundStyle(ChatAppearance.ink)
            .frame(width:30,height:30).background(ChatAppearance.ink.opacity(0.07),in:Circle())
            .frame(width:34,height:34).contentShape(Rectangle())
    }

    private var composerAddControl:some View {
        Group {
            if localProject != nil {
                Menu {
                    Button("添加图片…",action:pickComposerImages)
                    Divider()
                    Button("项目文件") {
                        guard canUseComposerActions,let project=localProject else{return}
                        tabs.openProjectFiles(project)
                    }
                    Button("项目指令") {
                        guard canUseComposerActions,let project=localProject else{return}
                        tabs.editRules(for:project)
                    }
                } label: {
                    composerAddLabel
                } primaryAction: {
                    pickComposerImages()
                }
                .menuStyle(.borderlessButton).menuIndicator(.visible).fixedSize()
                .accessibilityLabel("添加图片与项目选项")
                .help("点击加号添加图片，点击箭头打开项目选项")
            } else {
                Button(action:pickComposerImages) {composerAddLabel}
                    .buttonStyle(IslandHoverStyle())
                    .accessibilityLabel("添加图片")
                    .help("添加图片")
            }
        }
        .disabled(!canUseComposerActions || page.importing || store.choosingImages)
        .accessibilityIdentifier("island-gpt-add-images")
        .layoutPriority(1)
    }

    private func composer(compact:Bool)->some View {
        let limit:CGFloat=compact ? 54:108
        return VStack(spacing:8) {
            if !page.sending {
                if page.destination.projectID != nil {projectContextMenu}
                if !page.images.isEmpty || page.selectedHistoryImage != nil {
                    HStack(spacing:8) {
                        if let account=plan.account,account.id==tabs.owner,
                           case .archived(_,let picture)?=page.selectedHistoryImage {
                            let image=ImageAttachment(id:picture.uuidString,path:GPTHistory(account).photo(page.id,picture).path,name:"引用的图片")
                            GPTReferencedImageChip(path:image.path,
                                preview:{store.previewImage=image},remove:page.clearHistoryImage)
                        }
                        if !page.images.isEmpty {GPTAttachmentStrip(page:page,store:store)}
                        else {Spacer(minLength:0)}
                    }
                }
                MessageEditor(text:$page.draft,height:$editorHeight,focusRequested:requestFocus && !choosingModel,
                              onSend:{send()},onImages:page.paste,maximumVisibleHeight:limit,
                              placeholder:page.style.placeholder,inputIdentifier:"island-native-gpt-draft",
                              inputLabel:page.deliveryUncertain ? "送达未确认，请点仍要发送":"回车发送，Shift 回车换行，⌘V 粘贴图片",
                              returnInsertsNewline:false,
                              onTextSend:{text in page.draft=text;send()},
                              onFocusChange:{focused in
                                  if editorFocused != focused {editorFocused=focused}
                                  if focused && requestFocus {requestFocus=false}
                              })
                    .frame(height:min(limit,max(24,editorHeight))).padding(.horizontal,3)
            }
            HStack(spacing:6) {
                composerAddControl
                if plan.account != nil {
                    GPTModelControl(store:store).disabled(page.sending || plan.account?.id != tabs.owner)
                }
                Spacer(minLength:0)
                Button(action:startRecording) {
                    Image(systemName:"mic").font(.system(size:16,weight:.medium)).frame(width:34,height:34)
                }.buttonStyle(IslandHoverStyle()).disabled(store.dictationOwner != nil || store.liveVoiceActive || page.sending)
                    .accessibilityLabel("录音转文字").accessibilityIdentifier("island-gpt-mic")
                if page.sending {
                    Button {page.job?.cancel()} label:{
                        Image(systemName:"stop.fill").font(.system(size:11))
                            .foregroundStyle(ChatAppearance.canvas)
                            .frame(width:32,height:32).background(ChatAppearance.ink,in:Circle())
                    }.buttonStyle(CalmPressButtonStyle()).accessibilityLabel("停止回复").accessibilityIdentifier("island-gpt-stop")
                } else if page.deliveryUncertain {
                    Button("仍要发送"){send(confirmResend:true)}
                        .padding(.horizontal,7).frame(minHeight:32)
                        .buttonStyle(IslandHoverStyle()).disabled(!sendable)
                        .fixedSize(horizontal:true,vertical:false).layoutPriority(1)
                        .accessibilityIdentifier("island-gpt-confirm-resend")
                } else {
                    Button(action:{send()}) {
                        Image(systemName:"arrow.up").font(.system(size:14,weight:.semibold))
                            .foregroundStyle(sendable ? ChatAppearance.canvas:ChatAppearance.tertiaryInk)
                            .frame(width:32,height:32).background(sendable ? ChatAppearance.ink:ChatAppearance.ink.opacity(0.08),in:Circle())
                    }.buttonStyle(CalmPressButtonStyle()).disabled(!sendable).accessibilityLabel("发送给 ChatGPT").accessibilityIdentifier("island-gpt-send")
                }
            }.buttonStyle(.plain).lineLimit(1).font(.system(size:12,weight:.medium))
        }.padding(.horizontal,11).padding(.vertical,compact ? 8:11).modifier(ComposerSurface(focused:editorFocused,dropping:dropping))
    }
}

struct GPTReferencedImageChip:View {
    @ObservedObject private var thumbnails=ImageThumbnailStore.shared
    var path:String
    var preview:()->Void
    var remove:()->Void

    var body:some View {
        HStack(spacing:2) {
            Button(action:preview) {
                HStack(spacing:5) {
                    Group {
                        if let thumbnail=thumbnails.image(path) {Image(nsImage:thumbnail).resizable().scaledToFill()}
                        else {Image(systemName:"photo").font(.system(size:12))}
                    }.frame(width:25,height:25).clipped().clipShape(RoundedRectangle(cornerRadius:4))
                    Text("引用图片").font(.system(size:11,weight:.medium)).lineLimit(1)
                }.padding(.leading,5).frame(minHeight:30).contentShape(Rectangle())
            }.accessibilityLabel("预览引用的图片").accessibilityIdentifier("island-gpt-preview-reference")
            Button(action:remove) {AttachmentRemoveIcon().frame(width:28,height:30).contentShape(Rectangle())}
                .accessibilityLabel("移除图片引用").accessibilityIdentifier("island-gpt-remove-reference")
        }.buttonStyle(.plain).fixedSize()
            .background(ChatAppearance.quietControl,in:RoundedRectangle(cornerRadius:8))
    }
}

private struct GPTAttachmentStrip:View {
    @ObservedObject var page:IslandGPTSession
    @ObservedObject private var thumbnails=ImageThumbnailStore.shared
    let store:IslandStore
    var body:some View {
        ScrollViewReader { proxy in
        ScrollView(.horizontal,showsIndicators:false) {
            HStack(spacing:9) {
                ForEach(page.images){image in
                    ZStack(alignment:.topTrailing) {
                        Button {store.previewImage=image} label:{
                            Group {
                                if let bitmap=ImageAttachment.thumbnail(image.path) {
                                    Image(nsImage:bitmap).resizable().scaledToFill()
                                } else {Image(systemName:"photo")}
                            }.frame(width:56,height:46).clipped()
                                .background(ChatAppearance.quietControl)
                                .clipShape(RoundedRectangle(cornerRadius:8))
                                .overlay(RoundedRectangle(cornerRadius:8).strokeBorder(ChatAppearance.composerBorder))
                        }.accessibilityLabel("预览"+image.name)
                        Button {page.remove(image)} label:{
                            AttachmentRemoveIcon()
                        }.accessibilityLabel("移除"+image.name)
                    }
                }
            }.buttonStyle(.plain)
        }.frame(height:46)
            .islandChange(of:page.images.last?.id,initial:true){_,id in
                if let id {proxy.scrollTo(id,anchor:.trailing)}
            }
        }
    }
}
