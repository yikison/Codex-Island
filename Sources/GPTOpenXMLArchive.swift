import Foundation
import zlib

/// Reads bounded OPC package members into memory. No member is extracted to disk.
struct GPTOpenXMLArchive {
    private struct Member {
        let method:Int
        let checksum:UInt32
        let size:Int
        let header:Int
        let bytes:Range<Int>
    }

    static let damaged=PlanError("Office 文件包已损坏或格式不受支持。")
    private static let invalidPath=PlanError("Office 文件包含不安全或重复的部件路径。")
    private static let tooLarge=PlanError("Office 文件展开超过限制。")
    private let source:[UInt8]
    private let members:[String:Member]

    init(_ data:Data)throws {
        let bytes=Array(data)
        guard bytes.count>=22 else{throw Self.damaged}
        func word(_ i:Int)->Int {Int(bytes[i]) | Int(bytes[i+1])<<8}
        func dword(_ i:Int)->Int {word(i) | word(i+2)<<16}
        guard let end=stride(from:bytes.count-22,through:max(0,bytes.count-65_557),by:-1).first(where:{
            dword($0)==0x06054b50 && $0+22+word($0+20)==bytes.count
        }),word(end+4)==0,word(end+6)==0,word(end+8)==word(end+10) else{throw Self.damaged}
        let count=word(end+10),size=dword(end+12),start=dword(end+16)
        guard count>0,start+size==end else{throw Self.damaged}
        guard count<=2048 else{throw Self.tooLarge}

        var offset=start,total=0,index=[String:Member]()
        for _ in 0..<count {
            try Task.checkCancellation()
            guard offset+46<=end,dword(offset)==0x02014b50,word(offset+34)==0 else{throw Self.damaged}
            let flags=word(offset+8),method=word(offset+10),compressed=dword(offset+20),expanded=dword(offset+24)
            let length=word(offset+28),nameEnd=offset+46+length,local=dword(offset+42)
            let next=nameEnd+word(offset+30)+word(offset+32)
            let unixType=bytes[offset+5]==3 ? dword(offset+38)>>16 & 0xf000:0
            guard flags & 0x2041==0,method==0 || method==8,next<=end,length<=1024,
                  local+30<=start,dword(local)==0x04034b50,word(local+6)==flags,word(local+8)==method,
                  word(local+26)==length else{throw Self.damaged}
            guard unixType==0 || unixType==0x8000 || unixType==0x4000,
                  let name=String(bytes:bytes[(offset+46)..<nameEnd],encoding:.utf8),
                  Self.validName(name),index[name]==nil else{throw Self.invalidPath}
            let dataStart=local+30+length+word(local+28)
            guard dataStart+compressed<=start,
                  bytes[(local+30)..<(local+30+length)].elementsEqual(bytes[(offset+46)..<nameEnd]) else{throw Self.damaged}
            total+=expanded
            guard expanded<=16*1024*1024,total<=64*1024*1024 else{throw Self.tooLarge}
            index[name]=Member(method:method,checksum:UInt32(dword(offset+16)),size:expanded,
                               header:local,bytes:dataStart..<(dataStart+compressed))
            offset=next
        }
        guard offset==end else{throw Self.damaged}
        var previousEnd=0
        for member in index.values.sorted(by:{$0.header<$1.header}) {
            guard member.header>=previousEnd else{throw Self.damaged}
            previousEnd=member.bytes.upperBound
        }
        source=bytes
        members=index
    }

    private static func validName(_ name:String)->Bool {
        let path=name.hasSuffix("/") ? String(name.dropLast()):name
        return !path.contains("\\") && !path.contains(":") && !path.utf8.contains(0) &&
            path.split(separator:"/",omittingEmptySubsequences:false).allSatisfy{!$0.isEmpty && $0 != "." && $0 != ".."}
    }

    func member(_ path:String)throws->Data? {
        guard let entry=members[path] else{return nil}
        return try read(entry)
    }

    func validateRemaining(after checked:Set<String>)throws {
        for (name,entry) in members where !checked.contains(name) {_=try read(entry)}
    }

    private func read(_ member:Member)throws->Data {
        try Task.checkCancellation()
        let input=Data(source[member.bytes])
        let data:Data
        if member.method==0 {
            data=input
        } else {
            var stream=z_stream()
            guard inflateInit2_(&stream,-MAX_WBITS,ZLIB_VERSION,Int32(MemoryLayout<z_stream>.size))==Z_OK else {
                throw Self.damaged
            }
            defer {inflateEnd(&stream)}
            var output=Data(count:member.size+1)
            let capacity=output.count
            let status=input.withUnsafeBytes { raw in
                output.withUnsafeMutableBytes { target in
                    stream.next_in=UnsafeMutablePointer(mutating:raw.bindMemory(to:UInt8.self).baseAddress)
                    stream.avail_in=uInt(input.count)
                    stream.next_out=target.bindMemory(to:UInt8.self).baseAddress
                    stream.avail_out=uInt(capacity)
                    return inflate(&stream,Z_FINISH)
                }
            }
            guard status==Z_STREAM_END,stream.total_out==member.size,stream.avail_in==0 else{throw Self.damaged}
            output.removeLast()
            data=output
        }
        let checksum=data.withUnsafeBytes{crc32(0,$0.bindMemory(to:UInt8.self).baseAddress,uInt(data.count))}
        guard data.count==member.size,checksum==uLong(member.checksum) else{throw Self.damaged}
        return data
    }
}
