import Foundation
import SQLite3
import SwiftUI

struct ChatLine: Identifiable, Equatable {
    var id: String; var role: String; var text: String; var timestamp:Double=0
    var imagePaths:[String]=[]
    var clientID:String?
    var pendingID:String?
    var displayText:String {
        if role=="assistant" {return ChatDisplayText.assistant(text)}
        if role=="user",text.trimmingCharacters(in:.whitespacesAndNewlines).hasPrefix("# Files mentioned by the user:") {return Self.attachmentPrompt(text)}
        if text.hasPrefix("<send_user_message_question_reply>"),let start=text.firstIndex(of:"["),let end=text.lastIndex(of:"]"),
           let data=String(text[start...end]).data(using:.utf8),let answers=(try? JSONSerialization.jsonObject(with:data)) as? [[String:Any]] {
            return answers.compactMap{$0["answer"] as? String}.joined(separator:"\n")
        }
        return text
    }
    static func attachmentPrompt(_ text:String)->String {
        guard text.trimmingCharacters(in:.whitespacesAndNewlines).hasPrefix("# Files mentioned by the user:") else{return text}
        for marker in ["\n## My request:","\n# My request:"] {
            if let range=text.range(of:marker) {return ChatDisplayText.attachment(String(text[range.upperBound...]).trimmingCharacters(in:.whitespacesAndNewlines),header:String(text[..<range.lowerBound]))}
        }
        return text
    }
}
struct Conversation: Identifiable, Equatable {
    var id: String; var title: String; var path: String; var updated: Double
    var displayTitle:String {ChatDisplayText.conversationTitle(title)}
    var recency:Double = 0
    var model = ""
    var reasoningEffort = ""
    var project = ""
    var projectID = ""
    var projectDirectory = ""
    var workingDirectory = ""
    var sidebarPinned=false
    var sidebarPinOrder=Int.max
    var lastActivity: Double = 0
    var recentActivityAt:Double=0
    var latestActivityAt:Double {
        let recorded=max(lastActivity,recentActivityAt)
        return recorded>0 ? recorded:updated
    }
    var startedAt:Double=0; var finishedAt:Double=0
    // Retain the previous successful completion while a queued next turn runs.
    var lastCompletedAt:Double=0; var lastCompletedStartedAt:Double=0
    func elapsed(now:Date=Date())->Int? {guard startedAt>0,active || finishedAt>0 else{return nil};return max(0,Int((active ? now.timeIntervalSince1970:finishedAt)-startedAt))}
    var activity="进行中 · 暂无公开进度"
    var rolloutTurnID:String?
    func timingLabel(now:Date=Date())->String {let label=active ? activity:state;guard let seconds=elapsed(now:now) else{return label};return "\(label) · \(seconds) 秒"}
    var questions:[IslandQuestion]=[]
    var lines: [ChatLine] = []; var state = "状态未知"; var progress = ""; var active = false
    var hasEarlierMessages=false
    var historyLimit=24
}
final class SessionReader {
    struct IndexReadError:Error {
        enum Step:String {case open,prepare,step}
        let step:Step
        let code:Int32
    }
    private(set) var desktopSidebar=DesktopSidebar()
    var profile:((String,Double)->Void)?
    var cache: [String: (Date, Conversation)] = [:]
    private var histories:[String:(Date,ConversationTimeline)]=[:]
    private let historyReader=ConversationHistoryCache()
    private lazy var asyncQuestionLog=AsyncQuestionLog(url:database.standardizedFileURL==FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/state_5.sqlite").standardizedFileURL
        ? BackgroundConnection.activationURL.deletingLastPathComponent().appendingPathComponent("confirmation-watermarks.json"):nil)
    private(set) var asyncQuestionSnapshot=AsyncQuestionSnapshot()
    private let lifecycleReader:SessionLifecycleCache
    private var historyLimits:[String:Int]=[:]
    private var historyVisits:[String:UInt64]=[:]
    private var historyVisit:UInt64=0
    func increaseHistoryLimit(_ id:String){historyLimits[id,default:24]+=24;histories.removeValue(forKey:id)}
    private let database:URL
    private let reconciledStateURL:URL
    init(database:URL=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/state_5.sqlite"),reconciledStateURL:URL=ReconciledTaskState.url,usesDiskLifecycleCache:Bool=true){
        self.database=database;self.reconciledStateURL=reconciledStateURL
        let real=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/state_5.sqlite")
        lifecycleReader=SessionLifecycleCache(persistentURL:usesDiskLifecycleCache && database.standardizedFileURL==real.standardizedFileURL ? LifecycleDiskIndexLocation.url:nil)
    }
    func load(preferredID:String="",retainedIDs:Set<String>=[],hiddenIDs:Set<String>=[],lazyHistory:Bool=false,includeOlder:Bool=false,projectSidebar:Bool=false,now:Date=Date(),confirmationTracking:Bool=false,connectedSince:Double?=nil) throws -> [Conversation] {
        let measuredAt=ProcessInfo.processInfo.systemUptime
        defer {lifecycleReader.flush();profile?("index-total",ProcessInfo.processInfo.systemUptime-measuredAt)}
        // Metadata churn in other chats must not push known running tasks out
        // of the bounded index query and temporarily turn the badge grey.
        let running=Set(cache.values.filter{$0.1.active}.map{$0.1.id})
        let retained=retainedIDs.union(running).union(preferredID.isEmpty ? []:[preferredID]).subtracting(hiddenIDs)
        let identifiers=retained.sorted()
        let priority=identifiers.isEmpty ? "":("(t.id IN ("+identifiers.map{_ in "?"}.joined(separator:",")+")) DESC,")
        var db: OpaquePointer?
        let opened=sqlite3_open_v2(database.path,&db,SQLITE_OPEN_READONLY,nil)
        guard opened==SQLITE_OK else {
            if let db {sqlite3_close(db)}
            throw IndexReadError(step:.open,code:opened)
        }
        defer { sqlite3_close(db) }; sqlite3_busy_timeout(db, 300)
        var stmt: OpaquePointer?
        if projectSidebar,let sidebar=DesktopSidebar.load(from:db,desktopDirectory:database.deletingLastPathComponent()) {
            desktopSidebar=sidebar
        }
        let pinRanks=Dictionary(desktopSidebar.pins.enumerated().map{($0.element,$0.offset)},uniquingKeysWith:min)
        let supportsPins=projectSidebar && sqlite3_table_column_metadata(db,nil,"threads","is_pinned",nil,nil,nil,nil,nil)==SQLITE_OK
        let pinColumn=supportsPins ? "t.is_pinned":"0"
        let limit=projectSidebar ? "":" LIMIT \(max(48,identifiers.count+48))"
        let query = "SELECT t.id, COALESCE(NULLIF(t.name,''),t.title),t.rollout_path,t.updated_at,COALESCE(p.name,''),t.cwd,COALESCE(t.model,''),COALESCE(t.reasoning_effort,''),t.recency_at_ms,COALESCE(t.project_id,''),\(pinColumn) FROM threads t LEFT JOIN projects p ON p.id=t.project_id WHERE t.archived=0 AND t.source NOT LIKE '%subagent%' AND (t.title<>'' OR t.name<>'') ORDER BY \(priority) t.recency_at_ms DESC\(limit)"

        let prepared=sqlite3_prepare_v2(db,query,-1,&stmt,nil)
        guard prepared==SQLITE_OK else{throw IndexReadError(step:.prepare,code:prepared)}
        defer { sqlite3_finalize(stmt) }
        for (index,id) in identifiers.enumerated() {
            sqlite3_bind_text(stmt,Int32(index+1),id,-1,unsafeBitCast(-1,to:sqlite3_destructor_type.self))
        }
        var result: [Conversation] = []
        var scanned=Set<String>()
        var normalizedDirectories:[String:String]=[:]
        var directoryNames:[String:String]=[:]
        var matchedRoots:[String:DesktopSidebar.Project]=[:]
        var unmatchedRoots=Set<String>()
        let home=FileManager.default.homeDirectoryForCurrentUser.path
        // Assignments and projectless flags are per thread. Only reuse the root fallback.
        func resolve(_ c:Conversation)->DesktopSidebar.Project? {
            if let explicit=desktopSidebar.assignedProject(for:c.id,indexedID:c.projectID) {return explicit}
            let dir=c.projectDirectory
            guard !desktopSidebar.excludesRoot(c.id),!unmatchedRoots.contains(dir) else{return nil}
            if let project=matchedRoots[dir] {return project}
            if let project=desktopSidebar.rootProject(dir) {matchedRoots[dir]=project;return project}
            unmatchedRoots.insert(dir);return nil
        }
        func str(_ i: Int32) -> String { sqlite3_column_text(stmt,i).map { String(cString:$0) } ?? "" }
        while true {
            let step=sqlite3_step(stmt)
            if step != SQLITE_ROW {
                guard step==SQLITE_DONE else{throw IndexReadError(step:.step,code:step)}
                break
            }
            var c = Conversation(id:str(0),title:str(1),path:str(2),updated:sqlite3_column_double(stmt,3))
            c.recency = sqlite3_column_double(stmt,8)/1000
            c.model = str(6)
            c.reasoningEffort = str(7)
            c.projectID = str(9)
            let directory=str(5)
            c.workingDirectory=directory
            c.projectDirectory=normalizedDirectories[directory] ?? SidebarProject.directory(directory)
            normalizedDirectories[directory]=c.projectDirectory
            let name=str(4)
            if !name.isEmpty {c.project=name}
            else if directory==home {c.project="普通聊天"}
            else if let cached=directoryNames[directory] {c.project=cached}
            else {
                c.project=URL(fileURLWithPath:directory,isDirectory:true).lastPathComponent
                directoryNames[directory]=c.project
            }
            if projectSidebar,let project=resolve(c) {
                c.projectID=project.id;c.project=project.name
                c.projectDirectory=project.roots.first ?? c.projectDirectory
            } else if projectSidebar,!desktopSidebar.projects.isEmpty,c.projectID.isEmpty {
                c.project="普通聊天";c.projectDirectory=""
            }
            c.sidebarPinOrder=pinRanks[c.id] ?? Int.max
            c.sidebarPinned=c.sidebarPinOrder != Int.max || sqlite3_column_int(stmt,10) != 0
            if projectSidebar,result.count>=max(48,identifiers.count+48),!retained.contains(c.id),
               max(c.updated,c.recency)<now.timeIntervalSince1970-Self.recentWindow {
                result.append(c);continue
            }
            scanned.insert(c.id)
            let attr = try? FileManager.default.attributesOfItem(atPath:c.path)
            let mtime = attr?[.modificationDate] as? Date ?? .distantPast
            if let old=cache[c.id],old.1.path==c.path {
                var previous=old.1
                previous.title=c.title;previous.project=c.project;previous.updated=c.updated
                previous.projectID=c.projectID;previous.projectDirectory=c.projectDirectory;previous.workingDirectory=c.workingDirectory
                previous.recency=c.recency;previous.model=c.model;previous.reasoningEffort=c.reasoningEffort
                previous.sidebarPinned=c.sidebarPinned;previous.sidebarPinOrder=c.sidebarPinOrder
                if old.0==mtime {result.append(previous);continue}
                c=previous
            }
            c = autoreleasepool {parse(c,includeHistory:false,now:now)};cache[c.id] = (mtime,c); result.append(c)
        }
        // Reconcile even unchanged file snapshots. The runtime can report an
        // interruption without appending a terminal record to the rollout.
        let reconciled=ReconciledTaskState.load(from:reconciledStateURL)
        result=result.map{reconciled.apply($0)}
        let ids=Set(result.map(\.id));cache=cache.filter{scanned.contains($0.key)};histories=histories.filter{ids.contains($0.key)};historyVisits=historyVisits.filter{ids.contains($0.key)};lifecycleReader.retain(Set(result.map(\.path)))
        if confirmationTracking {
            let timestamp=now.timeIntervalSince1970
            let recentSince=(connectedSince ?? timestamp)-60
            asyncQuestionSnapshot=asyncQuestionLog.read(result,connectedSince:connectedSince,now:timestamp) {
                scanned.contains($0.id) || $0.latestActivityAt>=recentSince
            }
        }
        let available=result.filter{!hiddenIDs.contains($0.id)}
        // Keep running/pending work internally for status, questions and recovery.
        // Only the rolling time window decides which rows appear in the sidebar.
        let visible=available.filter{projectSidebar || includeOlder || Self.visibleRecently($0,now:now) || retainedIDs.contains($0.id) || $0.active}
        let visibleIDs=Set(visible.map(\.id));histories=histories.filter{visibleIDs.contains($0.key)};historyReader.retain(visibleIDs)
        let listed=visible.filter{projectSidebar || includeOlder || Self.visibleRecently($0,now:now)}
        let historyID=listed.first(where:{$0.id==preferredID})?.id ?? listed.sorted {
            if $0.active != $1.active {return $0.active}
            return max($0.lastActivity,$0.recency)>max($1.lastActivity,$1.recency)
        }.first?.id
        if let id=historyID {historyVisit &+= 1;historyVisits[id]=historyVisit}
        if lazyHistory {
            let warm=Set(histories.keys.sorted{historyVisits[$0,default:0]>historyVisits[$1,default:0]}.prefix(3))
            let needed=Set(visible.filter{$0.active || retainedIDs.contains($0.id) || $0.id==historyID}.map(\.id)).union(warm)
            histories=histories.filter{needed.contains($0.key)}
            historyReader.retain(needed)
        }
        return visible.map { chat in
            var chat=chat
            // Sidebar rows need metadata, not every old message and image.
            // Keep active/previously visited/pending chats hydrated for questions
            // and receipts; cold idle histories wait until they are selected.
            if lazyHistory,chat.id != historyID,!chat.active,!retainedIDs.contains(chat.id),histories[chat.id]==nil {return chat}
            let stamp=cache[chat.id]?.0 ?? .distantPast
            let history:ConversationTimeline
            if let saved=histories[chat.id],saved.0==stamp {history=saved.1}
            else {
                let measuredAt=ProcessInfo.processInfo.systemUptime
                history=historyReader.read(chat,limit:historyLimits[chat.id] ?? 24);histories[chat.id]=(stamp,history)
                profile?("history-file",ProcessInfo.processInfo.systemUptime-measuredAt)
            }
            chat.lines=history.lines;chat.questions=history.questions;chat.hasEarlierMessages=history.hasEarlier;chat.historyLimit=historyLimits[chat.id] ?? 24
            return chat
        }.sorted { a,b in
            if a.active != b.active {return a.active}
            return max(a.lastActivity,a.recency)>max(b.lastActivity,b.recency)
        }
    }
    static func visibleToday(_ c:Conversation, now:Date=Date())->Bool {
        var calendar=Calendar(identifier:.gregorian)
        calendar.timeZone=TimeZone(identifier:"Asia/Shanghai")!
        let activity=c.lastActivity > 0 ? c.lastActivity:c.updated
        return c.active || activity >= calendar.startOfDay(for:now).timeIntervalSince1970
    }
    static let recentWindow:TimeInterval=10*60
    static func visibleRecently(_ c:Conversation,now:Date=Date())->Bool {
        let activity=c.latestActivityAt,current=now.timeIntervalSince1970
        return activity.isFinite && activity>0 && activity>=current-recentWindow && activity<=current
    }
    private static func activityEvent(_ type:String,_ kind:String)->Bool {
        (type=="event_msg" && ["task_started","task_complete","task_completed","turn_aborted","item_completed"].contains(kind)) ||
        (type=="response_item" && ["message","function_call","custom_tool_call","function_call_output","custom_tool_call_output"].contains(kind)) ||
        (type=="realtime_item" && kind=="transcript_segment")
    }
    private static let activityTimestampPrefix=try! NSRegularExpression(pattern:#"^\s*\{\s*"timestamp"\s*:\s*"([^"]+)""#)
    private static func latestEnvelopeActivity(_ data:Data,now:Date)->Double {
        // Read envelope timestamps without decoding a potentially megabyte-long
        // tool output. Metadata-only resume records never extend the window.
        var cursor=data.count
        for _ in 0..<256 {
            if cursor>0,data[cursor-1]==10 {cursor-=1}
            guard cursor>0 else{break}
            let start=LogBytes.lineStart(data,before:cursor),range=start..<cursor
            cursor=start
            guard let (type,kind)=LogBytes.envelopeTypes(data,in:range),activityEvent(type,kind) else{continue}
            let prefix=String(decoding:data[start..<min(range.upperBound,start+512)],as:UTF8.self)
            let text=prefix as NSString
            guard let match=activityTimestampPrefix.firstMatch(in:prefix,range:NSRange(location:0,length:text.length)) else{continue}
            let time=timestamp(text.substring(with:match.range(at:1)))
            if time.isFinite,time>0,time<=now.timeIntervalSince1970 {return time}
        }
        return 0
    }
    private static let timestampLock=NSLock()
    private static let fractionalTimestamp:ISO8601DateFormatter = {
        let value=ISO8601DateFormatter();value.formatOptions=[.withInternetDateTime,.withFractionalSeconds];return value
    }()
    private static let wholeTimestamp=ISO8601DateFormatter()
    static func timestamp(_ text:String?)->Double {
        guard let text=text else{return 0}
        timestampLock.lock();defer{timestampLock.unlock()}
        return fractionalTimestamp.date(from:text)?.timeIntervalSince1970 ?? wholeTimestamp.date(from:text)?.timeIntervalSince1970 ?? 0
    }
    func parse(_ original: Conversation,includeHistory:Bool=true,now:Date=Date()) -> Conversation {
        let measuredAt=ProcessInfo.processInfo.systemUptime
        defer {profile?("status-file",ProcessInfo.processInfo.systemUptime-measuredAt)}
        var c=original
        // Freeze one file-length snapshot. Reading a tail and then reopening
        // the live file used to combine different turns during concurrent writes.
        let beforeStamp=LifecycleFileStamp(path:c.path)
        guard let data=try? Data(contentsOf:URL(fileURLWithPath:c.path),options:.mappedIfSafe) else{return c}
        let afterStamp=LifecycleFileStamp(path:c.path)
        let stableStamp=beforeStamp?.inode==afterStamp?.inode ? afterStamp:nil
        c.recentActivityAt=max(c.recentActivityAt,Self.latestEnvelopeActivity(data,now:now))
        // Locate lifecycle events independently of the message tail. Long tool output
        // can push the turn start outside the visible history window.
        if c.active || c.state=="状态未知" || Self.visibleToday(c,now:now) || Self.visibleRecently(c,now:now) {
            let lifecycle=lifecycleReader.read(data,path:c.path,stamp:stableStamp)
            if let last=lifecycle.latest,last.time>=original.lastActivity {
                c.lastActivity=last.time
                c.startedAt=lifecycle.started?.time ?? 0
                if let completed=lifecycle.completed {
                    c.lastCompletedAt=completed.time
                    c.lastCompletedStartedAt=lifecycle.last("task_started",before:completed.offset)?.time ?? 0
                }
                c.finishedAt=last.kind=="task_started" ? 0:last.time
                c.active=last.kind=="task_started"
                c.state=c.active ? "进行中":(last.kind=="turn_aborted" ? "已停止":"已完成")
                c.rolloutTurnID=nil
                if c.active {
                    let startOffset=last.offset
                    let end=LogBytes.lineEnd(data,from:startOffset)
                    if let record=(try? JSONSerialization.jsonObject(with:data[startOffset..<end])) as? [String:Any],
                       let payload=record["payload"] as? [String:Any] {
                        c.rolloutTurnID=payload["turn_id"] as? String
                    }
                    readPublicProgress(&c,data:data,startOffset:startOffset,previous:original)
                } else {c.progress=""}
            } else {
                // A partial rewrite or incomplete terminal record is unknown,
                // not proof that a previously running task has finished.
                c.active=original.active;c.state=original.state;c.lastActivity=original.lastActivity
                c.startedAt=original.startedAt;c.finishedAt=original.finishedAt
                c.lastCompletedAt=original.lastCompletedAt;c.lastCompletedStartedAt=original.lastCompletedStartedAt
            }
        }
        if includeHistory && (Self.visibleToday(c,now:now) || Self.visibleRecently(c,now:now)) {
            let history=ConversationTimeline.read(c)
            c.lines=history.lines;c.questions=history.questions
        } else {c.lines=[];c.questions=[]}
        return c
    }

    private func readPublicProgress(_ chat:inout Conversation,data:Data,startOffset:Int,previous:Conversation) {
        let tail=max(0,data.count-786432)
        let boundedStart=LogBytes.lineEnd(data,from:max(tail,startOffset))
        var cursor=min(data.count,boundedStart+1)
        var tools=Set<String>()
        chat.progress=chat.startedAt==previous.startedAt && tail>startOffset ? previous.progress:""
        while cursor<data.count {
            let end=LogBytes.lineEnd(data,from:cursor),range=cursor..<end
            cursor=min(data.count,end+1)
            guard let (type,kind)=LogBytes.envelopeTypes(data,in:range) else{continue}
            if type=="response_item",
               ["function_call","custom_tool_call","function_call_output","custom_tool_call_output"].contains(kind),
               let callID=LogBytes.payloadCallID(data,in:range) {
                if kind.hasSuffix("_output") {tools.remove(callID)}
                else {tools.insert(callID)}
                continue
            }
        }
        let lower=max(startOffset,data.count-8*1024*1024)
        cursor=data.count
        while cursor>lower {
            if data[cursor-1]==10 {cursor-=1}
            let start=LogBytes.lineStart(data,before:cursor),range=start..<cursor
            cursor=start
            guard start>startOffset,let (type,kind)=LogBytes.envelopeTypes(data,in:range),
                  (type=="event_msg" && kind=="agent_message") || (type=="response_item" && kind=="message"),
                  LogBytes.contains(data,#""commentary""#,in:range),
                  let record=(try? JSONSerialization.jsonObject(with:data[range])) as? [String:Any],
                  let payload=record["payload"] as? [String:Any],
                  payload["phase"] as? String=="commentary" else{continue}
            let progress:String?
            if type=="event_msg" {progress=payload["message"] as? String}
            else if payload["role"] as? String=="assistant" {
                progress=(payload["content"] as? [[String:Any]])?.compactMap{$0["text"] as? String}.joined()
            } else {progress=nil}
            if let progress,!progress.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                chat.progress=String(ChatDisplayText.assistant(progress).prefix(640))
                break
            }
        }
        chat.activity=tools.isEmpty ? "进行中 · 暂无公开进度":"正在执行工具"
    }

}
final class IslandStore: ObservableObject {
    private(set) var previewOnly=false
    let sidebarExpansion:SidebarProjectExpansion
    @Published var chats:[Conversation]=[] {didSet{cachedSidebarContents=nil}}
    @Published var selected=""
    @Published var loadingChats=true
    @Published var chatLoadError=""
    enum ChatIndexReadState:String {case ready,retrying,failed}
    @Published private(set) var chatIndexReadState:ChatIndexReadState = .ready
    private var chatIndexReadError:SessionReader.IndexReadError?
    var chatReadFailureVisible:Bool {!chatLoadError.isEmpty}
    var chatIndexReadable:Bool {!loadingChats && chatIndexReadState == .ready && !chatReadFailureVisible}
    @Published var loadingEarlier=Set<String>()
    private var requestedHistoryLimits:[String:Int]=[:]
    private var preferredChatID=""
    private let launchedAt=Date()
    @Published private(set) var desktopSidebar=DesktopSidebar() {didSet{cachedSidebarContents=nil}}
    private var cachedSidebarContents:SidebarContents?
    var sidebarContents:SidebarContents {
        if let cachedSidebarContents {return cachedSidebarContents}
        let contents=SidebarContents(chats:chats,desktop:desktopSidebar)
        cachedSidebarContents=contents
        return contents
    }
    private var sidebarMembership:[String]=[]
    private var firstLoadMs:Int?
    private var chatStateFingerprint:Data?
    private lazy var dictationPreflight=DictationEnvironment.preflight()
    static let selectionKey="selectedConversation.v1"
    @Published var chatMode:IslandChatMode = .gpt
    #if CODEX_ISLAND_CHECKS
    var previewGPT=false
    var showingGPT:Bool { (!previewOnly || previewGPT) && chatMode == .gpt }
    #else
    var showingGPT:Bool { !previewOnly && chatMode == .gpt }
    #endif
    @Published var expanded=false {didSet{if oldValue != expanded && !previewOnly && !displaySleeping {scheduleFallbackRefresh();if expanded {requestRefresh()}}}}
    @Published var compactHovered=false
    @Published var displaySleeping=false
    @Published var liveVoiceActive=false {didSet{if !previewOnly {recordChatState()}}}
    var pendingVoiceChats:[String:Conversation]=[:]
    @Published var creatingChat=false {didSet{if oldValue != creatingChat {scheduleFallbackRefresh()}}}
    var onRealtimeEvent:(([String:Any])->Void)?
    var onBackendLost:(()->Void)?
        @Published var draft="" { didSet { if !selected.isEmpty && !previewOnly { drafts[selected]=draft;UserDefaults.standard.set(drafts,forKey:"conversationDrafts") } } }
    @Published var notice=""
    @Published var sending=false {didSet{if oldValue != sending {scheduleFallbackRefresh()}}}
    @Published var sendingThreads=Set<String>()
    @Published var voiceOpen=false
    @Published var images:[ImageAttachment]=[]
    @Published var previewImage:ImageAttachment?
    @Published var quota:IslandQuotaSnapshot?
    var nextQuotaRead=Date.distantPast
    @Published var readingQuota=false
    var readingWidgetQuota=false
    #if CODEX_ISLAND_CHECKS
    var quotaWidgetForChecks:URL?
    var imageImportRootForChecks:URL?
    #endif
    @Published var imageImports=Set<String>()
    var importingImages:Bool {imageImports.contains(selected)}
    @Published var choosingImages=false
    @Published var choosingModel=false
    @Published var choosingConnection=false
    @Published var models:[ModelChoice]=[]
    @Published var modelSelections:[String:ModelChoice]=[:]
    @Published var effortSelections:[String:String]=[:]
    @Published var serviceTierSelections:[String:String]=[:]
    @Published var serverServiceTiers:[String:String]=[:]
    @Published var nativeMessages:[NativeQueuedMessage]=[]
    @Published var queueErrors:[String:String]=[:]
    @Published var queuePreviewID:String?
    @Published var queueActiveID:String?
    @Published var queueEditor:QueueEditSession?
    var selectedModel:ModelChoice? {guard let saved=modelSelections[selected] else{return nil};return models.first{$0.id==saved.id} ?? saved}
    var effectiveModel:ModelChoice? {selectedModel ?? models.first{$0.id==current?.model}}
    var availableEfforts:[ReasoningOption] {effectiveModel?.reasoningOptions ?? []}
    var selectedEffort:String? {guard let effort=effortSelections[selected],availableEfforts.contains(where:{$0.id==effort}) else{return nil};return effort}
    var followsOriginalModel:Bool {selectedModel==nil || selectedModel?.id==current?.model}
    var defaultEffort:String? {
        if followsOriginalModel,let current=current,!current.reasoningEffort.isEmpty {return current.reasoningEffort}
        return effectiveModel?.defaultReasoningEffort
    }
    var outgoingEffort:String? {selectedEffort ?? (selectedModel != nil ? defaultEffort:nil)}
    var defaultEffortLabel:String {let prefix=followsOriginalModel ? "跟随原对话":"模型默认";return prefix+(defaultEffort.map{"（"+ReasoningOption.name($0)+"）"} ?? "")}
    var modelLabel:String {
        let name=effectiveModel?.nativeName ?? "调整模型"
        return name+((selectedEffort ?? defaultEffort).map{" "+ReasoningOption.name($0)} ?? "")
    }
    func chooseModel(_ id:String){
        guard !sending else{return}
        if id.isEmpty {modelSelections.removeValue(forKey:selected);effortSelections.removeValue(forKey:selected);serviceTierSelections.removeValue(forKey:selected)}
        else if let model=models.first(where:{$0.id==id}) {modelSelections[selected]=model}
        if let effort=effortSelections[selected],!availableEfforts.contains(where:{$0.id==effort}) {effortSelections.removeValue(forKey:selected)}
        if serviceTierSelections[selected] != nil && selectedServiceTier == nil {serviceTierSelections.removeValue(forKey:selected)}
        persistServiceTiers()
        if !previewOnly,let data=try? JSONEncoder().encode(modelSelections) {UserDefaults.standard.set(data,forKey:"conversationModels.v1")}
        if !previewOnly {UserDefaults.standard.set(effortSelections,forKey:"conversationEfforts.v1")}
    }
    func chooseEffort(_ id:String){
        guard !sending else{return}
        if id.isEmpty {effortSelections.removeValue(forKey:selected)}
        else if availableEfforts.contains(where:{$0.id==id}) {effortSelections[selected]=id}
        if !previewOnly {UserDefaults.standard.set(effortSelections,forKey:"conversationEfforts.v1")}
    }
    var imageDrafts:[String:[ImageAttachment]]=[:]
    var canSend:Bool {current != nil && outboxReady && (previewOnly || backendReady) && !sending && !sendingThreads.contains(selected) && !permissionBusy.contains(selected) && !permissionUnverified.contains(selected) && !importingImages && (!draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || !images.isEmpty)}
    @Published var outbox:[PendingMessage]=[]
    @Published var preservedDrafts:[PreservedDraft]=[]
    @Published var justConfirmedFor:String?
    var recoverableDraft:PreservedDraft? {preservedDrafts.last{$0.threadID==selected && !$0.restored}}
    let outboxFile:OutboxFile
    @Published private(set) var outboxReady=true
    var queueUnavailableMessage:String {"待发队列暂不可读，草稿和原文件已保留。"}
    var pendingForCurrent:[PendingMessage] {outbox.filter{$0.threadID==selected && $0.state != .confirmed && $0.state != .cancelled}}
    var sendStatus:SendStatus? {SendStatus.make(items:outbox.filter{$0.threadID==selected},justConfirmed:justConfirmedFor==selected)}
    var activeCount:Int {chats.filter{$0.active && SessionReader.visibleRecently($0)}.count}
    var drafts:[String:String]=[:]
    var hidden:Set<String>=[]
    var current:Conversation? {chats.first{$0.id==selected}}
    private let reader=SessionReader();private let queue=DispatchQueue(label:"local.codexisland.reader",qos:.utility)
    private let nativeQueueReader=NativeQueueSnapshotCache()
    private let fallbackClock=IslandFallbackClock();private let refreshEpoch=IslandRefreshEpoch();private var busy=false;private var refreshPending=false
    private let fileMonitor=LocalFileMonitor()
    private var confirmationPaths=Set<String>()
    private var urgentRefreshPending=false
    private var refreshWork:DispatchWorkItem?
    private var chatIndexRetry:DispatchWorkItem?
    private var refreshDeadline=Date.distantFuture
    private var lastRefresh=Date.distantPast
    init(previewOnly:Bool=false,outboxFile:OutboxFile=OutboxFile()){self.outboxFile=outboxFile;self.previewOnly=previewOnly;sidebarExpansion=SidebarProjectExpansion(defaults:previewOnly ? nil:.standard);if previewOnly{loadingChats=false;return};if let data=UserDefaults.standard.data(forKey:"permissionRestore.v1"),let saved=try? JSONDecoder().decode([String:PermissionRestore].self,from:data){permissionRestores=saved};showsHistory=UserDefaults.standard.bool(forKey:"sidebarShowsHistory.v2");preferredChatID=UserDefaults.standard.string(forKey:Self.selectionKey) ?? "";models=ModelCatalog.load();serviceTierSelections=UserDefaults.standard.dictionary(forKey:"conversationServiceTiers.v1") as? [String:String] ?? [:];effortSelections=UserDefaults.standard.dictionary(forKey:"conversationEfforts.v1") as? [String:String] ?? [:];if let data=UserDefaults.standard.data(forKey:"conversationModels.v1"),let saved=try? JSONDecoder().decode([String:ModelChoice].self,from:data){modelSelections=saved};loadPendingOutbox(read:outboxFile.load);preservedDrafts=(try? DraftRecoveryFile().load()) ?? [];drafts=UserDefaults.standard.dictionary(forKey:"conversationDrafts") as? [String:String] ?? [:];if let data=UserDefaults.standard.data(forKey:"conversationImageDrafts"),let saved=try? JSONDecoder().decode([String:[ImageAttachment]].self,from:data){imageDrafts=saved};fileMonitor.onQuestionHint={[weak self] in self?.requestRefresh(questionHint:true)};fileMonitor.onChange={[weak self] path in guard let self else{return};self.requestRefresh(urgent:self.confirmationPaths.contains(path),indexOnly:path.hasSuffix(".sqlite") || path.hasSuffix(".sqlite-wal"))};configureBackground();refresh();scheduleFallbackRefresh() }
    #if CODEX_ISLAND_CHECKS
    convenience init(previewSidebar:DesktopSidebar){
        self.init(previewOnly:true)
        desktopSidebar=previewSidebar
    }
    #endif
    let backend=BackgroundConnection()
    let desktopActivity=DesktopActivity()
    private var sideActivities:[String:DesktopActivity]=[:]
    lazy var workspace=WorkspaceTabs(file:previewOnly ? nil:WorkspaceTabs.file)
    lazy var localPages=WorkspacePages(file:previewOnly ? nil:WorkspacePages.file)
    @Published var permissionRestores:[String:PermissionRestore]=[:]
    @Published var permissionStates:[String:ThreadPermissionState]=[:]
    @Published var permissionBusy=Set<String>()
    @Published var permissionUnverified=Set<String>()
    @Published var sideErrors:[String:String]=[:]
    @Published var creatingSideTabs=Set<UUID>()
    @Published var dictationOwner:String?

    func activity(for thread:String)->DesktopActivity {
        if let existing=sideActivities[thread] {return existing}
        let activity=DesktopActivity();sideActivities[thread]=activity;return activity
    }

    private var sideWatches:[String:Task<Void,Never>]=[:]
    private var sideWatchConnection:UUID?

    func updateSideActivityWatches() {
        let generation=backend.connectionIdentity
        if sideWatchConnection != generation {
            sideWatches.values.forEach{$0.cancel()}
            sideWatches.removeAll()
            sideWatchConnection=generation
        }
        let open=Set(workspace.group(selected).tabs.compactMap(\.thread))
        let active=workspace.sideThreads.intersection(chats.filter(\.active).map(\.id))
        let wanted=backend.supportsWorkspaceWrites && !displaySleeping ? open.union(active):[]
        for (id,task) in sideWatches where !wanted.contains(id) {
            task.cancel();sideWatches.removeValue(forKey:id)
        }
        for id in wanted where sideWatches[id]==nil {
            let activity=activity(for:id)
            let backend=backend
            sideWatches[id]=Task {await activity.watch(id,over:backend)}
        }
    }

    func feedWorkspaceActivity(_ event:[String:Any]) {
        if let params=event["params"] as? [String:Any],let thread=params["threadId"] as? String {
            sideActivities[thread]?.receive(event)
        }
    }
    @Published var quotaError=""
    @Published var backendReady=false
    @Published var backendLabel="后台直连待启用"
    @Published var liveRequests:[String:LiveQuestionRequest]=[:]
    @Published var parkedRequests:[String:LiveQuestionRequest]=[:]
    @Published var asyncQuestions:[IslandQuestion]=[]
    @Published var asyncReceipts=[String:Double]()
    var earlyAsyncReplies=[String:Double]()
    lazy var receiptCache=outboxFile.makeAsyncReceiptCache(persist:!previewOnly || outboxFile.url != OutboxFile().url)
    @Published var confirmationReceiptError=false
    @Published var unverifiedAsyncThreads=Set<String>()
    @Published var confirmationCompletion:TaskCompletionNotice?
    var confirmationConnectedAt:Double?
    @Published var confirmationTrackingError=false
    var compactThreadHealth:[String:CompactThreadHealth]=[:]
    @Published var compactThreadFailures:[String:CompactThreadHealth.Failure]=[:]
    var compactFailureReads:[String:UInt64]=[:]
    var backgroundStatusSequence:UInt64=0
    @Published var runtimeAttention:[String:IslandQuestion]=[:]
    var resolvedRequestKeys=Set<String>()
    var resolvedRequestOrder:[String]=[]
    var confirmationOrder:[String:Int]=[:]
    var confirmationSequence=0
    @Published var answeredQuestions=Set<String>()
    @Published var answeringQuestions=Set<String>()
    @Published var attentionQuestion:String?
    @Published var questionErrors:[String:String]=[:]
    var questionError:String {
        get {questionErrors[selected] ?? liveRequests.values.filter{$0.threadID==selected}.flatMap(\.questions).compactMap{questionErrors[$0.id]}.first ?? ""}
        set {questionErrors[selected]=newValue.isEmpty ? nil:newValue}
    }
    var seenQuestions=Set<String>()
    var subscribed=Set<String>()
    var preparedThreads=Set<String>()
    var preparingThreads:[String:[BackgroundConnection.Completion]]=[:]
    var startingQueues=Set<String>()
    var onQuestion:(()->Void)?
    var onCompletion:(([TaskCompletionNotice])->Void)?
    @Published var focusReadFailed=false
    var onConfirmationSnapshot:(()->Void)?
    private var completionTracker=CompletionTracker()
    @Published var showsHistory=false
    func toggleHistory(){showsHistory.toggle();if !previewOnly {UserDefaults.standard.set(showsHistory,forKey:"sidebarShowsHistory.v2")};refreshSidebarMembership();refresh()}
    var emptyChatLabel:String {
        if loadingChats {return "正在加载对话…"}
        if !chatLoadError.isEmpty {return chatLoadError}
        if !previewOnly {return "暂无未归档的聊天。"}
        return showsHistory ? "暂无未归档的历史聊天。" : "最近 10 分钟没有新活动，历史聊天仍可查看。"
    }
    var sidebarChats:[Conversation] {sidebarChats(at:Date())}
    func sidebarChats(at now:Date)->[Conversation] {previewOnly ? chats.filter{showsHistory || SessionReader.visibleRecently($0,now:now)}:chats}
    var sidebarLabel:String {showsHistory ? "历史聊天":"最近 10 分钟"}
    func refreshSidebarMembership(now:Date=Date()) {
        let ids=sidebarChats(at:now).map(\.id)
        guard ids != sidebarMembership else{return}
        objectWillChange.send();sidebarMembership=ids
    }
    func refreshSidebarSelection(preferredID:String,now:Date=Date()) {
        let listed=sidebarChats(at:now)
        guard !listed.contains(where:{$0.id==selected}) else{return}
        let next=listed.first(where:{$0.id==preferredID})?.id ?? listed.first?.id ?? ""
        // An empty window is already settled. Re-selecting "" would request
        // another refresh indefinitely instead of waiting for the normal poll.
        guard next != selected else{return}
        choose(next)
    }
    func requestRefresh(urgent:Bool=true,indexOnly:Bool=false,questionHint:Bool=false){
        guard !previewOnly,!displaySleeping else{return}
        if urgent && busy {urgentRefreshPending=true;refreshPending=true;return}
        // Coalesce index churn while collapsed. Direct session events still preempt it.
        let interval:Double = expanded ? 0.25 : (indexOnly ? 4 : 2)
        let delay=urgent ? (questionHint ? 0.008:0.06):max(0.08,interval-Date().timeIntervalSince(lastRefresh))
        let deadline=Date().addingTimeInterval(delay)
        guard refreshWork==nil || deadline<refreshDeadline else{return}
        refreshWork?.cancel();refreshDeadline=deadline
        let epoch=refreshEpoch.capture()
        let work=DispatchWorkItem{[weak self] in
            guard let self,self.refreshEpoch.matches(epoch),!self.displaySleeping else{return}
            self.refresh()
        };refreshWork=work
        DispatchQueue.main.asyncAfter(deadline:.now()+delay,execute:work)
    }
    // Local file notifications drive ordinary updates. This only catches missed events
    // and refreshes the quota/connection. No repeating wakeup during screen sleep.
    func scheduleFallbackRefresh(){
        guard !previewOnly,!displaySleeping else{fallbackClock.stop();return}
        let active=expanded || workingCount>0 || questionCount>0 || sending || creatingChat
        // The scheduler keeps the same deadline during index/transcript churn.
        fallbackClock.schedule(interval:IslandIdlePowerPolicy.storeFallbackInterval(active:active)){[weak self] in
            guard let self else{return};self.refresh();self.scheduleFallbackRefresh()
        }
    }
    func setDisplaySleeping(_ sleeping:Bool){
        guard displaySleeping != sleeping else{return};refreshEpoch.advance();displaySleeping=sleeping
        if sleeping {
            fallbackClock.stop();refreshWork?.cancel();refreshWork=nil;refreshDeadline = .distantFuture
            chatIndexRetry?.cancel();chatIndexRetry=nil;refreshPending=false;urgentRefreshPending=false
            confirmationCompletion=nil;fileMonitor.stop();backend.suspend()
        }
        else {nextQuotaRead = .distantPast;backend.resumeAfterWake();refresh();scheduleFallbackRefresh()}
    }
    private func watchLocalChanges(){
        let root=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        var paths=Set([root.path,root.appendingPathComponent(".codex-global-state.json").path])
        for name in ["state_5.sqlite",".codex-global-state.sqlite","thread_history_1.sqlite","queue_1.sqlite"] {
            paths.insert(root.appendingPathComponent(name).path);paths.insert(root.appendingPathComponent(name+"-wal").path)
        }
        let confirmationThreads=Set(asyncQuestions.map(\.threadID))
        for chat in chats where chat.active || chat.id==selected || workspace.sideThreads.contains(chat.id) || confirmationThreads.contains(chat.id) {
            guard !chat.path.isEmpty else{continue}
            paths.insert(chat.path);paths.insert(URL(fileURLWithPath:chat.path).deletingLastPathComponent().path)
        }
        confirmationPaths=Set(chats.filter{confirmationThreads.contains($0.id)}.map(\.path))
        fileMonitor.update(paths)
    }
    func loadPendingOutbox(read:()throws->[PendingMessage]) {
        do {
            let loaded=try read()
            if loaded != outbox {outbox=loaded}
            if !outboxReady {outboxReady=true}
        } catch {
            if outboxReady {outboxReady=false}
        }
    }
    func applyAsyncQuestions(_ snapshot:AsyncQuestionSnapshot){
        if confirmationTrackingError != snapshot.trackingError {confirmationTrackingError=snapshot.trackingError}
        receiptCache.refresh()
        if !receiptCache.ready && !confirmationReceiptError {confirmationReceiptError=true}
        let asynchronous=snapshot.pending+asyncQuestions.filter{snapshot.unreadableThreads.contains($0.threadID)}
        if unverifiedAsyncThreads != snapshot.unreadableThreads {unverifiedAsyncThreads=snapshot.unreadableThreads}
        if asyncQuestions != asynchronous {
            let removed=Set(asyncQuestions.map(\.id)).subtracting(asynchronous.map(\.id))
            answeringQuestions.subtract(removed)
            for id in removed {
                questionErrors[id]=nil
                if asyncReceipts.removeValue(forKey:id) != nil {
                    answeredQuestions.insert(id)
                    try? receiptCache.set(id,nil)
                    traceQuestion("record_matched",id)
                }
            }
            asyncQuestions=asynchronous
        }
        // Readiness can recover even when the incoming question list is identical.
        for question in asynchronous where asyncReceipts[question.id]==nil && !answeredQuestions.contains(question.id) {
            let item=answerOutboxItem(question)
            if item?.state == .confirmed {answeredQuestions.insert(question.id);continue}
            // The outbox is saved before the short-lived UI receipt.
            let direct=item?.state == .sending && item?.transport=="app-server" && item?.nativeQueueID==nil
            if let time=receiptCache.time(question.id) ?? (direct ? item?.dispatchedAt:nil) {
                acceptAsyncReply(question,at:time,restored:true)
            } else if let time=earlyAsyncReplies.removeValue(forKey:question.id),time>=question.timestamp {
                acceptAsyncReply(question,at:time)
            }
        }
        let receiptError = !receiptCache.ready
        if confirmationReceiptError != receiptError {confirmationReceiptError=receiptError}
    }
    @discardableResult func applyChatIndexReadResult(succeeded:Bool,error:SessionReader.IndexReadError?=nil)->Bool {
        chatIndexReadError=succeeded ? nil:error
        if succeeded {
            if !chatLoadError.isEmpty {chatLoadError=""}
            if chatIndexReadState != .ready {chatIndexReadState = .ready}
            if loadingChats {loadingChats=false}
            return false
        }
        if chatIndexReadState == .ready {
            chatIndexReadState = .retrying
            return true
        }
        if chatIndexReadState != .failed {chatIndexReadState = .failed}
        let message="暂时无法读取对话，正在重试…"
        if chatLoadError != message {chatLoadError=message}
        if loadingChats {loadingChats=false}
        return false
    }
    private func finishObsoleteRefresh(){
        busy=false;refreshPending=false;urgentRefreshPending=false
        // A new wake gets one fresh snapshot (including durable receipts).
        if !displaySleeping {requestRefresh(urgent:true)}
    }
    func refresh(){
        guard !previewOnly,!displaySleeping,chatIndexRetry==nil else{return}
        if !outboxReady {loadPendingOutbox(read:outboxFile.load)}
        refreshWork?.cancel();refreshWork=nil;refreshDeadline = .distantFuture
        refreshSidebarMembership()
        backend.connectIfEnabled();refreshQuota()
        guard !busy else{refreshPending=true;return};busy=true;lastRefresh=Date()
        let preferred=selected.isEmpty ? preferredChatID:selected
        let retained=Set(drafts.filter{!$0.value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty}.keys)
            .union(imageDrafts.filter{!$0.value.isEmpty && !$0.key.hasPrefix("side:")}.keys)
            .union(outbox.filter{$0.state != .confirmed && $0.state != .cancelled}.map(\.threadID))
            .union(workspace.sideThreads)
        let hiddenIDs=hidden,includeOlder=showsHistory,connectedSince=confirmationConnectedAt
        let snapshotReady=onConfirmationSnapshot,epoch=refreshEpoch.capture()
        queue.async{[weak self] in
            guard let self=self else{return}
            guard self.refreshEpoch.matches(epoch) else {
                DispatchQueue.main.async {[weak self] in self?.finishObsoleteRefresh()};return
            }
            let result=autoreleasepool { Result { () -> ([Conversation],NativeQueueSnapshot?,DesktopSidebar,AsyncQuestionSnapshot) in
                let snapshot=try? self.nativeQueueReader.load()
                let queueIDs=Set(snapshot?.messages.map(\.threadID) ?? [])
                let chats=try self.reader.load(preferredID:preferred,retainedIDs:retained.union(queueIDs),hiddenIDs:hiddenIDs,lazyHistory:true,projectSidebar:true,confirmationTracking:true,connectedSince:connectedSince)
                return (chats,snapshot,self.reader.desktopSidebar,self.reader.asyncQuestionSnapshot)
            }}
            DispatchQueue.main.async {
                guard self.refreshEpoch.matches(epoch),!self.displaySleeping else{self.finishObsoleteRefresh();return}
                self.busy=false
                switch result {
                case .success(let values):
                    guard self.showsHistory==includeOlder else{self.refresh();return}
                    if self.firstLoadMs==nil {self.firstLoadMs=Int(Date().timeIntervalSince(self.launchedAt)*1000)}
                    if self.desktopSidebar != values.2 {self.desktopSidebar=values.2}
                    let chats=self.mergeVoiceChats(values.0).filter{!self.hidden.contains($0.id)}
                    if self.chats != chats {self.chats=chats}
                    // A disk read begun before a disconnect cannot re-enable
                    // replies on a new connection. The fresh refresh follows.
                    if connectedSince==self.confirmationConnectedAt {self.applyAsyncQuestions(values.3)}
                    self.applyChatIndexReadResult(succeeded:true)
                    self.refreshSidebarMembership()
                    self.finishHistoryLoads(chats)
                    if let snapshot=values.1,self.nativeMessages != snapshot.messages {self.nativeMessages=snapshot.messages}
                    self.confirmReceipts(values.0,nativeQueue:values.1)
                    self.refreshSidebarSelection(preferredID:preferred)
                    self.subscribeVisible();self.announceQuestions()
                    let notices=self.completionTracker.observe(values.0).filter{!self.hidden.contains($0.threadID)}
                    if let last=notices.last {
                        self.confirmationCompletion=last
                        DispatchQueue.main.asyncAfter(deadline:.now()+8){[weak self] in
                            if let self,self.refreshEpoch.matches(epoch),!self.displaySleeping,self.confirmationCompletion==last {self.confirmationCompletion=nil}
                        }
                        self.onCompletion?(notices)
                    }
                    if connectedSince==self.confirmationConnectedAt {snapshotReady?()}
                case .failure(let error):
                    if self.applyChatIndexReadResult(succeeded:false,error:error as? SessionReader.IndexReadError) {
                        // Back off once without blocking the UI or replacing the last good list.
                        let retry=DispatchWorkItem{[weak self] in
                            guard let self,self.refreshEpoch.matches(epoch),!self.displaySleeping else{return}
                            self.chatIndexRetry=nil
                            // This fresh read also covers requests queued during the failed attempt.
                            self.refreshPending=false;self.urgentRefreshPending=false
                            self.refresh()
                        }
                        self.chatIndexRetry=retry
                        DispatchQueue.main.asyncAfter(deadline:.now()+0.25,execute:retry)
                    } else if !self.loadingEarlier.isEmpty {self.loadingEarlier=[]}
                }
                if !self.displaySleeping {self.watchLocalChanges();self.scheduleFallbackRefresh()}
                self.recordChatState()
                // Events arriving during disk reads must not wait for the next
                // two-second poll. Coalesce them into one fresh snapshot.
                if self.refreshPending,self.chatIndexRetry==nil {
                    let urgent=self.urgentRefreshPending
                    self.refreshPending=false;self.urgentRefreshPending=false
                    self.requestRefresh(urgent:urgent)
                }
            }
        }
    }
    private func recordChatState(){
        let now=Date()
        var value:[String:Any]=["pid":ProcessInfo.processInfo.processIdentifier,"selected":selected,"loading":loadingChats,"backendReady":backendReady,"connectionPhase":backend.connectionPhase,"readError":chatIndexReadState != .ready || chatReadFailureVisible,"voiceActive":liveVoiceActive,
            "recentWindowSeconds":SessionReader.recentWindow,"sidebarIDs":sidebarChats(at:now).map(\.id),
            "compactFaceState":compactFaceState.rawValue,"compactSignal":compactSignal.code,"compactFailureSources":compactFailureSources,
            "chatIndexRead":chatIndexReadState.rawValue,
            "workingCount":workingCount,"pendingQuestionCount":questionCount,
            "chats":chats.filter{$0.active || $0.id==selected || SessionReader.visibleRecently($0,now:now)}.map{["id":$0.id,"lineCount":$0.lines.count,"active":$0.active,"continued":!SessionReader.visibleToday($0,now:now),"recent":SessionReader.visibleRecently($0,now:now),"latestActivityAt":$0.latestActivityAt] as [String:Any]}]
        value["dictationPreflightAtLaunch"]=dictationPreflight
        if let failure=chatIndexReadError {
            value["chatIndexFailedStep"]=failure.step.rawValue
            value["chatIndexSQLiteCode"]=Int(failure.code)
        }
        if let quota,quota.remaining(at:now) != nil {value["quotaFetchedAt"]=quota.fetchedAt.timeIntervalSince1970}
        if let ms=firstLoadMs {value["firstLoadMs"]=ms}
        guard let fingerprint=try? JSONSerialization.data(withJSONObject:value,options:.sortedKeys),fingerprint != chatStateFingerprint else{return}
        value["checkedAt"]=Date().timeIntervalSince1970
        let url=BackgroundConnection.activationURL.deletingLastPathComponent().appendingPathComponent("session-state.json")
        if let data=try? JSONSerialization.data(withJSONObject:value,options:.sortedKeys),
           (try? data.write(to:url,options:.atomic)) != nil {
            chatStateFingerprint=fingerprint
            try? FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
        }
    }
    func finishHistoryLoads(_ chats:[Conversation]) {
        guard !loadingEarlier.isEmpty else{return}
        let pending=loadingEarlier.filter { id in
            guard let chat=chats.first(where:{$0.id==id}) else{return false}
            return chat.historyLimit < (requestedHistoryLimits[id] ?? 24) && chat.hasEarlierMessages
        }
        if pending != loadingEarlier {loadingEarlier=pending}
    }
    func loadEarlierHistory(){if let current {loadEarlierHistory(current)}}
    func loadEarlierHistory(_ chat:Conversation){
        guard !previewOnly,chat.hasEarlierMessages,!loadingEarlier.contains(chat.id) else{return}
        let id=chat.id;loadingEarlier.insert(id);requestedHistoryLimits[id]=chat.historyLimit+24
        queue.async{[weak self] in
            guard let self=self else{return};self.reader.increaseHistoryLimit(id)
            DispatchQueue.main.async{self.refresh()}
        }
    }
    let sendLatency=SendLatency()
    func registerVoiceChat(_ thread:[String:Any]) {
        guard let id=thread["id"] as? String,let path=thread["path"] as? String else{return}
        registerPendingChat(id:id,path:path,directory:FileManager.default.homeDirectoryForCurrentUser.path,voice:true)
    }
    func registerPendingChat(id:String,path:String,project:DesktopSidebar.Project?=nil,directory:String,voice:Bool=false) {
        var chat=Conversation(id:id,title:"新聊天",path:path,updated:Date().timeIntervalSince1970)
        chat.project=project?.name ?? "普通聊天"
        chat.projectID=project?.id ?? ""
        chat.projectDirectory=SidebarProject.directory(directory)
        chat.workingDirectory=directory
        chat.state=voice ? "语音通话中":"待发送"
        pendingVoiceChats[id]=chat
        if let index=chats.firstIndex(where:{$0.id==id}) {
            if !voice {chats[index]=chat}
        } else {
            chats.insert(chat,at:0)
        }
    }
    func mergeVoiceChats(_ loaded:[Conversation])->[Conversation] {
        guard !pendingVoiceChats.isEmpty else{return loaded}
        let materialized=Set(loaded.filter{pendingVoiceChats[$0.id] != nil && FileManager.default.fileExists(atPath:$0.path)}.map(\.id))
        pendingVoiceChats=pendingVoiceChats.filter{!materialized.contains($0.key)}
        return Array(pendingVoiceChats.values).sorted{$0.updated>$1.updated}+loaded.filter{pendingVoiceChats[$0.id]==nil}
    }
    func updateVoiceChat(_ id:String,text:String) {
        guard !text.isEmpty,var chat=pendingVoiceChats[id] else{return}
        chat.title=String(text.prefix(32));pendingVoiceChats[id]=chat
        if let index=chats.firstIndex(where:{$0.id==id}) {chats[index]=chat}
    }
    func finishVoiceChat(_ id:String,hadSpeech:Bool) {
        if !hadSpeech,let chat=pendingVoiceChats[id],!FileManager.default.fileExists(atPath:chat.path) {
            pendingVoiceChats.removeValue(forKey:id);chats.removeAll{$0.id==id}
        }
    }
    func enqueue(voiceFinalizationMs:Double?=nil){
        guard !previewOnly else{return}
        guard !sending else {notice="上一条消息正在提交，当前草稿已保留。";return}
        guard outboxReady else {notice="队列文件读取失败，暂不覆盖；草稿已保留。";return}
        guard let chat=current,canSend else{return}
        let item=PendingMessage(threadID:chat.id,text:draft,images:images.isEmpty ? nil:images,model:selectedModel,reasoningEffort:outgoingEffort,serviceTier:outgoingServiceTier)
        if enqueueShared(item,voiceFinalizationMs:voiceFinalizationMs) {
            draft="";images=[];imageDrafts[selected]=[];saveImageDrafts()
        }
    }

    @discardableResult func enqueueShared(_ item:PendingMessage,voiceFinalizationMs:Double?=nil)->Bool {
        guard !previewOnly,backendReady,outboxReady,!sendingThreads.contains(item.threadID),
              !permissionBusy.contains(item.threadID),!permissionUnverified.contains(item.threadID) else{return false}
        sendLatency.begin(item.id);sendLatency.voiceFinalization(item.id,milliseconds:voiceFinalizationMs)
        do {
            try outboxFile.save(outbox+[item]);outbox.append(item)
            handoff(item.id);sendLatency.mark(item.id,"localFeedbackMs");return true
        } catch {
            sendLatency.finish(item.id,accepted:false)
            if selected==item.threadID {notice="队列保存失败，草稿已保留。"}
            else {sideErrors[item.threadID]="队列保存失败，草稿已保留。"}
            return false
        }
    }

    func handoff(_ id:String){
        guard !previewOnly,backendReady,outboxReady,let item=outbox.first(where:{$0.id==id && $0.state == .local}),
              !sendingThreads.contains(item.threadID),!permissionBusy.contains(item.threadID),!permissionUnverified.contains(item.threadID),let chat=chats.first(where:{$0.id==item.threadID}) ?? QuickIdeaDraft.load()?.conversation(for:item.threadID) else{return}
        if !chats.contains(where:{$0.id==chat.id}) {chats.insert(chat,at:0)}
        var next=outbox
        guard let index=next.firstIndex(where:{$0.id==id}) else{return}
        next[index].state = .sending;next[index].lastError=nil;next[index].transport="app-server"
        do {try outboxFile.save(next);outbox=next} catch {notice="待发状态无法保存，消息已保留。";return}
        sendBackground(item,chat:chat)
    }

    func retry(_ id:String){
        guard let item=outbox.first(where:{$0.id==id}) else{return}
        if let answer=ConversationTimeline.answers(item.text).first,let qid=answer["questionItemId"] {
            guard let question=currentQuestions.first(where:{$0.wireID==qid && $0.threadID==item.threadID}) else{notice="这个确认已结束，无需再次提交";return}
            answerQuestion(question,answer:answer["answer"] ?? "");return
        }
        if item.nativeQueueID != nil {queuedAction(id,action:.retry)} else {handoff(id)}
    }
    func queuedAction(_ id:String,action:QueuedAction){
        guard !previewOnly,backendReady,!sending,let item=outbox.first(where:{$0.id==id && $0.state == .queued}) else{return}
        backgroundQueueAction(item,action:action)
    }
    func recoverDraft(){
        guard let saved=recoverableDraft else{return}
        guard draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,images.isEmpty else{notice="输入框里还有内容，先发送或清空后再取回原草稿。";return}
        // Persist the recovered text before retiring its recovery marker.
        draft=saved.text
        var next=preservedDrafts
        if let index=next.firstIndex(where:{$0.id==saved.id}) {next[index].restored=true}
        do {try DraftRecoveryFile().save(next);preservedDrafts=next;notice="已取回原窗口草稿，尚未发送。"}
        catch {notice="原草稿已放入输入框，备份仍保留。"}
    }
    func cancelPending(_ id:String){
        guard outboxReady,let i=outbox.firstIndex(where:{$0.id==id}),outbox[i].canCancelLocally else{return}
        var next=outbox
        next[i].state = .cancelled
        do {try outboxFile.save(next);outbox=next} catch {notice="未能保存队列变更。"}
    }
    func confirmReceipts(_ chats:[Conversation],nativeQueue:NativeQueueSnapshot?=nil){
        guard outboxReady else{return}
        let receipts=OutboxFile.reconcile(outbox,chats:chats)
        let next=nativeQueue?.reconcile(receipts) ?? receipts
        guard next != outbox else{return}
        let newlyConfirmed=next.filter{item in item.state == .confirmed && outbox.contains{$0.id==item.id && $0.state != .confirmed}}
        do {
            try outboxFile.save(next);outbox=next
            if let item=newlyConfirmed.last {
                justConfirmedFor=item.threadID;notice=""
                DispatchQueue.main.asyncAfter(deadline:.now()+8){[weak self] in if self?.justConfirmedFor==item.threadID {self?.justConfirmedFor=nil}}
            }
        } catch {notice="发送回执保存失败。"}
    }
    func choose(_ id:String){drafts[selected]=draft;selected=id;if !id.isEmpty {preferredChatID=id;if !previewOnly {UserDefaults.standard.set(id,forKey:Self.selectionKey)}};draft=drafts[id] ?? "";images=imageDrafts[id] ?? [];notice="";justConfirmedFor=nil;subscribeVisible();if !previewOnly {refresh()}}
    func appendVoiceDraft(_ text:String,thread:String){
        guard !thread.isEmpty,!text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else{return}
        let merged=VoiceSession.merging(draft:selected==thread ? draft:(drafts[thread] ?? ""),transcript:text)
        drafts[thread]=merged
        if selected==thread {draft=merged}
        else if !previewOnly {UserDefaults.standard.set(drafts,forKey:"conversationDrafts")}
    }
    func hide(_ id:String){hidden.insert(id);chats.removeAll{$0.id==id};if selected==id {choose(chats.first?.id ?? "")}}
    func openOriginal(){guard let c=current else{return};openOriginal(threadID:c.id)}
    func openOriginal(threadID:String){
        guard let url=Self.originalChatURL(threadID:threadID) else{return}
        NSWorkspace.shared.open(url)
    }
    static func originalChatURL(threadID:String)->URL? {
        guard !threadID.isEmpty else{return nil}
        var parts=URLComponents();parts.scheme="codex";parts.host="threads";parts.path="/"+threadID
        return parts.url
    }
}
