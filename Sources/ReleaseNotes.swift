import AppKit
import SwiftUI

struct IslandReleaseNotes {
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

// Use the same transient AppKit popover as the model control. The button
// deliberately leaves the existing editor (or terminal) as first responder.
struct ReleaseNotesButton: NSViewRepresentable {
    static let identifier = NSUserInterfaceItemIdentifier("island-release-notes")
    @ObservedObject var updater = AppUpdater.shared
    var expanded: Bool
    var compact: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeCoordinator() -> Presenter { Presenter() }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: "", target: context.coordinator, action: #selector(Presenter.toggle(_:)))
        button.identifier = Self.identifier
        button.setAccessibilityIdentifier(Self.identifier.rawValue)
        button.isBordered = false
        button.refusesFirstResponder = true
        button.font = .systemFont(ofSize: 11)
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        let available = updater.release != nil
        let label = updater.release.map { "更新日志，发现新版本 " + $0.version } ?? "更新日志"
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.image = NSImage(systemSymbolName: available ? "arrow.down.circle.fill" : "doc.text", accessibilityDescription: nil)
        button.contentTintColor = available ? .systemRed : ChatAppearance.secondaryColor
        button.title = compact ? "" : (available ? "有新版" : "更新日志")
        button.imagePosition = compact ? .imageOnly : .imageLeading
        context.coordinator.popover.animates = !reduceMotion
        if !expanded { context.coordinator.popover.close() }
    }

    static func dismantleNSView(_ button: NSButton, coordinator: Presenter) {
        coordinator.popover.close()
    }

    final class Presenter: NSObject, NSPopoverDelegate {
        let popover = NSPopover()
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
            let view = ReleaseNotesView(notes: IslandReleaseNotes()) { [weak self] in
                self?.popover.performClose(nil)
            }
            popover.contentViewController = NSHostingController(rootView: view)
            let available = window.screen?.visibleFrame.size ?? window.frame.size
            popover.contentSize = NSSize(width: min(352, available.width), height: min(356, available.height - 24))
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
    var notes: IslandReleaseNotes
    var close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("更新日志").font(.system(size: 15, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text("当前版本 \(notes.version)").font(.system(size: 11))
                        .foregroundStyle(ChatAppearance.secondaryInk)
                }
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .medium))
                        .frame(width: 26, height: 26)
                        .background(ChatAppearance.quietControl, in: RoundedRectangle(cornerRadius: 6))
                }.buttonStyle(.plain).keyboardShortcut(.cancelAction)
                    .accessibilityLabel("关闭更新日志").help("关闭更新日志")
            }.padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ViewThatFits(in: .horizontal) {
                        HStack { controls }
                        VStack(alignment: .leading) { controls }
                    }.controlSize(.small)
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
                    if notes.entries.isEmpty {
                        Text("此版本的更新日志暂时无法读取。")
                    }
                    ForEach(notes.entries) { entry in
                        if entry.id != notes.entries.first?.id { Divider() }
                        release(entry)
                    }
                }.font(.system(size: 12))
                    .frame(maxWidth: .infinity, alignment: .leading).padding(16)
            }.accessibilityLabel("各版本更新")
        }.foregroundStyle(ChatAppearance.ink).background(ChatAppearance.canvas)
    }

    @ViewBuilder private var controls: some View {
        Toggle("自动检查更新", isOn: $updater.automatic).toggleStyle(.switch)
        Spacer(minLength: 4)
        Button(updater.checking ? "检查中…" : "检查更新") { updater.check() }
            .disabled(updater.checking)
    }

    private func release(_ entry: IslandReleaseNotes.Entry) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(entry.version + " · " + entry.title)
                .font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Text(entry.dateLabel + (entry.publishedAt == nil ? "" : " · 北京时间"))
                .font(.system(size: 11)).foregroundStyle(ChatAppearance.secondaryInk)
            ForEach(entry.changes.indices, id: \.self) { index in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text("•").foregroundStyle(ChatAppearance.secondaryInk).accessibilityHidden(true)
                    Text(entry.changes[index]).fixedSize(horizontal: false, vertical: true)
                }.font(.system(size: 12)).lineSpacing(3)
            }
        }
    }
}
