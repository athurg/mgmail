import AppKit
import ImageIO
import UniformTypeIdentifiers
import WebKit

/// 导出外观选项：改这些选项只重新合成装饰层，不重新渲染 WebKit 正文。
struct MailExportOptions: Equatable {
    var subject = true
    var headers = false
    var windowFrame = false
}

enum MailExportError: LocalizedError {
    case rendering
    case timedOut
    case privacyRules
    case imageEncoding

    var errorDescription: String? {
        switch self {
        case .rendering: return "无法生成邮件预览。"
        case .timedOut: return "邮件正文加载超时，请重试。"
        case .privacyRules: return "无法启用远程内容拦截，请重试。"
        case .imageEncoding: return "无法生成 PNG 图片。"
        }
    }
}

/// 离线渲染单封邮件正文为切片 PDF，与实时阅读器的 WKWebView 和装饰层解耦。
@MainActor
final class MailExportWebRenderer: NSObject, WKNavigationDelegate {
    private let webView: WKWebView
    private var loadContinuation: CheckedContinuation<Void, Error>?
    private var loadTimeout: Task<Void, Never>?
    private var allowsInitialNavigation = true

    init(width: CGFloat) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: width, height: 720),
                            configuration: configuration)
        super.init()
        webView.appearance = NSAppearance(named: .aqua)
        webView.navigationDelegate = self
    }

    func render(html: String, blockRemote: Bool) async throws -> MailExportBody {
        if blockRemote {
            guard let rules = await RemoteContentBlocker.shared.ruleList() else {
                throw MailExportError.privacyRules
            }
            webView.configuration.userContentController.add(rules)
        }
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                loadContinuation = continuation
                loadTimeout = Task { [weak self] in
                    guard (try? await Task.sleep(for: .seconds(15))) != nil else { return }
                    self?.finishLoading(.failure(MailExportError.timedOut))
                    self?.webView.stopLoading()
                }
                webView.loadHTMLString(MessageWebView.Coordinator.wrapForExport(html), baseURL: nil)
            }
        } onCancel: {
            Task { @MainActor in
                self.finishLoading(.failure(CancellationError()))
                self.webView.stopLoading()
            }
        }

        // 允许远程内容时多留一点时间等懒加载图片完成下载与解码；拦截态直接跳过 http(s) 图片，秒出预览。
        // 注意：离线 WKWebView 未挂载到窗口，绝不能调用 requestAnimationFrame（不会收到 VSync 而永久挂起），
        // 需要回流时直接读取 offsetHeight 强制同步排版。
        let waitMs = blockRemote ? 1500 : 4000
        let dimensions = try await webView.callAsyncJavaScript("""
            const images = Array.from(document.images);
            const settleImage = (img) => {
              const src = (img.getAttribute('src') || img.currentSrc || '').trim();
              if (blockRemote && !/^data:/i.test(src)) return Promise.resolve();
              img.loading = 'eager';
              if (img.complete) return img.decode().catch(() => {});
              return new Promise((resolve) => {
                const done = () => img.decode().catch(() => {}).finally(resolve);
                img.addEventListener('load', done, { once: true });
                img.addEventListener('error', resolve, { once: true });
              });
            };
            await Promise.race([
              Promise.all([document.fonts.ready, ...images.map(settleImage)]),
              new Promise((resolve) => setTimeout(resolve, waitMs))
            ]);
            const body = document.body;
            const doc = document.documentElement;
            void body.offsetHeight;
            void doc.offsetHeight;
            return [
              Math.max(body.scrollWidth, doc.scrollWidth),
              Math.max(body.scrollHeight, doc.scrollHeight, Math.ceil(body.getBoundingClientRect().bottom), 1)
            ];
            """, arguments: ["waitMs": waitMs, "blockRemote": blockRemote], in: nil, contentWorld: .defaultClient)
        guard let size = dimensions as? [Double], size.count == 2,
              size.allSatisfy({ $0.isFinite && $0 > 0 }) else { throw MailExportError.rendering }

        // 横向溢出时按阅读宽度等比缩小，同时保留原阅读宽度的折行。
        let scale = min(1, webView.bounds.width / size[0])
        var slices: [MailExportBody.Slice] = []
        var offset: CGFloat = 0
        // 单页高度控制在 10,000pt 以内，避开常见 PDF 阅读器 14,400pt 的单页上限。
        let sliceHeight: CGFloat = 10_000
        while offset < size[1] {
            try Task.checkCancellation()
            let height = min(sliceHeight, size[1] - offset)
            let configuration = WKPDFConfiguration()
            configuration.rect = CGRect(x: 0, y: offset, width: size[0], height: height)
            configuration.allowTransparentBackground = true
            let data = try await webView.pdf(configuration: configuration)
            guard let provider = CGDataProvider(data: data as CFData),
                  let document = CGPDFDocument(provider),
                  document.numberOfPages == 1,
                  let page = document.page(at: 1) else { throw MailExportError.rendering }
            slices.append(.init(page: page, height: height))
            offset += height
        }
        return MailExportBody(slices: slices, width: webView.bounds.width, scale: scale)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let allow = allowsInitialNavigation && action.targetFrame?.isMainFrame == true
            && action.request.url?.absoluteString == "about:blank"
        if allow { allowsInitialNavigation = false }
        decisionHandler(allow ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finishLoading(.success(()))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finishLoading(.failure(error))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        finishLoading(.failure(error))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finishLoading(.failure(MailExportError.rendering))
    }

    private func finishLoading(_ result: Result<Void, Error>) {
        loadTimeout?.cancel()
        loadTimeout = nil
        let continuation = loadContinuation
        loadContinuation = nil
        continuation?.resume(with: result)
    }
}

/// 已经离线渲染好的正文切片，可反复与不同装饰选项快速合成最终 PDF。
struct MailExportBody {
    struct Slice {
        let page: CGPDFPage
        let height: CGFloat
    }

    let slices: [Slice]
    let width: CGFloat
    let scale: CGFloat

    @MainActor
    func compose(message: RenderedMessage, options: MailExportOptions) throws -> MailExportDocument {
        let padding: CGFloat = 16
        // 统一留出足够边距给四周高斯阴影自然衰减到完全透明（仿 macOS 窗口截图）。
        let margin: CGFloat = 36
        let titleBar: CGFloat = options.windowFrame ? 28 : 0
        let panelWidth = width + padding * 2
        let pageWidth = panelWidth + margin * 2

        let header = Self.buildHeaderLines(for: message, options: options)
        let textOptions: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let heights = header.map {
            ceil($0.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                 options: textOptions).height) + 5
        }
        let headerHeight = heights.reduce(0, +)
        let firstInset = margin + titleBar + padding + (header.isEmpty ? 0 : headerHeight + 8)
        let lastInset = margin + padding

        // 仅对末页向上取整，中间页保持精确的缩放后高度，避免横向缩放时页间出现 0.x pt 的白缝。
        let pageHeights: [CGFloat] = slices.indices.map { index in
            let bodyHeight = slices[index].height * scale
            let isLast = index == slices.count - 1
            let raw = bodyHeight
                + (index == 0 ? firstInset : 0)
                + (isLast ? lastInset : 0)
            return isLast ? ceil(raw) : raw
        }
        let fullHeight = pageHeights.reduce(0, +)

        let output = NSMutableData()
        guard let consumer = CGDataConsumer(data: output as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: nil, nil) else {
            throw MailExportError.rendering
        }

        var offset: CGFloat = 0
        for (index, slice) in slices.enumerated() {
            let pageHeight = pageHeights[index]
            let pageBox = CGRect(x: 0, y: 0, width: pageWidth, height: pageHeight)
            var mediaBox = pageBox
            let boxData = Data(bytes: &mediaBox, count: MemoryLayout<CGRect>.size)
            context.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)

            let bottom = pageHeight + offset - fullHeight
            let panel = CGRect(x: margin, y: bottom + margin,
                               width: panelWidth, height: fullHeight - margin * 2)
            Self.drawCard(in: context, panel: panel,
                          titleBar: options.windowFrame ? titleBar : 0)

            let top = index == 0 ? pageHeight - firstInset : pageHeight
            let scaledHeight = slice.height * scale
            let destination = CGRect(x: margin + padding, y: top - scaledHeight,
                                     width: width, height: scaledHeight)
            context.saveGState()
            context.clip(to: destination)
            context.translateBy(x: destination.minX, y: destination.minY)
            context.scaleBy(x: scale, y: scale)
            context.drawPDFPage(slice.page)
            context.restoreGState()

            if index == 0, !header.isEmpty {
                context.saveGState()
                context.translateBy(x: 0, y: pageHeight)
                context.scaleBy(x: 1, y: -1)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
                var y = margin + titleBar + padding
                for (text, height) in zip(header, heights) {
                    text.draw(with: CGRect(x: margin + padding, y: y, width: width, height: height),
                              options: textOptions)
                    y += height
                }
                NSGraphicsContext.restoreGraphicsState()
                context.restoreGState()
            }
            context.endPDFPage()
            offset += pageHeight
        }
        context.closePDF()
        return MailExportDocument(data: output as Data, width: pageWidth, pageHeights: pageHeights)
    }

    @MainActor
    private static func buildHeaderLines(for message: RenderedMessage,
                                         options: MailExportOptions) -> [NSAttributedString] {
        var lines: [NSAttributedString] = []
        if options.subject {
            lines.append(NSAttributedString(
                string: message.subject.isEmpty ? "（无主题）" : message.subject,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 19, weight: .semibold),
                    .foregroundColor: NSColor(white: 0.1, alpha: 1)
                ]
            ))
        }
        if options.headers {
            let from = [message.fromName, message.fromEmail].filter { !$0.isEmpty }
                .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
                .joined(separator: "  ")
            let fields = [("发件人", from)]
                + message.recipientFields.map { ($0.label, $0.value) }
                + [("时间", message.dateText)]
            let style = headerFieldParagraph
            let labelAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: NSColor(white: 0.45, alpha: 1),
                .paragraphStyle: style
            ]
            let valueAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: NSColor(white: 0.2, alpha: 1),
                .paragraphStyle: style
            ]
            for (label, value) in fields where !value.isEmpty {
                let line = NSMutableAttributedString(string: "\(label)\t", attributes: labelAttrs)
                line.append(NSAttributedString(string: value, attributes: valueAttrs))
                lines.append(line)
            }
        }
        return lines
    }

    /// 用制表位对齐标签与内容，折行时第二行对齐到内容列而不是顶到最左。
    private static var headerFieldParagraph: NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        let columnIndent: CGFloat = 48
        paragraph.tabStops = [NSTextTab(textAlignment: .left, location: columnIndent)]
        paragraph.defaultTabInterval = columnIndent
        paragraph.headIndent = columnIndent
        paragraph.lineBreakMode = .byWordWrapping
        return paragraph
    }

    /// 绘制圆角白底卡片与 macOS 窗口截图风格的双层渐隐阴影；`titleBar > 0` 时再叠加窗口标题栏。
    private static func drawCard(in context: CGContext, panel: CGRect, titleBar: CGFloat) {
        let radius: CGFloat = 12
        let shape = CGPath(roundedRect: panel, cornerWidth: radius, cornerHeight: radius, transform: nil)

        // 外圈保持透明，用原生高斯投影画出从卡片边缘向四周逐渐透明过渡的柔和阴影：
        // 第一层是大范围柔和落影，第二层是紧贴圆角边缘的接触影。
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -8), blur: 24,
                          color: CGColor(gray: 0, alpha: 0.24))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.addPath(shape)
        context.fillPath()
        context.restoreGState()

        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -1), blur: 4,
                          color: CGColor(gray: 0, alpha: 0.12))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.addPath(shape)
        context.fillPath()
        context.restoreGState()

        if titleBar > 0 {
            context.saveGState()
            context.addPath(shape)
            context.clip()
            context.setFillColor(CGColor(gray: 0.94, alpha: 1))
            context.fill(CGRect(x: panel.minX, y: panel.maxY - titleBar,
                                width: panel.width, height: titleBar))
            context.setFillColor(CGColor(gray: 0, alpha: 0.08))
            context.fill(CGRect(x: panel.minX, y: panel.maxY - titleBar,
                                width: panel.width, height: 0.5))
            let dots = [CGColor(red: 1, green: 0.37, blue: 0.34, alpha: 1),
                        CGColor(red: 1, green: 0.74, blue: 0.18, alpha: 1),
                        CGColor(red: 0.17, green: 0.77, blue: 0.26, alpha: 1)]
            for (index, color) in dots.enumerated() {
                context.setFillColor(color)
                context.fillEllipse(in: CGRect(x: panel.minX + 12 + CGFloat(index) * 17,
                                               y: panel.maxY - 19, width: 10, height: 10))
            }
            context.restoreGState()
        }

        // 极细半透明轮廓线，贴在纯白背景上时圆角边依然清晰。
        context.saveGState()
        context.setStrokeColor(CGColor(gray: 0, alpha: 0.14))
        context.setLineWidth(0.75)
        context.addPath(shape)
        context.strokePath()
        context.restoreGState()
    }
}

/// 合成完成的矢量导出文档，既用于 PDF 预览与保存，也可按需栅格化为单张或分段 PNG。
struct MailExportDocument: Sendable {
    let data: Data
    let width: CGFloat
    let pageHeights: [CGFloat]

    var height: CGFloat { pageHeights.reduce(0, +) }
    var sizing: MailExportSizing { MailExportSizing(width: width, height: height) }
    var needsPNGSizeChoice: Bool { sizing.needsPNGSizeChoice }
    var pngSections: [Range<Int>] { sizing.pngSections }

    /// 打开底层 PDF 文档（分段导出时可只打开一次并在各段复用）。
    func openPDF() throws -> CGPDFDocument {
        guard let provider = CGDataProvider(data: data as CFData),
              let pdf = CGPDFDocument(provider) else { throw MailExportError.imageEncoding }
        return pdf
    }

    func png(section: Range<Int>? = nil) throws -> Data {
        try png(section: section, using: openPDF())
    }

    func png(section: Range<Int>? = nil, using pdf: CGPDFDocument) throws -> Data {
        let totalHeight = max(1, Int(ceil(height)))
        let region = section ?? 0..<totalHeight
        let scale = sizing.scale(for: section)
        let (pixelWidth, pixelHeight) = sizing.pixelSize(for: section)
        guard let context = CGContext(data: nil, width: pixelWidth, height: pixelHeight,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw MailExportError.imageEncoding
        }
        context.translateBy(x: 0, y: CGFloat(pixelHeight))
        context.scaleBy(x: scale, y: scale)
        var top: CGFloat = 0
        for (index, pageHeight) in pageHeights.enumerated() {
            let end = top + pageHeight
            if end > CGFloat(region.lowerBound), top < CGFloat(region.upperBound) {
                guard let page = pdf.page(at: index + 1) else { throw MailExportError.imageEncoding }
                context.saveGState()
                context.translateBy(x: 0, y: CGFloat(region.lowerBound) - end)
                context.drawPDFPage(page)
                context.restoreGState()
            }
            top = end
        }
        let result = NSMutableData()
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(result, UTType.png.identifier as CFString,
                                                                 1, nil) else {
            throw MailExportError.imageEncoding
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw MailExportError.imageEncoding }
        return result as Data
    }
}
