import AppKit
import CryptoKit
import Combine
import Network

struct SignedRelease {
    static let repo = "Codex-Island"
    static let base = "https://github.com/yikison/" + repo + "/releases/"
    let version: String
    let build: Int
    let asset: String
    let size: Int
    let hash: String

    var page: URL { URL(string: Self.base + "tag/v" + version)! }
    func downloadURL(_ name: String) -> URL {
        URL(string: Self.base + "download/v" + version + "/" + name)!
    }

    private static func verifiedBody(_ data: Data) throws -> Data {
        let error = URLError(.cannotDecodeContentData)
        let parts = String(decoding:data, as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines).components(separatedBy:".")
        let key = try Curve25519.Signing.PublicKey(rawRepresentation:Data(base64Encoded:"kjD8kfOt1p3FpYAiUnDAddAAcGzmdA6ibPdb9C1rcEk=")!)
        guard parts.count == 2, let body = Data(base64Encoded:parts[0]),
              let sig = Data(base64Encoded:parts[1]), key.isValidSignature(sig, for:body) else { throw error }
        return body
    }

    struct Notes: Decodable {
        let version: String
        let build: Int
        let title: String
        let changes: [String]
    }

    func notes(_ data: Data) throws -> Notes {
        let body = try Self.verifiedBody(data)
        guard String(data: body, encoding: .utf8) != nil,
              let value = try? JSONDecoder().decode(Notes.self, from: body),
              value.version == version, value.build == build, !value.changes.isEmpty,
              ([value.title] + value.changes).allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { throw URLError(.cannotDecodeContentData) }
        return value
    }

    init(_ data: Data) throws {
        let error = URLError(.cannotDecodeContentData)
        let body = try Self.verifiedBody(data)
        let f = String(decoding:body,as:UTF8.self).components(separatedBy:"\n")
        guard f.count == 5, let number = Int(f[2]), let length = Int(f[3]), length > 0,
              f[1].range(of:#"^[0-9]+\.[0-9]+\.[0-9]+$"#,options:.regularExpression) != nil,
              f[0] == Self.repo + "-" + f[1] + "-arm64.dmg" else { throw error }
        (asset,version,build,size,hash) = (f[0],f[1],number,length,f[4])
    }

    func verify(_ file: URL) throws {
        guard try file.resourceValues(forKeys:[.fileSizeKey]).fileSize == size else { throw URLError(.badServerResponse) }
        let handle = try FileHandle(forReadingFrom:file)
        defer { try? handle.close() }
        var digest = SHA256()
        while let bytes = try handle.read(upToCount:1048576), !bytes.isEmpty { digest.update(data:bytes) }
        guard Data(digest.finalize()).base64EncodedString() == hash else { throw URLError(.cannotDecodeContentData) }
    }
}

@MainActor final class AppUpdater: NSObject, ObservableObject {
    static let shared = AppUpdater()
    private let defaults = UserDefaults.standard
    private let session = URLSession(configuration: .ephemeral)
    private let monitor = NWPathMonitor()
    private var online: Bool?
    private var timer: Timer?
    private var recovery: Task<Void, Never>?
    private var job: Task<Void, Never>?
    private var manual = false
    private var lastAttempt = Date.distantPast
    private let installed = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String).flatMap { Int($0) }

    @Published private(set) var release: SignedRelease?
    @Published private(set) var notes: SignedRelease.Notes?
    @Published private(set) var checking = false
    @Published private(set) var transfer: URLSessionDownloadTask?
    @Published private(set) var status = ""
    @Published var automatic = !UserDefaults.standard.bool(forKey: "disableUpdateCheck") {
        didSet {
            defaults.set(!automatic, forKey: "disableUpdateCheck")
            recovery?.cancel()
            if automatic { lastAttempt = .distantPast; run() }
            else if !manual { job?.cancel() }
        }
    }

    func start() {
        guard timer == nil else { return }
        if let installed, let data = defaults.data(forKey: "pendingUpdate"),
           let cached = try? SignedRelease(data), cached.build > installed {
            release = cached
            if let raw = defaults.data(forKey: "pendingNotes") { notes = try? cached.notes(raw) }
        } else { clearUpdate() }

        timer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.run() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(woke(_:)),
            name: NSWorkspace.didWakeNotification, object: nil)
        monitor.pathUpdateHandler = { [weak self] path in
            let connected = path.status == .satisfied
            DispatchQueue.main.async {
                if self?.online == false && connected { self?.scheduleRecovery() }
                self?.online = connected
            }
        }
        monitor.start(queue: DispatchQueue(label: "island.updates"))
        run()
    }

    @objc private func woke(_ notification: Notification) { scheduleRecovery() }

    private func scheduleRecovery() {
        guard automatic else { return }
        recovery?.cancel()
        let delay = max(5, min(900, 900 + lastAttempt.timeIntervalSinceNow))
        recovery = Task {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))
            guard !Task.isCancelled, online != false else { return }
            run()
        }
    }

    func check() { run(manually: true) }

    private func fetch(_ url: URL) async throws -> Data {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    private func clearUpdate() {
        release = nil
        notes = nil
        defaults.removeObject(forKey: "pendingUpdate")
        defaults.removeObject(forKey: "pendingNotes")
    }

    private func run(manually: Bool = false) {
        guard manually || (automatic && online != false && Date().timeIntervalSince(lastAttempt) >= 60) else { return }
        if let job {
            if job.isCancelled {
                Task { await job.value; run(manually: manually) }
            } else if manually { manual = true }
            return
        }
        recovery?.cancel()
        lastAttempt = Date()
        manual = manually
        checking = true
        status = "正在核对公开版本…"
        job = Task {
            defer { job = nil; checking = false; manual = false }
            do {
                let data = try await fetch(URL(string: SignedRelease.base + "latest/download/update.txt")!)
                let latest = try SignedRelease(data)
                try Task.checkCancellation()
                guard let installed else { throw URLError(.badServerResponse) }
                guard latest.build > installed else {
                    clearUpdate()
                    status = "已是最新版本"
                    return
                }
                if defaults.data(forKey: "pendingUpdate") != data { clearUpdate() }
                defaults.set(data, forKey: "pendingUpdate")
                status = ""
                release = latest
                if let raw = try? await fetch(latest.downloadURL("notes.txt")),
                   !Task.isCancelled, let verified = try? latest.notes(raw) {
                    defaults.set(raw, forKey: "pendingNotes")
                    notes = verified
                }
            } catch {
                if !Task.isCancelled {
                    status = "暂时无法检查更新，请稍后重试"
                    if automatic && online != false { scheduleRecovery() }
                } else {status = ""}

            }
        }
    }

    func download() {
        guard let release, transfer == nil else { return }
        status = ""
        let manager = FileManager.default
        let dir = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = dir.appendingPathComponent(release.asset)
        transfer = session.downloadTask(with: release.downloadURL(release.asset)) { temp, response, error in
            // URLSession owns temp only until this callback returns.
            let result = Result<Void, Error> {
                guard error == nil, let temp, (response as? HTTPURLResponse)?.statusCode == 200
                else { throw URLError(.badServerResponse) }
                try manager.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                try manager.moveItem(at: temp, to: file)
                try release.verify(file)
            }
            Task { @MainActor in
                defer { self.transfer = nil }
                if self.cancelled { self.status = "已取消下载" }
                else if case .failure = result { self.status = "下载或验证失败，未打开安装包" }
                else if NSWorkspace.shared.open(file) {
                    self.status = "已验证，请将应用拖入 Applications"
                    return // The disk image service still needs the file.
                } else { self.status = "无法打开磁盘映像" }
                try? manager.removeItem(at: dir)
            }
        }
        cancelled = false
        transfer?.resume()
    }

    private var cancelled = false
    func cancel() {
        cancelled = true
        transfer?.cancel()
    }
}
