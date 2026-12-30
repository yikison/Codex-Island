import Foundation
import ImageIO
import CryptoKit

// Rollouts contain inline images after the server accepts a message. Materialize
// them locally once, then retain only paths in the timeline and SwiftUI state.
enum HistoryImages {
    static let folder=ImageAttachment.folder.appendingPathComponent("History",isDirectory:true)
    static func path(_ part:[String:Any],root:URL=folder)->String? {
        let type=part["type"] as? String ?? ""
        if ["local_image","localImage"].contains(type) {return part["path"] as? String}
        guard ["image","input_image","image_url"].contains(type),
              let address=part["image_url"] as? String ?? (part["image_url"] as? [String:Any])?["url"] as? String ?? part["url"] as? String else{return nil}
        if address.hasPrefix("file:"),let url=URL(string:address),url.isFileURL {return url.path}
        // Never fetch remote images or forward private conversation attachments.
        guard address.hasPrefix("data:image/"),address.utf8.count<=28*1024*1024,
              let comma=address.firstIndex(of:","),address[..<comma].hasSuffix(";base64") else{return nil}
        // Hash the same complete URL without copying contiguous UTF-8 on cache hits.
        let digest=address.utf8.withContiguousStorageIfAvailable { buffer in
            var hash=SHA256()
            hash.update(bufferPointer:UnsafeRawBufferPointer(buffer))
            return hash.finalize()
        } ?? SHA256.hash(data:Data(address.utf8))
        let key=digest.map{String(format:"%02x",$0)}.joined()
        let url=root.appendingPathComponent(key+".image")
        if FileManager.default.fileExists(atPath:url.path) {return url.path}
        guard let bytes=Data(base64Encoded:String(address[address.index(after:comma)...])),bytes.count<=20*1024*1024,
              let source=CGImageSourceCreateWithData(bytes as CFData,[kCGImageSourceShouldCache:false] as CFDictionary),CGImageSourceGetCount(source)>0,
              let props=CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
              let width=props[kCGImagePropertyPixelWidth] as? Int,let height=props[kCGImagePropertyPixelHeight] as? Int,
              width>0,height>0,Double(width)*Double(height)<=80_000_000 else{return nil}
        do {
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            try bytes.write(to:url,options:.atomic)
            try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
            return url.path
        } catch {return nil}
    }
    static func compact(_ parts:[[String:Any]])->[[String:Any]] {
        parts.compactMap {part in
            if let path=path(part) {return ["type":"local_image","path":path]}
            if part["text"] is String {return part}
            return nil
        }
    }
}
