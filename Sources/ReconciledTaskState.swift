import Foundation

// Read-only overlay for turns whose interruption was confirmed outside the
// rollout (for example after the original runtime exited without a final event).
// Match the exact start, never just a thread ID: resuming must count normally.
struct ReconciledTaskState: Decodable {
    var interruptedStarts:[String:Double]
    static let url=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/CodexIsland/reconciled-task-state.json")
    static func load(from url:URL)->Self {
        guard let data=try? Data(contentsOf:url),let value=try? JSONDecoder().decode(Self.self,from:data) else{return Self(interruptedStarts:[:])}
        return value
    }
    func apply(_ original:Conversation)->Conversation {
        guard original.active,let start=interruptedStarts[original.id],start.isFinite,start>0,
              original.startedAt==start else{return original}
        var chat=original
        chat.active=false;chat.state="已停止";chat.progress=chat.state
        // No completion timestamp was observed. Do not invent a completion,
        // elapsed duration or a new activity timestamp for this recovery.
        chat.finishedAt=0
        return chat
    }
}
