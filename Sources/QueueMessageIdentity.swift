import Foundation

enum QueuedAction {case steer,retry,cancel}

enum QueueMessageIdentity {
    static func sameDraft(_ lhs:String,_ rhs:String)->Bool {
        func clean(_ value:String)->String {
            value.replacingOccurrences(of:"\r\n",with:"\n").trimmingCharacters(in:.whitespacesAndNewlines)
        }
        return clean(lhs)==clean(rhs)
    }
}
