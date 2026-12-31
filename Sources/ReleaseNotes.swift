import AppKit
import SwiftUI

struct IslandReleaseNotes {
    static let current = IslandReleaseNotes()

    struct Entry: Decodable, Identifiable {
        let version: String
        let title: String
        let publishedAt: Date?
        let changes: [String]
        var id: String { version }

        var dateLabel: String {
            guard let publishedAt else { return "发布时间待确认" }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "zh_CN")
            formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
            formatter.dateFormat = "yyyy年M月d日 HH:mm"
            return formatter.string(from: publishedAt)
        }
    }

    let version: String
    let entries: [Entry]

    init(bundle: Bundle = .main) {
        version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知"
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let resource = bundle.url(forResource: "ReleaseNotes", withExtension: "json"),
              let data = try? Data(contentsOf: resource),
              let notes = try? decoder.decode([Entry].self, from: data),
              notes.first?.version == version,
              Set(notes.map(\.version)).count == notes.count,
              notes.allSatisfy({ !$0.title.isEmpty && !$0.changes.isEmpty && $0.changes.allSatisfy { !$0.isEmpty } })
        else { entries = []; return }
        entries = notes
    }
}

struct ReleaseSummary: View {
    static let height: CGFloat = 30
    let title: String
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "sparkles").foregroundStyle(Color.accentColor).accessibilityHidden(true)
            Text("本次更新").fontWeight(.semibold)
            Text(title).lineLimit(1).truncationMode(.tail).help(title)
            Spacer(minLength: 4)
            Button("知道了", action: dismiss)
                .buttonStyle(.plain).fontWeight(.medium).padding(.vertical, 6)
                .accessibilityLabel("收起本次更新")
        }.font(.system(size: 12)).padding(.horizontal, 14)
            .frame(height: Self.height).background(Color.accentColor.opacity(0.075))
    }
}

// Use the same transient AppKit popover as the model control. The button
// deliberately leaves the existing editor (or terminal) as first responder.
struct ReleaseNotesButton: NSViewRepresentable {
    static let identifier = NSUserInterfaceItemIdentifier("island-release-notes")
    @ObservedObject var updater = AppUpdater.shared
    var expanded: Bool
    var compact: Bool
    var unread: Bool
    var onRead: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeCoordinator() -> Presenter { Presenter() }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: "", target: context.coordinator, action: #selector(Presenter.toggle(_:)))
        button.identifier = Self.identifier
        button.setAccessibilityIdentifier(Self.identifier.rawValue)
        button.isBordered = false
        button.refusesFirstResponder = true
        button.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        let version = IslandReleaseNotes.current.version
        let label = "关于灵动岛 · 版本 " + version + " · 更新日志"
        button.title = (compact ? "v" : "关于 ") + version
        button.contentTintColor = ChatAppearance.inkColor
        button.toolTip = label
        button.setAccessibilityLabel(label + (unread ? "，本次更新未读" : ""))
        if let latest = updater.release {
            button.title = compact ? "↓ " + version : version + " 有新版"
            button.contentTintColor = .systemRed
            button.toolTip = label + " · 有新版 " + latest.version
            button.setAccessibilityLabel(button.toolTip)
        }
        context.coordinator.onRead = onRead
        context.coordinator.popover.animates = !reduceMotion
        if !expanded { context.coordinator.popover.close() }
    }

    static func dismantleNSView(_ button: NSButton, coordinator: Presenter) {
        coordinator.popover.close()
    }

    final class Presenter: NSObject, NSPopoverDelegate {
        let popover = NSPopover()
        var onRead: (() -> Void)?
        func popoverDidShow(_ notification: Notification) { onRead?() }

        private weak var anchor: NSButton?
        private weak var responder: NSView?

        override init() {
            super.init()
            popover.behavior = .transient
            popover.delegate = self
        }

        @objc func toggle(_ button: NSButton) {
            if popover.isShown { popover.performClose(nil); return }
            guard let window = button.window, window.isVisible else { return }
            anchor = button
            responder = window.firstResponder as? NSView
            let view = ReleaseNotesView(notes: .current) { [weak self] in
                self?.popover.performClose(nil)
            }
            popover.contentViewController = NSHostingController(rootView: view)
            let available = window.screen?.visibleFrame.size ?? window.frame.size
            popover.contentSize = NSSize(width: min(360, available.width - 16), height: min(420, available.height - 24))
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }

        func popoverDidClose(_ notification: Notification) {
            // Only restore focus if it was lost within this same window. An
            // outside click may already have selected a different control.
            guard let anchor, let window = anchor.window, let responder else { return }
            DispatchQueue.main.async { [weak anchor, weak window, weak responder] in
                guard let window, let responder, window.isKeyWindow, responder.window === window,
                      window.firstResponder === window || window.firstResponder === anchor else { return }
                window.makeFirstResponder(responder)
            }
        }
    }
}

struct ReleaseNotesView: View {
    @ObservedObject var updater = AppUpdater.shared
    @ObservedObject var installer = AutomaticInstall.shared
    @State private var history = false
    var notes: IslandReleaseNotes
    var close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "bubble.left.and.bubble.right.fill")
                    .font(.system(size: 22)).foregroundStyle(Color.accentColor)
                    .frame(width: 40, height: 40)
                    .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 11))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("关于灵动岛").font(.system(size: 16, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text("公开版 · " + notes.version).font(.system(size: 12))
                        .foregroundStyle(ChatAppearance.secondaryInk)
                }
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 17))
                        .foregroundStyle(ChatAppearance.secondaryInk).frame(width: 28, height: 28)
                }.buttonStyle(.plain).keyboardShortcut(.cancelAction)
                    .accessibilityLabel("关闭关于灵动岛").help("关闭")
            }.padding(.horizontal, 16).padding(.top, 16)
            Text("在屏幕顶部与 GPT 聊天、跟进 Codex 任务和确认请求。")
                .font(.system(size: 12)).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.vertical, 12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ViewThatFits(in: .horizontal) {
                        HStack { controls }
                        VStack(alignment: .leading) { controls }
                    }.controlSize(.small)
                    Toggle("自动安装更新",isOn:$installer.enabled).toggleStyle(.switch).controlSize(.small)
                        .disabled(!updater.automatic)
                    Text(installer.message ?? "后台下载并验证，正常退出时安装。").font(.caption).foregroundStyle(ChatAppearance.secondaryInk)
                    if !updater.status.isEmpty {
                        Text(updater.status).font(.caption).foregroundStyle(ChatAppearance.secondaryInk)
                    }
                    if let latest = updater.release {
                        Divider()
                        Text("发现新版本 " + latest.version).font(.headline)
                        if let info = updater.notes {
                            Text(verbatim: info.title).fontWeight(.medium)
                            ForEach(info.changes.indices, id: \.self) { index in
                                Text(verbatim: "• " + info.changes[index])
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        } else {
                            Link("在 GitHub 查看本次更新 ↗", destination: latest.page).foregroundStyle(Color.accentColor)
                        }
                    }
                    if updater.transfer != nil {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("正在下载并验证")
                            Button("取消") { updater.cancel() }
                        }
                    } else if updater.release != nil {
                        Button("下载、验证并打开 DMG") { updater.download() }
                            .buttonStyle(.borderedProminent).foregroundStyle(.white)
                    }
                    Divider()
                    installedNotes
                }.font(.system(size: 12))
                    .frame(maxWidth: .infinity, alignment: .leading).padding(16)
            }.accessibilityLabel("各版本更新")
        }.foregroundStyle(ChatAppearance.ink).background(ChatAppearance.canvas)
    }

    @ViewBuilder private var controls: some View {
        Toggle("自动检查更新", isOn: $updater.automatic).toggleStyle(.switch).onChange(of:updater.automatic){if !$0 {installer.enabled=false}}
        Spacer(minLength: 4)
        Button(updater.checking ? "检查中…" : "检查更新") { updater.check() }
            .disabled(updater.checking)
    }

    private var installedNotes: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let latest = notes.entries.first {
                release(latest, current: true)
                if notes.entries.count > 1 {
                    Divider()
                    DisclosureGroup("历史版本", isExpanded: $history) {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            ForEach(notes.entries.dropFirst()) { entry in
                                release(entry)
                                Divider()
                            }
                        }.padding(.top, 10)
                    }.font(.system(size: 12, weight: .medium))
                }
            } else {
                Text("此版本的更新日志暂时无法读取。").font(.system(size: 12))
            }
        }
    }

    private func release(_ entry: IslandReleaseNotes.Entry, current: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(current ? "本次更新" : entry.version + " · " + entry.title)
                .font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Text(entry.dateLabel + (entry.publishedAt == nil ? "" : " · 北京时间"))
                .font(.system(size: 11)).foregroundStyle(ChatAppearance.secondaryInk)
            ForEach(entry.changes.indices, id: \.self) { index in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text("•").foregroundStyle(Color.accentColor).accessibilityHidden(true)
                    Text(entry.changes[index]).fixedSize(horizontal: false, vertical: true)
                }.font(.system(size: 12)).lineSpacing(3)
            }
        }
    }
}
