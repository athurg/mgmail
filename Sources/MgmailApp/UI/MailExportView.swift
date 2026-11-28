import PDFKit
import SwiftUI
import UniformTypeIdentifiers

struct MailExportRequest: Identifiable {
    var id: String { message.id }
    let message: RenderedMessage
    let bodyWidth: CGFloat
    let blockRemote: Bool

    @MainActor
    init(message: RenderedMessage, account: String, bodyWidth: CGFloat, mailStore: MailStore) {
        self.message = message
        self.bodyWidth = bodyWidth
        blockRemote = !SettingsStore.shared.current.display.loadRemoteContentByDefault
            && !mailStore.allowsRemoteContent(account: account, messageID: message.id)
    }

    var filename: String {
        let title = message.subject.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = title.components(separatedBy: CharacterSet.controlCharacters
            .union(CharacterSet(charactersIn: "/:")))
        let cleaned = String(parts.joined(separator: "-").prefix(80))
        return cleaned.isEmpty || cleaned.hasPrefix(".") ? "邮件长截图" : cleaned
    }
}

struct MailExportView: View {
    let request: MailExportRequest

    @Environment(\.dismiss) private var dismiss
    @State private var options = MailExportOptions()
    @State private var bodyPDF: MailExportBody?
    @State private var document: MailExportDocument?
    @State private var renderError: String?
    @State private var actionError: String?
    @State private var status: String?
    @State private var busy = false
    @State private var retry = 0
    @State private var choosePNGSize = false

    private enum Format {
        case pdf, png, splitPNG

        var type: UTType { self == .pdf ? .pdf : .png }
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
                .frame(width: 178)
            }

            Divider()
            HStack(spacing: 10) {
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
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
        .frame(idealWidth: 810, idealHeight: 590)
        .frame(minWidth: 650, minHeight: 480)
        .task(id: retry) { await render() }
        .onChange(of: options) { _, _ in
            status = nil
            compose()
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
            MailExportPDFPreview(data: document.data, pageWidth: document.width)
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
        let renderer = MailExportWebRenderer(width: request.bodyWidth)
        do {
            bodyPDF = try await renderer.render(html: request.message.bodyHTML, blockRemote: request.blockRemote)
            try Task.checkCancellation()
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
            let png = try await Task.detached(priority: .userInitiated) { try document.png() }.value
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
                status = "已导出 \(count) 张图片"
                return
            }

            let panel = NSSavePanel()
            panel.allowedContentTypes = [format.type]
            panel.nameFieldStringValue = filename
            panel.canCreateDirectories = true
            guard await present(panel) == .OK, let url = panel.url else { return }
            try await Task.detached(priority: .userInitiated) {
                let data = format == .pdf ? document.data : try document.png()
                try data.write(to: url, options: .atomic)
            }.value
            status = format == .pdf ? "已导出 PDF" : "已导出 PNG"
        }
    }

    private func present(_ panel: NSSavePanel) async -> NSApplication.ModalResponse {
        guard let host = NSApp.keyWindow, host.isSheet, host.attachedSheet == nil else {
            return await panel.present()
        }
        return await withCheckedContinuation { continuation in
            panel.beginSheetModal(for: host) { continuation.resume(returning: $0) }
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        busy = true
        status = nil
        Task {
            defer { busy = false }
            do { try await action() }
            catch { actionError = error.localizedDescription }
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
        let sections = document.pngSections
        let digits = max(2, String(sections.count).count)
        for (index, section) in sections.enumerated() {
            let number = String(format: "%0*d", digits, index + 1)
            let url = staged.appendingPathComponent("\(filename)-\(number).png")
            try document.png(section: section).write(to: url)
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

private struct MailExportPDFPreview: NSViewRepresentable {
    let data: Data
    let pageWidth: CGFloat

    func makeNSView(context: Context) -> MailExportPDFView {
        let view = MailExportPDFView()
        view.displayMode = .singlePageContinuous
        view.displaysPageBreaks = true
        view.pageBreakMargins = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        view.backgroundColor = .windowBackgroundColor
        view.minScaleFactor = 0.01
        view.maxScaleFactor = 4
        return view
    }

    func updateNSView(_ view: MailExportPDFView, context: Context) {
        guard view.loadedData != data else { return }
        view.loadedData = data
        view.exportPageWidth = pageWidth
        view.document = PDFDocument(data: data)
        view.fitWidth()
        view.goToFirstPage(nil)
    }
}

private final class MailExportPDFView: PDFView {
    var loadedData: Data?
    var exportPageWidth: CGFloat = 0

    override func layout() {
        super.layout()
        fitWidth()
    }

    func fitWidth() {
        guard exportPageWidth > 0, bounds.width > 40 else { return }
        let fit = min(1, (bounds.width - 36) / exportPageWidth)
        if abs(scaleFactor - fit) > 0.001 { scaleFactor = fit }
    }
}
