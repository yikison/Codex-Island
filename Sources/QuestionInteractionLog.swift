import Foundation
import CryptoKit

// A bounded local trace of control states. Never records answers, question
// text, chat titles, attachments or account identifiers.
enum QuestionInteractionLog {
    private static let queue=DispatchQueue(label:"local.codexisland.question-diagnostics",qos:.utility)
    static func record(_ stage:String,questionID:String) {
        let key=SHA256.hash(data:Data(questionID.utf8)).prefix(8).map{String(format:"%02x",$0)}.joined()
        let row:[String:Any]=["at":Date().timeIntervalSince1970,"stage":stage,"question":key]
        queue.async {
            let url=BackgroundConnection.activationURL.deletingLastPathComponent().appendingPathComponent("question-events.json")
            var rows=((try? Data(contentsOf:url)).flatMap{try? JSONSerialization.jsonObject(with:$0)} as? [[String:Any]]) ?? []
            rows.append(row);rows=Array(rows.suffix(120))
            if let data=try? JSONSerialization.data(withJSONObject:rows,options:.sortedKeys) {
                try? data.write(to:url,options:.atomic)
                try? FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
            }
        }
    }
}

extension IslandStore {
    func traceQuestion(_ stage:String,_ id:String){if !previewOnly {QuestionInteractionLog.record(stage,questionID:id)}}
    func waitForLiveAnswer(_ request:LiveQuestionRequest) {
        let key=request.key
        DispatchQueue.main.asyncAfter(deadline:.now()+15){[weak self] in
            guard let self=self,self.liveRequests[key] != nil,request.questions.contains(where:{self.answeringQuestions.contains($0.id)}) else{return}
            for q in request.questions {self.questionErrors[q.id]="尚未收到确认，可在主窗口核对；请勿重复提交"}
            self.traceQuestion("receipt_pending",request.questions.first?.id ?? key)
        }
    }
}
