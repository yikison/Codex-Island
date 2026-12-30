import Foundation
import CryptoKit

// Only the gap between an accepted reply and its canonical rollout record.
// Persist a scoped digest and time, never a second copy of the answer.
struct AsyncReceiptCache {
    private enum Change {case save(Double),remove}
    private let url:URL?
    private let writeOptions:Data.WritingOptions
    private var times:[String:Double]=[:]
    private var pending:[String:Change]=[:]
    private(set) var ready=false

    init(url:URL?,writeOptions:Data.WritingOptions=[.atomic,.completeFileProtectionUnlessOpen]) {
        self.url=url;self.writeOptions=writeOptions
        refresh()
    }

    private func key(_ id:String)->String {Data(SHA256.hash(data:Data(id.utf8))).base64EncodedString()}
    func time(_ id:String)->Double? {
        let digest=key(id)
        switch pending[digest] {
        case .save(let time):return time
        case .remove:return nil
        case nil:return times[digest]
        }
    }

    mutating func refresh() {try? reconcile()}

    mutating func set(_ id:String,_ time:Double?)throws {
        pending[key(id)]=time.map(Change.save) ?? .remove
        try reconcile()
    }

    private mutating func reconcile()throws {
        ready=false
        if let url {
            do {
                let stored=try JSONDecoder().decode([String:Double].self,from:Data(contentsOf:url))
                // Only the canonical encoding produced by key(_:) can lock a card.
                guard stored.keys.allSatisfy({digest in
                    guard digest.utf8.count==44,let bytes=Data(base64Encoded:digest),
                          bytes.count==SHA256.Digest.byteCount else{return false}
                    return bytes.base64EncodedString()==digest
                }) else{throw CocoaError(.fileReadCorruptFile)}
                times=stored
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {times=[:]}
        }
        if !pending.isEmpty {
            // Apply only queued changes to a verified baseline. In particular,
            // a failed read must never turn a removal or addition into a rewrite.
            var next=times
            for (digest,change) in pending {
                switch change {
                case .save(let time):next[digest]=time
                case .remove:next.removeValue(forKey:digest)
                }
            }
            if let url,next != times {
                try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
                try JSONEncoder().encode(next).write(to:url,options:writeOptions)
                try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
            }
            times=next;pending.removeAll()
        }
        ready=true
    }
}

extension IslandStore {
    // Accepted is a UI lock, never an outbox delivery receipt. A missing
    // rollout must become visible for inspection, without enabling a retry.
    static let asyncReceiptGrace:TimeInterval=30
    func acceptAsyncReply(_ question:IslandQuestion,at time:Double=Date().timeIntervalSince1970,restored:Bool=false) {
        let id=question.id
        guard question.requestID==nil,asyncQuestions.contains(question),asyncReceipts[id]==nil else{return}
        asyncReceipts[id]=time
        if !restored {
            do {try receiptCache.set(id,time)}
            catch {questionErrors[id]="回执暂时无法保存，请在原对话核对，勿重复提交"}
            if !receiptCache.ready && !confirmationReceiptError {confirmationReceiptError=true}
        }
        if attentionQuestion==id {attentionQuestion=nil}
        let delay=max(0,min(Self.asyncReceiptGrace,Self.asyncReceiptGrace+time-Date().timeIntervalSince1970))
        DispatchQueue.main.asyncAfter(deadline:.now()+delay){[weak self] in
            guard let self,self.asyncReceipts[id]==time else{return}
            self.questionErrors[id]="后台已受理，原对话记录待核对，请勿重复提交"
            self.traceQuestion("receipt_pending",id)
            self.requestRefresh()
        }
    }
    func awaitingAsyncRecord(_ question:IslandQuestion)->Bool {
        guard let time=asyncReceipts[question.id] else{return false}
        let age=Date().timeIntervalSince1970-time
        return age>=0 && age<Self.asyncReceiptGrace && questionErrors[question.id]==nil
    }
    func alreadyAnswered(_ text:String,thread:String)->Bool {
        ConversationTimeline.answers(text).contains{answer in
            guard let wire=answer["questionItemId"] else{return false}
            let id=AsyncQuestionLog.scopedID(wire,thread:thread)
            return asyncReceipts[id] != nil || answeredQuestions.contains(id) || receiptCache.time(id) != nil ||
                chats.first{$0.id==thread}?.lines.contains{line in
                    line.role=="user" && ConversationTimeline.answers(line.text).contains{$0["questionItemId"]==wire}
                }==true
        }
    }
    func observeAsyncReply(thread:String,ids:[String]) {
        let now=Date().timeIntervalSince1970
        for wire in Set(ids) {
            let id=AsyncQuestionLog.scopedID(wire,thread:thread)
            guard asyncReceipts[id]==nil,!answeredQuestions.contains(id) else{continue}
            // A userMessage can precede an in-flight disk snapshot of the
            // question. Match only after its normal ownership checks pass.
            guard let q=asyncQuestions.first(where:{$0.id==id && $0.threadID==thread && $0.wireID==wire}) else{
                earlyAsyncReplies=earlyAsyncReplies.filter{now-$0.value<Self.asyncReceiptGrace}
                if earlyAsyncReplies.count<128 {earlyAsyncReplies[id]=now}
                continue
            }
            questionErrors[id]=nil
            acceptAsyncReply(q)
            traceQuestion("user_message",id)
        }
    }
}
