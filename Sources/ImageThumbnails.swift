import AppKit
import ImageIO
import Darwin
import Combine

// Never let ImageIO open an arbitrary history URL. A FIFO can block open()
// indefinitely, and a regular file may require slow cloud/privacy resolution.
// Production callers perform this work only on a background worker.
enum LocalImageFile {
    static let maximumBytes=20*1024*1024
    static func data(_ path:String,maximumBytes:Int=maximumBytes,rejectSymlinks:Bool=false)->Data? {
        let flags=O_RDONLY|O_NONBLOCK|O_CLOEXEC|(rejectSymlinks ? O_NOFOLLOW:0)
        let descriptor=Darwin.open(path,flags)
        guard descriptor>=0 else{return nil}
        defer{Darwin.close(descriptor)}
        var info=stat()
        guard fstat(descriptor,&info)==0,info.st_mode & mode_t(S_IFMT)==mode_t(S_IFREG),
              info.st_size>0,info.st_size<=maximumBytes else{return nil}
        var bytes=Data(count:Int(info.st_size))
        let complete=bytes.withUnsafeMutableBytes {buffer->Bool in
            guard let base=buffer.baseAddress else{return false}
            var offset=0
            while offset<buffer.count {
                let count=Darwin.read(descriptor,base.advanced(by:offset),buffer.count-offset)
                if count<0 && errno==EINTR {continue}
                guard count>0 else{return false}
                offset+=count
            }
            return true
        }
        return complete ? bytes:nil
    }
    static func bitmap(_ path:String,maximumPixel:Int)->CGImage? {
        guard let bytes=data(path),let source=CGImageSourceCreateWithData(bytes as CFData,[kCGImageSourceShouldCache:false] as CFDictionary),
              let properties=CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
              let width=properties[kCGImagePropertyPixelWidth] as? Int,
              let height=properties[kCGImagePropertyPixelHeight] as? Int,
              width>0,height>0,Double(width)*Double(height)<=80_000_000,
              let bitmap=CGImageSourceCreateThumbnailAtIndex(source,0,[
                kCGImageSourceCreateThumbnailFromImageAlways:true,
                kCGImageSourceThumbnailMaxPixelSize:maximumPixel,
                kCGImageSourceCreateThumbnailWithTransform:true] as CFDictionary) else{return nil}
        return bitmap
    }
    static func thumbnail(_ path:String,maximumPixel:Int)->NSImage? {
        guard let bitmap=bitmap(path,maximumPixel:maximumPixel) else{return nil}
        return NSImage(cgImage:bitmap,size:NSSize(width:bitmap.width,height:bitmap.height))
    }
}

// The open/decoder can stall inside macOS even for a regular file. Keep it in
// a disposable process so a timeout also frees the worker for the next image.
enum ImageThumbnailWorker {
    static func commandLineExitCode()->Int32? {
        let args=CommandLine.arguments
        guard args.count>1,args[1]=="--image-thumbnail-worker" else{return nil}
        guard args.count==5,let maximumPixel=Int(args[4]),(1...4096).contains(maximumPixel),
              let bitmap=LocalImageFile.bitmap(args[2],maximumPixel:maximumPixel),
              let png=NSBitmapImageRep(cgImage:bitmap).representation(using:.png,properties:[:]) else{return 1}
        do {try png.write(to:URL(fileURLWithPath:args[3]),options:.atomic);return 0}
        catch{return 1}
    }
    static func read(_ path:String,maximumPixel:Int)->NSImage? {
        guard let executable=Bundle.main.executableURL else{return nil}
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent("island-thumbnail-"+UUID().uuidString)
        do {try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])}
        catch{return nil}
        defer{try? FileManager.default.removeItem(at:folder)}
        let output=folder.appendingPathComponent("thumbnail.png")
        let process=Process();process.executableURL=executable
        process.arguments=["--image-thumbnail-worker",path,output.path,String(maximumPixel)]
        process.standardInput=FileHandle.nullDevice;process.standardOutput=FileHandle.nullDevice;process.standardError=FileHandle.nullDevice
        guard let status=try? TranscriptLinks.runOpener(process,timeout:2),status==0,
              let data=LocalImageFile.data(output.path,maximumBytes:maximumPixel*maximumPixel*4+1024*1024),
              let source=CGImageSourceCreateWithData(data as CFData,nil),
              let bitmap=CGImageSourceCreateImageAtIndex(source,0,[kCGImageSourceShouldCacheImmediately:true] as CFDictionary) else{return nil}
        return NSImage(cgImage:bitmap,size:NSSize(width:bitmap.width,height:bitmap.height))
    }
}

// UI/layout reads are memory-only. Requests are deduplicated, workers bounded,
// and a slow file becomes a placeholder without holding the main event loop.
final class ImageThumbnailStore:ObservableObject {
    static let shared=ImageThumbnailStore()
    @Published private(set) var revision=0
    private let cache=NSCache<NSString,NSImage>()
    private let lock=NSLock()
    private let workers=OperationQueue()
    private var pending:[String:UUID]=[:]
    private var failedUntil:[String:Date]=[:]
    private var publicationScheduled=false
    private var completedPaths=Set<String>()
    private(set) var lastPublishedPaths=Set<String>()
    private let timeout:TimeInterval
    private let load:(String)->NSImage?
    init(timeout:TimeInterval=3,load:@escaping(String)->NSImage?={ImageThumbnailWorker.read($0,maximumPixel:320)}) {
        self.timeout=timeout;self.load=load
        cache.countLimit=60;cache.totalCostLimit=12*1024*1024;workers.maxConcurrentOperationCount=2;workers.qualityOfService = .utility
    }
    // Geometry for offscreen native rows must not start thumbnail work.
    func cachedImage(_ path:String)->NSImage? {cache.object(forKey:path as NSString)}
    func image(_ path:String)->NSImage? {
        if let image=cache.object(forKey:path as NSString){return image}
        lock.lock()
        guard pending[path]==nil,(failedUntil[path] ?? .distantPast)<Date() else{lock.unlock();return nil}
        // finish can populate the cache between the fast lookup and this lock.
        if let image=cachedImage(path){lock.unlock();return image}
        let token=UUID();pending[path]=token;lock.unlock()
        workers.addOperation{[weak self] in
            guard let self=self,self.isPending(path,token:token) else{return}
            // Queueing behind the two bounded workers is not a file failure.
            // Start the UI deadline only when this image gets a worker slot.
            DispatchQueue.main.async{[weak self] in
                guard let self=self,self.isPending(path,token:token) else{return}
                DispatchQueue.main.asyncAfter(deadline:.now()+self.timeout){[weak self] in self?.finish(path,token:token,image:nil)}
            }
            let image=self.load(path)
            DispatchQueue.main.async{[weak self] in self?.finish(path,token:token,image:image)}
        }
        return nil
    }
    func isLoading(_ path:String)->Bool {
        lock.lock();defer{lock.unlock()};return pending[path] != nil
    }
    private func isPending(_ path:String,token:UUID)->Bool {
        lock.lock();defer{lock.unlock()};return pending[path]==token
    }
    private func finish(_ path:String,token:UUID,image:NSImage?) {
        lock.lock()
        guard pending[path]==token else{lock.unlock();return}
        pending.removeValue(forKey:path)
        if let image=image {
            let cost=image.representations.compactMap{$0 as? NSBitmapImageRep}.map{$0.bytesPerRow*$0.pixelsHigh}.max() ?? Int(max(1,image.size.width)*max(1,image.size.height)*4)
            cache.setObject(image,forKey:path as NSString,cost:cost);failedUntil.removeValue(forKey:path)
        }
        else {
            failedUntil[path]=Date().addingTimeInterval(60)
            if failedUntil.count>512,let oldest=failedUntil.min(by:{$0.value<$1.value})?.key {failedUntil.removeValue(forKey:oldest)}
        }
        lock.unlock()
        completedPaths.insert(path)
        guard !publicationScheduled else{return};publicationScheduled=true
        DispatchQueue.main.async{[weak self] in
            guard let self=self else{return};self.publicationScheduled=false
            self.lastPublishedPaths=self.completedPaths;self.completedPaths.removeAll(keepingCapacity:true);self.revision &+= 1
        }
    }
}
