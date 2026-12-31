import Cocoa
struct QuotaWindow: Codable {
    let usedPercent: Double?
    let windowDurationMins: Int?
    let resetsAt: Double?
    var label: String {
        switch windowDurationMins {
        case 300: return "5 小时"
        case 10080: return "每周"
        case .some(let minutes) where minutes > 0:
            return minutes % 1440 == 0 ? "\(minutes / 1440) 天" : "\(minutes) 分钟"
        default: return "当前额度"
        }
    }
    var remaining: Int? {
        guard let value = usedPercent, value.isFinite else { return nil }
        return Int(max(0, min(100, 100 - value)).rounded())
    }
    func expired(at date: Date) -> Bool {
        guard let reset = resetsAt else { return false }
        return reset <= date.timeIntervalSince1970
    }
    func remainingTimeFraction(at date: Date) -> Double? {
        guard let reset = resetsAt, reset.isFinite,
              let minutes = windowDurationMins, minutes > 0 else { return nil }
        return max(0, min(1, (reset - date.timeIntervalSince1970) / (Double(minutes) * 60)))
    }
}
struct Bucket: Codable {
    let primary: QuotaWindow?
    let secondary: QuotaWindow?
    let planType: String?
    var windows: [QuotaWindow] {
        [primary, secondary].compactMap { $0 }.sorted { ($0.windowDurationMins ?? Int.max) < ($1.windowDurationMins ?? Int.max) }
    }
    // Use actual server windows rather than assuming every plan has a 5-hour limit.
    var usesHourDots: Bool { windows.contains { $0.windowDurationMins == 300 } }
    var statusQuota: QuotaWindow? { windows.first }
}
struct LimitsResponse: Decodable {
    let rateLimits: Bucket?
    let rateLimitsByLimitId: [String: Bucket]?
    var codex: Bucket? { rateLimitsByLimitId?["codex"] ?? rateLimits }
}
struct Snapshot: Codable {
    let bucket: Bucket
    let fetchedAt: Date
}
enum ReadError: Error { case missingCLI, timeout, unavailable, remote(String) }

// Only initialize and account/rateLimits/read are issued. No inference requests.
final class QuotaReader {
    static func cli() -> String? {
        let candidates = [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
            "/opt/homebrew/bin/codex", "/usr/local/bin/codex"
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
    static func fetch() throws -> Snapshot {
        if let shared=sharedSnapshot() {return shared}
        guard let binary = cli() else { throw ReadError.missingCLI }
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["app-server", "--listen", "stdio://"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        process.environment = env
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
            let end = Date().addingTimeInterval(2)
            while process.isRunning && Date() < end { Thread.sleep(forTimeInterval: 0.02) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            try? output.fileHandleForReading.close()
        }
        func send(_ object: [String: Any]) throws {
            var data = try JSONSerialization.data(withJSONObject: object)
            data.append(10)
            let handle = input.fileHandleForWriting
            if #available(macOS 10.15.4, *) {
                try handle.write(contentsOf: data)
            } else {
                try data.withUnsafeBytes { bytes in
                    var offset = 0
                    while offset < bytes.count {
                        let n = Darwin.write(handle.fileDescriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                        if n < 0 && errno == EINTR { continue }
                        guard n > 0 else { throw ReadError.unavailable }
                        offset += n
                    }
                }
            }
        }
        try send(["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "codex_quota_widget", "title": "Codex 额度环", "version": "1.0.0"]]])
        let deadline = Date().addingTimeInterval(25)
        var buffer = Data()
        while Date() < deadline {
            var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 250)
            if ready < 0 { throw ReadError.unavailable }
            if ready == 0 { continue }
            if descriptor.revents & Int16(POLLIN) == 0 { throw ReadError.unavailable }
            var bytes = [UInt8](repeating: 0, count: 8192)
            let count = read(descriptor.fd, &bytes, bytes.count)
            if count <= 0 { throw ReadError.unavailable }
            buffer.append(contentsOf: bytes.prefix(count))
            while let newline = buffer.firstIndex(of: 10) {
                let line = buffer.subdata(in: 0..<newline)
                buffer.removeSubrange(0...newline)
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                let id = object["id"] as? Int
                if (id == 1 || id == 2), let error = object["error"] as? [String: Any] {
                    throw ReadError.remote(error["message"] as? String ?? "额度接口暂时不可用")
                }
                if id == 1 {
                    try send(["method": "initialized", "params": [:]])
                    try send(["id": 2, "method": "account/rateLimits/read", "params": [:]])
                }
                if id == 2, let result = object["result"] {
                    let data = try JSONSerialization.data(withJSONObject: result)
                    let response = try JSONDecoder().decode(LimitsResponse.self, from: data)
                    guard let bucket = response.codex else { throw ReadError.unavailable }
                    return Snapshot(bucket: bucket, fetchedAt: Date())
                }
            }
        }
        throw ReadError.timeout
    }
    static func sharedSnapshot(at now:Date=Date(),url:URL=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/CodexIsland/shared-quota.json"))->Snapshot? {
        guard let data=try? Data(contentsOf:url),data.count<32768,
              let snapshot=try? JSONDecoder().decode(Snapshot.self,from:data),
              (0...90).contains(now.timeIntervalSince(snapshot.fetchedAt)),!snapshot.bucket.windows.isEmpty else{return nil}
        return snapshot
    }
}

