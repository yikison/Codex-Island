import AppKit

enum TranscriptLinks {
    // LaunchServices can block in sandbox extension issuance. Keep both path
    // resolution and the system opener outside the UI, and isolate the opener
    // in a disposable process so a system stall cannot strand the island.
    static func openFromClick(_ link:Any) -> Bool {
        guard let url=localURL(link) else{return false}
        DispatchQueue.global(qos:.userInitiated).async {
            _=handle(url,openDirectory:{launchFinder($0,reveal:false);return true},revealFile:{launchFinder($0,reveal:true)},failure:showFailure)
        }
        return true
    }
    static func showFailure(_ message:String) {
        DispatchQueue.main.async {
            let alert=NSAlert();alert.messageText=message;alert.alertStyle = .informational;alert.addButton(withTitle:"好");alert.runModal()
        }
    }
    static func launchFinder(_ url:URL,reveal:Bool) {
        let process=Process()
        process.executableURL=URL(fileURLWithPath:"/usr/bin/open")
        process.arguments=(reveal ? ["-R"]:[])+[url.path]
        process.standardInput=FileHandle.nullDevice;process.standardOutput=FileHandle.nullDevice;process.standardError=FileHandle.nullDevice
        do {
            guard let result=try runOpener(process,timeout:8) else {
                showFailure("打开 Finder 超时。灵动岛仍可使用，请稍后重试或直接从 Finder 打开目录。");return
            }
            if result != 0 {showFailure("Finder 未能打开这个位置，请稍后重试。")}
        } catch {showFailure("Finder 未能打开，请稍后重试。")}
    }
    static func runOpener(_ process:Process,timeout:TimeInterval) throws -> Int32? {
        try process.run()
        let deadline=Date().addingTimeInterval(timeout)
        while process.isRunning && Date()<deadline {Thread.sleep(forTimeInterval:0.05)}
        if process.isRunning {
            kill(process.processIdentifier,SIGKILL)
            return nil
        }
        return process.terminationStatus
    }
    static func localURL(_ link:Any) -> URL? {
        let url:URL
        if let value=link as? URL {url=value}
        else if let value=link as? String,let parsed=URL(string:value) {url=parsed}
        else{return nil}
        if url.isFileURL {
            guard url.host==nil || url.host=="" || url.host=="localhost" else{return nil}
            return URL(fileURLWithPath:url.path).standardizedFileURL
        }
        guard url.scheme==nil else{return nil}
        let path=url.path
        guard path.hasPrefix("/") || path.hasPrefix("~/") else{return nil}
        return URL(fileURLWithPath:(path as NSString).expandingTildeInPath).standardizedFileURL
    }

    // A click is the only action that opens Finder. Rendering history never
    // probes or opens destinations, and web links retain AppKit's behavior.
    static func handle(_ link:Any,openDirectory:(URL)->Bool={NSWorkspace.shared.open($0)},revealFile:(URL)->Void={NSWorkspace.shared.activateFileViewerSelecting([$0])},failure:(String)->Void={message in
        let alert=NSAlert();alert.messageText=message;alert.alertStyle = .informational;alert.addButton(withTitle:"好");alert.runModal()
    }) -> Bool {
        guard var url=localURL(link) else{return false}
        var directory:ObjCBool=false
        var exists=FileManager.default.fileExists(atPath:url.path,isDirectory:&directory)
        // Foundation Markdown may escape an already encoded path a second time.
        // Prefer an existing literal-percent filename before trying one decode.
        if !exists,let decoded=url.path.removingPercentEncoding,decoded != url.path {
            let candidate=URL(fileURLWithPath:decoded).standardizedFileURL
            if FileManager.default.fileExists(atPath:candidate.path,isDirectory:&directory){url=candidate;exists=true}
        }
        guard exists else{
            failure("文件或文件夹已不存在，可能已被移动或改名。");return true
        }
        if directory.boolValue {
            if !openDirectory(url){failure("Finder 未能打开这个文件夹，请稍后重试。")}
        }else{revealFile(url)}
        return true
    }
}
