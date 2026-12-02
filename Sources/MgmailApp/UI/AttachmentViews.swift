import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// 附件的下载与落盘，单个下载、批量下载、拖拽下载共用。
enum AttachmentFiles {
    /// 从 Gmail 取附件内容。
    static func fetch(_ attachment: Attachment, account: String) async throws -> Data {
        try await GmailAPI(account: account)
            .getAttachment(messageID: attachment.messageID, attachmentId: attachment.attachmentId)
    }

    /// 能当文件名用的附件名：发件端塞进来的 `/`、`:` 会被当成路径分隔，换掉；空名给个兜底。
    static func safeName(_ attachment: Attachment) -> String {
        let cleaned = attachment.filename
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty || cleaned.hasPrefix(".") ? "附件" + cleaned : cleaned
    }

    /// 目录里不重名的落点：重名时照访达的习惯加「 2」「 3」……
    ///
    /// `taken` 是这一批里已经占下、但可能还没写到盘上的名字——同一封信里两个同名附件
    /// 不能互相覆盖。
    static func uniqueURL(in directory: URL, name: String, taken: Set<String> = []) -> URL {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = name
        var n = 2
        while taken.contains(candidate)
                || FileManager.default.fileExists(atPath: directory.appendingPathComponent(candidate).path) {
            candidate = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            n += 1
        }
        return directory.appendingPathComponent(candidate)
    }

    /// 让用户选一个文件夹。选文件夹这一步就是用户对下载的显式确认。
    @MainActor
    static func pickFolder(count: Int) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "下载到这里"
        panel.message = "选择存放 \(count) 个附件的文件夹"
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        guard await panel.present() == .OK else { return nil }
        return panel.url
    }

    /// 批量下载的结果：存下来的文件、没下成功的附件名。
    struct BatchResult {
        var saved: [URL] = []
        var failed: [String] = []
    }

    /// 把一批附件下载到同一个文件夹，重名自动编号。每完成一个回调一次进度（已完成数）。
    ///
    /// 一个接一个取：Gmail 那边有并发配额，一次并发几十个请求只会换来一串 429。
    @MainActor
    static func download(_ items: [(attachment: Attachment, account: String)], to folder: URL,
                         progress: (Int) -> Void) async -> BatchResult {
        var result = BatchResult()
        var taken: Set<String> = []
        for item in items {
            let url = uniqueURL(in: folder, name: safeName(item.attachment), taken: taken)
            taken.insert(url.lastPathComponent)
            do {
                let data = try await fetch(item.attachment, account: item.account)
                // 写盘挪出主线程：几十 MB 的附件在主线程上写，界面会整个僵住
                try await Task.detached { try data.write(to: url) }.value
                result.saved.append(url)
            } catch {
                result.failed.append(item.attachment.filename)
            }
            progress(result.saved.count + result.failed.count)
        }
        return result
    }

    /// 多选的若干封邮件（或会话）里的全部附件。
    ///
    /// 优先读本地正文缓存，缓存里没有才向 Gmail 取一次完整邮件。返回的第二项是取不到的邮件数。
    ///
    /// 不能拿池子里的 `hasAttachment` 预筛：池子是用 `format=metadata` 取的，只有信头没有 MIME
    /// 结构，那个标记几乎永远是 false，拿它筛会把有附件的信全跳过。
    @MainActor
    static func collect(_ selection: [SelectedThread],
                        conversation: Bool) async -> (items: [(attachment: Attachment, account: String)], failed: Int) {
        var items: [(attachment: Attachment, account: String)] = []
        var failed = 0
        for key in selection {
            if let cached = await MailCache.shared.thread(account: key.accountID, threadID: key.threadID,
                                                          conversation: conversation) {
                items += cached.messages.flatMap(\.attachments).map { ($0, key.accountID) }
                continue
            }
            do {
                let api = GmailAPI(account: key.accountID)
                let raw = conversation
                    ? try await api.getThread(id: key.threadID, format: "full").messages ?? []
                    : [try await api.getMessage(id: key.threadID, format: "full")]
                items += raw.flatMap { MimeParser.attachments($0.payload, messageID: $0.id) }
                    .map { ($0, key.accountID) }
            } catch {
                failed += 1
            }
        }
        return (items, failed)
    }

    /// 附件的文件类型：先看扩展名，再看 MIME，都认不出就当普通数据。
    static func contentType(_ attachment: Attachment) -> UTType {
        let ext = (attachment.filename as NSString).pathExtension
        return (ext.isEmpty ? nil : UTType(filenameExtension: ext))
            ?? UTType(mimeType: attachment.mimeType)
            ?? .data
    }
}

/// 一封邮件的附件区：标题行（带「全部下载」）+ 每个附件一行。
struct AttachmentList: View {
    let attachments: [Attachment]
    let account: String

    private enum BatchState: Equatable {
        case idle
        case running(done: Int, total: Int)
        case finished(folder: URL, urls: [URL])
        case failed(String)
    }

    @State private var batch: BatchState = .idle

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            ForEach(attachments) { att in
                AttachmentChip(attachment: att, account: account)
            }
        }
        .padding(.top, 4)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("附件（\(attachments.count)）").font(.caption).foregroundStyle(.secondary)
            if attachments.count > 1 {
                switch batch {
                case .running(let done, let total):
                    ProgressView().controlSize(.mini)
                    Text("正在下载 \(done)/\(total)").font(.caption).foregroundStyle(.secondary)
                default:
                    Button("全部下载…") { downloadAll() }
                        .buttonStyle(.link)
                        .font(.caption)
                        .help("把这封邮件的所有附件下载到一个文件夹里")
                }
            }
            switch batch {
            case .finished(_, let urls):
                Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting(urls) }
                    .buttonStyle(.link)
                    .font(.caption)
            case .failed(let message):
                Text(message).font(.caption).foregroundStyle(.red).lineLimit(1)
            default:
                EmptyView()
            }
        }
    }

    private func downloadAll() {
        if case .running = batch { return }
        let items = attachments.map { (attachment: $0, account: account) }
        Task {
            guard let folder = await AttachmentFiles.pickFolder(count: items.count) else { return }
            batch = .running(done: 0, total: items.count)
            let result = await AttachmentFiles.download(items, to: folder) { done in
                batch = .running(done: done, total: items.count)
            }
            batch = result.failed.isEmpty
                ? .finished(folder: folder, urls: result.saved)
                : .failed("有 \(result.failed.count) 个附件没下载成功：\(result.failed.joined(separator: "、"))")
        }
    }
}

/// 单个附件行：点击下载到用户选择的位置；也可以直接拖到访达、桌面或别的应用里。
struct AttachmentChip: View {
    let attachment: Attachment
    let account: String
    @State private var isDownloading = false
    @State private var errorText: String?

    var body: some View {
        HStack(spacing: 8) {
            Image(nsImage: NSWorkspace.shared.icon(for: AttachmentFiles.contentType(attachment)))
                .resizable()
                .frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 0) {
                Text(attachment.filename).lineLimit(1)
                Text(attachment.sizeText).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            if isDownloading {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "arrow.down.circle")
            }
        }
        .padding(8)
        .frame(maxWidth: 320, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.3)))
        .contentShape(RoundedRectangle(cornerRadius: 8))
        // 点击和拖拽都交给 AppKit 那层：SwiftUI 的 Button 会把鼠标按下整个吃掉，
        // 挂在它上面的 .onDrag 根本起不来。
        .overlay(AttachmentDragArea(attachment: attachment, account: account, onClick: download))
        .help(errorText ?? "点击下载，或拖到访达 / 桌面")
    }

    private func download() {
        guard !isDownloading else { return }
        // 用系统保存面板让用户确认位置（即用户对下载的显式确认）
        let panel = NSSavePanel()
        panel.nameFieldStringValue = AttachmentFiles.safeName(attachment)
        panel.canCreateDirectories = true
        Task {
            // 挂在当前窗口上当 sheet，不独立弹：窗口在副屏上时独立弹的面板会落到另一块屏，
            // 看起来就是点了没反应
            guard await panel.present() == .OK, let url = panel.url else { return }
            isDownloading = true
            errorText = nil
            do {
                let data = try await AttachmentFiles.fetch(attachment, account: account)
                // 写盘挪出主线程：几十 MB 的附件在主线程上写，界面会整个僵住
                try await Task.detached { try data.write(to: url) }.value
                isDownloading = false
            } catch {
                errorText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                isDownloading = false
            }
        }
    }
}

/// 多选时右栏下方的「下载全部附件」：把选中的这些邮件里的附件一次下到同一个文件夹。
struct SelectionAttachmentsButton: View {
    let selection: [SelectedThread]

    @Setting(\.display.conversationView) private var conversationView

    private enum Phase: Equatable {
        case idle
        case collecting
        case running(done: Int, total: Int)
        case finished(urls: [URL], note: String?)
        case empty
        case failed(String)
    }

    @State private var phase: Phase = .idle

    var body: some View {
        HStack(spacing: 8) {
            switch phase {
            case .collecting:
                ProgressView().controlSize(.small)
                Text("正在查找附件…").font(.caption).foregroundStyle(.secondary)
            case .running(let done, let total):
                ProgressView().controlSize(.small)
                Text("正在下载 \(done)/\(total)").font(.caption).foregroundStyle(.secondary)
            default:
                Button {
                    downloadAll()
                } label: {
                    Label("下载全部附件…", systemImage: "paperclip")
                }
                .help("把选中邮件里的所有附件下载到一个文件夹里")
            }
            switch phase {
            case .finished(let urls, let note):
                Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting(urls) }
                    .buttonStyle(.link)
                if let note { Text(note).font(.caption).foregroundStyle(.red).lineLimit(2) }
            case .empty:
                Text("选中的邮件里没有附件").font(.caption).foregroundStyle(.secondary)
            case .failed(let message):
                Text(message).font(.caption).foregroundStyle(.red).lineLimit(2)
            default:
                EmptyView()
            }
        }
        // 换了一批选择，上一批的结果就不该再挂着
        .onChange(of: selection) { _, _ in
            if case .finished = phase { phase = .idle }
            if phase == .empty { phase = .idle }
        }
    }

    private var isBusy: Bool {
        switch phase {
        case .collecting, .running: return true
        default: return false
        }
    }

    private func downloadAll() {
        guard !isBusy else { return }
        let keys = selection
        let conversation = conversationView
        Task {
            phase = .collecting
            let (items, missed) = await AttachmentFiles.collect(keys, conversation: conversation)
            guard !items.isEmpty else {
                phase = missed > 0 ? .failed("有 \(missed) 封邮件没取到，没找到可下载的附件") : .empty
                return
            }
            // 先查清楚有多少个，再让用户选文件夹——面板上能写明是几个附件
            phase = .idle
            guard let folder = await AttachmentFiles.pickFolder(count: items.count) else { return }
            phase = .running(done: 0, total: items.count)
            let result = await AttachmentFiles.download(items, to: folder) { done in
                phase = .running(done: done, total: items.count)
            }
            var notes: [String] = []
            if missed > 0 { notes.append("\(missed) 封邮件没取到") }
            if !result.failed.isEmpty {
                notes.append("\(result.failed.count) 个附件没下载成功：\(result.failed.joined(separator: "、"))")
            }
            let note = notes.isEmpty ? nil : notes.joined(separator: "；")
            phase = result.saved.isEmpty
                ? .failed(note ?? "没有下载成功的附件")
                : .finished(urls: result.saved, note: note)
        }
    }
}

// MARK: - 拖拽（AppKit）

/// 盖在附件行上的一层 AppKit 视图：按下后挪过几个点就开始拖拽，没挪就当点击。
///
/// 拖出去的是 `NSFilePromiseProvider`（文件承诺）：拖起来的时候什么都不下载，
/// 放到访达 / 桌面之后系统才回头要文件，这时再去 Gmail 取。大附件要好几秒，
/// 拖拽手势等不起；拖了又放回原处也不会白下一趟。
private struct AttachmentDragArea: NSViewRepresentable {
    let attachment: Attachment
    let account: String
    let onClick: () -> Void

    func makeNSView(context: Context) -> DragSourceView {
        let view = DragSourceView()
        update(view)
        return view
    }

    func updateNSView(_ view: DragSourceView, context: Context) { update(view) }

    private func update(_ view: DragSourceView) {
        view.attachment = attachment
        view.account = account
        view.onClick = onClick
    }

    final class DragSourceView: NSView, NSDraggingSource {
        var attachment: Attachment?
        var account = ""
        var onClick: (() -> Void)?

        private var mouseDownEvent: NSEvent?
        private var dragStarted = false
        /// 挪过这么多点才算拖拽，手抖一下的点击不会被当成拖。
        private static let threshold: CGFloat = 4

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            mouseDownEvent = event
            dragStarted = false
        }

        override func mouseDragged(with event: NSEvent) {
            guard !dragStarted, let down = mouseDownEvent, let attachment else { return }
            let dx = event.locationInWindow.x - down.locationInWindow.x
            let dy = event.locationInWindow.y - down.locationInWindow.y
            guard hypot(dx, dy) >= Self.threshold else { return }
            dragStarted = true

            let type = AttachmentFiles.contentType(attachment)
            let delegate = AttachmentPromiseDelegate(attachment: attachment, account: account)
            let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: delegate)
            // delegate 是弱引用；挂在 userInfo 上让它跟着 provider 活到写完文件为止
            provider.userInfo = delegate

            let item = NSDraggingItem(pasteboardWriter: provider)
            let icon = NSWorkspace.shared.icon(for: type)
            let size = NSSize(width: 32, height: 32)
            let origin = convert(down.locationInWindow, from: nil)
            item.setDraggingFrame(NSRect(x: origin.x - size.width / 2, y: origin.y - size.height / 2,
                                         width: size.width, height: size.height),
                                  contents: icon)
            beginDraggingSession(with: [item], event: down, source: self)
        }

        override func mouseUp(with event: NSEvent) {
            defer { mouseDownEvent = nil }
            guard !dragStarted, mouseDownEvent != nil,
                  bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
            onClick?()
        }

        func draggingSession(_ session: NSDraggingSession,
                             sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            context == .outsideApplication ? .copy : []
        }
    }
}

/// 文件承诺的兑现方：目标要文件时才去 Gmail 取附件，写到目标给的位置。
private final class AttachmentPromiseDelegate: NSObject, NSFilePromiseProviderDelegate {
    let attachment: Attachment
    let account: String
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.qualityOfService = .userInitiated
        return q
    }()

    init(attachment: Attachment, account: String) {
        self.attachment = attachment
        self.account = account
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        AttachmentFiles.safeName(attachment)
    }

    func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { queue }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                             completionHandler: @escaping (Error?) -> Void) {
        let attachment = attachment
        let account = account
        // 这个回调跑在上面的队列里；等网络的时候不堵它，取完写完再回报
        Task {
            do {
                let data = try await AttachmentFiles.fetch(attachment, account: account)
                try data.write(to: url)
                completionHandler(nil)
            } catch {
                completionHandler(error)
            }
        }
    }
}
