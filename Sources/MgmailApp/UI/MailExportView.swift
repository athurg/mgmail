import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MailExportRequest: Identifiable {
    var id: String { message.id }
    let message: RenderedMessage
    let bodyWidth: CGFloat
    /// 初始是否拦截远程内容：严格跟随当前邮件本身的加载状态，绝不默认放开。
    let blockRemote: Bool
    /// 正文里是否包含 http(s) 远程资源链接（有才在导出面板显示远程图片切换按钮）。
    let hasRemoteResources: Bool

    @MainActor
    init(message: RenderedMessage, account: String, bodyWidth: CGFloat, mailStore: MailStore) {
        self.message = message
        self.bodyWidth = bodyWidth
        blockRemote = !SettingsStore.shared.current.display.allowsRemoteContent(from: message.fromEmail)
            && !mailStore.allowsRemoteContent(account: account, messageID: message.id)
        hasRemoteResources = MailExportHTML.hasRemoteResources(message.bodyHTML)
    }

    var filename: String {
        MailExportNaming.filename(for: message.subject)
    }
}

struct MailExportView: View {
    let request: MailExportRequest

    @Environment(\.dismiss) private var dismiss
    @State private var options = MailExportOptions()
    /// 本次导出预览是否加载远程图片，初始与邮件本身状态保持一致。
    @State private var loadRemoteImages: Bool
    @State private var bodyPDF: MailExportBody?
    @State private var document: MailExportDocument?
    @State private var renderError: String?
    @State private var actionError: String?
    @State private var status: String?
    @State private var busy = false
    @State private var retry = 0
    @State private var choosePNGSize = false
    @State private var actionTask: Task<Void, Never>?
    /// 弱引用当前导出 sheet 对应的 NSWindow，让保存面板稳稳挂在它上面，同时避免强引用泄漏窗口。
    @State private var hostWindowBox = WeakWindowBox()

    init(request: MailExportRequest) {
        self.request = request
        _loadRemoteImages = State(initialValue: !request.blockRemote)
    }

    private enum Format {
        case pdf, png, splitPNG

        var type: UTType { self == .pdf ? .pdf : .png }
    }

    private struct RenderKey: Equatable {
        let retry: Int
        let loadRemoteImages: Bool
    }

    private var renderKey: RenderKey {
        RenderKey(retry: retry, loadRemoteImages: loadRemoteImages)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("邮件长截图").font(.headline)
                Spacer()
            }
            .padding(16)
            Divider()

            HStack(spacing: 0) {
                preview.frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                VStack(alignment: .leading, spacing: 14) {
                    Toggle("邮件主题", isOn: $options.subject)
                    Toggle("邮件头", isOn: $options.headers)
                    Toggle("窗口轮廓", isOn: $options.windowFrame)
                    if options.headers {
                        Text("包含发件人、收件人和时间，以及邮件中有记录的抄送、密送。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if request.hasRemoteResources {
                        Divider()
                        VStack(alignment: .leading, spacing: 8) {
                            Button {
                                status = nil
                                loadRemoteImages.toggle()
                            } label: {
                                Label(loadRemoteImages ? "隐藏远程图片" : "加载远程图片",
                                      systemImage: loadRemoteImages ? "eye.slash" : "photo")
                                    .frame(maxWidth: .infinity)
                            }
                            .controlSize(.small)
                            Text(loadRemoteImages
                                 ? "当前预览已加载远程图片（仅作用于本次截图）。"
                                 : "已拦截远程图片以保护隐私，点此仅在本次截图中加载。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer()
                    if let document, document.pageHeights.count > 1 {
                        Text("这封邮件较长，PDF 将按预览导出为 \(document.pageHeights.count) 页。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.checkbox)
                .disabled(busy)
                .padding(16)
                .frame(width: 196)
            }

            Divider()
            HStack(spacing: 10) {
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(busy)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                if let status { Text(status).font(.caption).foregroundStyle(.secondary) }
                Button("复制图片") { copyImage() }
                    .disabled(document == nil || busy)
                Group {
                    Button("导出为 PNG…") {
                        guard let document else { return }
                        if document.needsPNGSizeChoice { choosePNGSize = true }
                        else { save(.png) }
                    }
                    Button("导出为 PDF…") { save(.pdf) }
                }
                .disabled(document == nil || busy)
            }
            .padding(14)
            .confirmationDialog("这封邮件超过了单张 PNG 的原始尺寸", isPresented: $choosePNGSize) {
                Button("缩小为一张 PNG") { save(.png) }
                Button("分成多张 PNG") { save(.splitPNG) }
                Button("取消", role: .cancel) {}
            } message: {
                Text("缩小会保留完整正文。分图会保留原有清晰度。")
            }
        }
        .background(ExportWindowProbe(box: hostWindowBox))
        .frame(idealWidth: 830, idealHeight: 590)
        .frame(minWidth: 670, minHeight: 480)
        .task(id: renderKey) { await render() }
        .onChange(of: options) { _, _ in
            status = nil
            compose()
        }
        .onDisappear {
            actionTask?.cancel()
            actionTask = nil
        }
        .alert("导出失败", isPresented: Binding(
            get: { actionError != nil }, set: { if !$0 { actionError = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
    }

    @ViewBuilder
    private var preview: some View {
        if let document {
            MailExportCanvasPreview(document: document)
                .background(TransparentCheckerboard())
                .accessibilityLabel("邮件导出预览")
        } else if let renderError {
            VStack(spacing: 12) {
                Text(renderError).multilineTextAlignment(.center)
                Button("重试") { retry += 1 }
            }
            .padding()
        } else {
            ProgressView("正在生成预览…")
        }
    }

    private func render() async {
        renderError = nil
        bodyPDF = nil
        document = nil
        let renderer = MailExportWebRenderer(width: request.bodyWidth)
        do {
            let rendered = try await renderer.render(html: request.message.bodyHTML,
                                                     blockRemote: !loadRemoteImages)
            try Task.checkCancellation()
            bodyPDF = rendered
            compose()
        } catch {
            guard !Task.isCancelled else { return }
            renderError = error.localizedDescription
        }
    }

    private func compose() {
        guard let bodyPDF else { return }
        do {
            document = try bodyPDF.compose(message: request.message, options: options)
            renderError = nil
        } catch {
            document = nil
            renderError = error.localizedDescription
        }
    }

    private func copyImage() {
        guard let document else { return }
        perform {
            let png = try await Task.detached(priority: .userInitiated) {
                try autoreleasepool { try document.png() }
            }.value
            try Task.checkCancellation()
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.setData(png, forType: .png) else {
                throw MailExportError.imageEncoding
            }
            status = document.needsPNGSizeChoice ? "已复制缩小后的图片" : "已复制图片"
        }
    }

    private func save(_ format: Format) {
        guard let document else { return }
        let filename = options.subject ? request.filename : "邮件长截图"
        perform {
            if format == .splitPNG {
                let panel = NSOpenPanel()
                panel.message = "选择存放分段图片的位置"
                panel.prompt = "选择文件夹"
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.canCreateDirectories = true
                guard await present(panel) == .OK, let parent = panel.url else { return }
                let count = try await Task.detached(priority: .userInitiated) {
                    try Self.savePNGSections(document, to: parent, filename: filename)
                }.value
                try Task.checkCancellation()
                status = "已导出 \(count) 张图片"
                return
            }

            let panel = NSSavePanel()
            panel.allowedContentTypes = [format.type]
            panel.nameFieldStringValue = filename
            panel.canCreateDirectories = true
            guard await present(panel) == .OK, let url = panel.url else { return }
            try await Task.detached(priority: .userInitiated) {
                let data: Data = try autoreleasepool {
                    format == .pdf ? document.data : try document.png()
                }
                try Task.checkCancellation()
                try data.write(to: url, options: .atomic)
            }.value
            try Task.checkCancellation()
            status = format == .pdf ? "已导出 PDF" : "已导出 PNG"
        }
    }

    private func present(_ panel: NSSavePanel) async -> NSApplication.ModalResponse {
        if let host = hostWindowBox.window, host.isVisible, host.attachedSheet == nil {
            return await withCheckedContinuation { continuation in
                panel.beginSheetModal(for: host) { continuation.resume(returning: $0) }
            }
        }
        if let host = NSApp.keyWindow, host.isSheet, host.attachedSheet == nil {
            return await withCheckedContinuation { continuation in
                panel.beginSheetModal(for: host) { continuation.resume(returning: $0) }
            }
        }
        return await panel.present()
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        actionTask?.cancel()
        busy = true
        status = nil
        actionTask = Task {
            defer {
                busy = false
                actionTask = nil
            }
            do {
                try await action()
            } catch is CancellationError {
                // 视图已关闭或任务被取消，不弹错误框
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    nonisolated private static func savePNGSections(_ document: MailExportDocument, to parent: URL,
                                                    filename: String) throws -> Int {
        let manager = FileManager.default
        let temporary = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                        appropriateFor: parent, create: true)
        defer { try? manager.removeItem(at: temporary) }
        let staged = temporary.appendingPathComponent("PNG", isDirectory: true)
        try manager.createDirectory(at: staged, withIntermediateDirectories: false)
        let pdf = try document.openPDF()
        let sections = document.pngSections
        let digits = max(2, String(sections.count).count)
        for (index, section) in sections.enumerated() {
            try Task.checkCancellation()
            try autoreleasepool {
                let number = String(format: "%0*d", digits, index + 1)
                let url = staged.appendingPathComponent("\(filename)-\(number).png")
                try document.png(section: section, using: pdf).write(to: url)
            }
        }
        let stem = "\(filename)（长截图）"
        var destination = parent.appendingPathComponent(stem, isDirectory: true)
        var suffix = 2
        while manager.fileExists(atPath: destination.path) {
            destination = parent.appendingPathComponent("\(stem) \(suffix)", isDirectory: true)
            suffix += 1
        }
        try manager.moveItem(at: staged, to: destination)
        return sections.count
    }
}

private final class WeakWindowBox {
    weak var window: NSWindow?
}

/// 捕获当前视图所在的 NSWindow（弱引用），供导出保存面板精准挂载到本 sheet 上。
private struct ExportWindowProbe: NSViewRepresentable {
    let box: WeakWindowBox

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onWindowChange = { [box] in box.window = $0 }
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        box.window = nsView.window
    }

    final class ProbeView: NSView {
        var onWindowChange: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?(window)
        }
    }
}

/// 透明底预览视图：直接用 CoreGraphics 绘制 PDF 页面，衬以柔和棋盘格底纹。
///
/// 不用 `PDFKit.PDFView`：它会强制给每一页铺一块纯白纸底，看不出外圈透明通道与圆角渐隐阴影。
private struct MailExportCanvasPreview: NSViewRepresentable {
    let document: MailExportDocument

    func makeNSView(context: Context) -> MailExportPreviewScrollView {
        MailExportPreviewScrollView()
    }

    func updateNSView(_ view: MailExportPreviewScrollView, context: Context) {
        view.update(document: document)
    }
}

/// 柔和的透明底棋盘格（自适应浅色 / 深色外观），让外圈渐隐阴影一目了然又不抢正文。
private struct TransparentCheckerboard: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Canvas { context, size in
            let light = colorScheme == .dark ? Color(white: 0.20) : Color(white: 0.96)
            let dark = colorScheme == .dark ? Color(white: 0.165) : Color(white: 0.91)
            let tile: CGFloat = 8
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(light))
            var path = Path()
            let cols = Int(ceil(size.width / tile))
            let rows = Int(ceil(size.height / tile))
            for row in 0..<rows {
                for col in 0..<cols where (row + col).isMultiple(of: 2) {
                    path.addRect(CGRect(x: CGFloat(col) * tile, y: CGFloat(row) * tile,
                                        width: tile, height: tile))
                }
            }
            context.fill(path, with: .color(dark))
        }
    }
}

private final class MailExportPreviewScrollView: NSScrollView {
    private let canvas = MailExportPreviewCanvasView()
    private var loadedData: Data?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        drawsBackground = false
        contentView.drawsBackground = false
        borderType = .noBorder
        documentView = canvas
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(document: MailExportDocument) {
        guard loadedData != document.data else { return }
        loadedData = document.data
        canvas.setDocument(document)
        layoutCanvas()
        contentView.scroll(to: .zero)
        reflectScrolledClipView(contentView)
    }

    override func layout() {
        super.layout()
        layoutCanvas()
    }

    private func layoutCanvas() {
        let clipSize = contentView.bounds.size
        guard clipSize.width > 0 else { return }
        canvas.fit(to: clipSize)
    }
}

private final class MailExportPreviewCanvasView: NSView {
    private var pdf: CGPDFDocument?
    private var pageWidth: CGFloat = 0
    private var pageHeights: [CGFloat] = []
    private var scale: CGFloat = 1
    private var contentOrigin: CGPoint = .zero
    private let inset: CGFloat = 12

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    func setDocument(_ document: MailExportDocument) {
        pdf = try? document.openPDF()
        pageWidth = document.width
        pageHeights = document.pageHeights
        needsDisplay = true
    }

    func fit(to viewport: CGSize) {
        guard pageWidth > 0 else { return }
        let availableWidth = max(40, viewport.width - inset * 2)
        let newScale = min(1, availableWidth / pageWidth)
        let totalHeight = pageHeights.reduce(0, +)
        let scaledWidth = pageWidth * newScale
        let scaledHeight = totalHeight * newScale
        let frameWidth = max(viewport.width, scaledWidth + inset * 2)
        let frameHeight = max(viewport.height, scaledHeight + inset * 2)
        let originX = max(inset, floor((frameWidth - scaledWidth) / 2))
        let originY = scaledHeight + inset * 2 < viewport.height
            ? max(inset, floor((viewport.height - scaledHeight) / 2))
            : inset

        let newSize = CGSize(width: frameWidth, height: frameHeight)
        if abs(scale - newScale) > 0.001 || contentOrigin != CGPoint(x: originX, y: originY) || frame.size != newSize {
            scale = newScale
            contentOrigin = CGPoint(x: originX, y: originY)
            frame = NSRect(origin: .zero, size: newSize)
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let pdf, let context = NSGraphicsContext.current?.cgContext else { return }
        context.interpolationQuality = .high
        var top = contentOrigin.y
        for (index, rawHeight) in pageHeights.enumerated() {
            let scaledHeight = rawHeight * scale
            let pageRect = CGRect(x: contentOrigin.x, y: top,
                                  width: pageWidth * scale, height: scaledHeight)
            if pageRect.intersects(dirtyRect), let page = pdf.page(at: index + 1) {
                context.saveGState()
                context.translateBy(x: pageRect.minX, y: pageRect.maxY)
                context.scaleBy(x: scale, y: -scale)
                context.drawPDFPage(page)
                context.restoreGState()
            }
            top += scaledHeight
        }
    }
}
