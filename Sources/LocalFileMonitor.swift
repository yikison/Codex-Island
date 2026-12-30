import Foundation
import Darwin

// Native vnode notifications sleep in the kernel between writes. Directory
// watches reattach files after SQLite replaces a WAL or an atomic JSON save.
final class LocalFileMonitor {
    private struct Watch {let source:DispatchSourceFileSystemObject;let inode:UInt64}
    private var watches:[String:Watch]=[:]
    private var desired=Set<String>()
    var onChange:((String)->Void)?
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
            source.setEventHandler{[weak self] in
                guard let self=self,let watch=self.watches[path],watch.inode==info.st_ino else{return}
                // Ordinary appends keep their descriptor. Recheck path identities
                // for directory changes, replacements and revoked descriptors.
                if directory || !watch.source.data.isDisjoint(with:[.rename,.delete,.revoke]) {self.rearm()}
                self.onChange?(path)
            }
            watches[path]=Watch(source:source,inode:info.st_ino)
            source.resume()
        }
    }
    func stop(){desired=[];for value in watches.values {value.source.cancel()};watches=[:]}
    deinit{stop()}
}
