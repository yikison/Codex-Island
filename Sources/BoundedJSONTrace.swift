import Foundation

// The calling journal owns its original serial queue, privacy-filtered row,
// filename, retention count and file-protection option. No new work is scheduled.
enum BoundedJSONTrace {
    static func append(_ row:[String:Any],to file:URL,limit:Int,options:Data.WritingOptions = .atomic) {
        var rows=((try? Data(contentsOf:file)).flatMap{try? JSONSerialization.jsonObject(with:$0)} as? [[String:Any]]) ?? []
        rows.append(row)
        guard let bytes=try? JSONSerialization.data(withJSONObject:Array(rows.suffix(limit)),options:.sortedKeys) else{return}
        try? bytes.write(to:file,options:options)
        try? FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
    }
}
