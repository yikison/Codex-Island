import Foundation
import Darwin

// Native vnode notifications sleep in the kernel between writes. Directory
// watches reattach files after SQLite replaces a WAL or an atomic JSON save.
final class LocalFileMonitor {
    private struct Watch {let source:DispatchSourceFileSystemObject;let inode:UInt64}
    private var watches:[String:Watch]=[:]
    private var desired=Set<String>()
    var onChange:((String)->Void)?
    var onQuestionHint:(()->Void)?
    private let hints=DispatchQueue(label:"island.question-hints",qos:.userInitiated)

    // A hint only accelerates the normal verified scan. Never create a card here.
    private func checkAppend(_ path:String,inode:UInt64,from:Int64,to:Int64) {
        hints.async { [weak self] in
            let fd=open(path,O_RDONLY|O_CLOEXEC|O_NOFOLLOW|O_NONBLOCK)
            guard fd>=0 else{return}
            defer {close(fd)}
            var info=stat()
            guard fstat(fd,&info)==0,info.st_ino==inode,(info.st_mode & S_IFMT)==S_IFREG else{return}
            let start=max(0,from-64)
            let count=to-start
            // Large or split records warrant one full verification on completion.
            if count<=65536 {
                var data=Data(count:Int(count))
                let n=data.withUnsafeMutableBytes {pread(fd,$0.baseAddress,Int(count),start)}
                guard n>0 else{return}
                data.count=n
                guard data.range(of:Data(#""questions""#.utf8)) != nil ||
                      data.range(of:Data("questionItemId".utf8)) != nil else{return}
            }
            DispatchQueue.main.async { [weak self] in
                guard let self,self.watches[path]?.inode==inode else{return}
                self.onQuestionHint?()
            }
        }
    }
    func update(_ paths:Set<String>) {
        desired=paths
        rearm()
    }
    private func rearm() {
        for path in Array(watches.keys) where !desired.contains(path) {
            watches.removeValue(forKey:path)?.source.cancel()
        }
        for path in desired {
            var info=stat()
            guard stat(path,&info)==0 else{watches.removeValue(forKey:path)?.source.cancel();continue}
            if watches[path]?.inode==info.st_ino {continue}
            watches.removeValue(forKey:path)?.source.cancel()
            let fd=open(path,O_EVTONLY|O_CLOEXEC)
            guard fd>=0 else{continue}
            let directory=(info.st_mode & mode_t(S_IFMT))==mode_t(S_IFDIR)
            let source=DispatchSource.makeFileSystemObjectSource(fileDescriptor:fd,eventMask:[.write,.extend,.rename,.delete,.revoke],queue:.main)
            source.setCancelHandler{close(fd)}
            var offset=info.st_size
            source.setEventHandler{[weak self] in
                guard let self=self,let watch=self.watches[path],watch.inode==info.st_ino else{return}
                // Ordinary appends keep their descriptor. Recheck path identities
                // for directory changes, replacements and revoked descriptors.
                if directory || !watch.source.data.isDisjoint(with:[.rename,.delete,.revoke]) {self.rearm()}
                if path.hasSuffix(".jsonl"),self.onQuestionHint != nil {
                    var current=stat()
                    if fstat(fd,&current)==0 {
                        if current.st_size>offset {self.checkAppend(path,inode:info.st_ino,from:offset,to:current.st_size)}
                        offset=current.st_size
                    }
                }
                self.onChange?(path)
            }
            watches[path]=Watch(source:source,inode:info.st_ino)
            source.resume()
        }
    }
    func stop(){desired=[];for value in watches.values {value.source.cancel()};watches=[:]}
    deinit{stop()}
}
