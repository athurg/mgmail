import AppKit
import ImageIO
import UniformTypeIdentifiers
import WebKit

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

/// Renders the body once, separately from the live reader and from the optional export decorations.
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
                webView.loadHTMLString(MessageWebView.Coordinator.wrap(html), baseURL: nil)
            }
        } onCancel: {
            Task { @MainActor in
                self.finishLoading(.failure(CancellationError()))
                self.webView.stopLoading()
            }
        }

        let dimensions = try await webView.callAsyncJavaScript("""
            const images = Array.from(document.images);
            for (const img of images) img.loading = 'eager';
            await Promise.race([
              Promise.all([document.fonts.ready, ...images.map(img => img.decode().catch(() => {}))]),
              new Promise(resolve => setTimeout(resolve, 2500))
            ]);
            const body = document.body;
            return [
              Math.max(body.scrollWidth, document.documentElement.scrollWidth),
              Math.max(body.scrollHeight, Math.ceil(body.getBoundingClientRect().bottom), 1)
            ];
            """, arguments: [:], in: nil, contentWorld: .defaultClient)
        guard let size = dimensions as? [Double], size.count == 2,
              size.allSatisfy({ $0.isFinite && $0 > 0 }) else { throw MailExportError.rendering }

        // Scale horizontal overflow to fit the export width, retaining the reading width for line wrapping.
        let scale = min(1, webView.bounds.width / size[0])
        var slices: [MailExportBody.Slice] = []
        var offset: CGFloat = 0
        // Keep individual PDF pages below the common viewer limit of 14,400 points.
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
        let margin: CGFloat = options.windowFrame ? 12 : 0
        let titleBar: CGFloat = options.windowFrame ? 28 : 0
        let panelWidth = width + padding * 2
        let pageWidth = panelWidth + margin * 2

        var header: [NSAttributedString] = []
        if options.subject {
            header.append(NSAttributedString(
                string: message.subject.isEmpty ? "（无主题）" : message.subject,
                attributes: [.font: NSFont.systemFont(ofSize: 19, weight: .semibold),
                             .foregroundColor: NSColor.black]
            ))
        }
        if options.headers {
            let from = [message.fromName, message.fromEmail].filter { !$0.isEmpty }
                .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
                .joined(separator: "  ")
            let fields = [("发件人", from)] + message.recipientFields.map { ($0.label, $0.value) }
                + [("时间", message.dateText)]
            header += fields.filter { !$0.1.isEmpty }.map { label, value in
                NSAttributedString(string: "\(label)  \(value)", attributes: [
                    .font: NSFont.systemFont(ofSize: 12),
                    .foregroundColor: NSColor(white: 0.25, alpha: 1),
                    .paragraphStyle: Self.wrappingParagraph
                ])
            }
        }

        let textOptions: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let heights = header.map {
            ceil($0.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                 options: textOptions).height) + 5
        }
        let headerHeight = heights.reduce(0, +)
        let firstInset = margin + titleBar + padding + (header.isEmpty ? 0 : headerHeight + 8)
        let lastInset = margin + padding
        let pageHeights = slices.indices.map { index in
            ceil(slices[index].height * scale)
                + (index == 0 ? firstInset : 0)
                + (index == slices.count - 1 ? lastInset : 0)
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
            if options.windowFrame {
                Self.drawFrame(in: context, panel: panel, titleBar: titleBar)
            } else {
                context.setFillColor(CGColor(gray: 1, alpha: 1))
                context.fill(pageBox)
            }

            let top = index == 0 ? pageHeight - firstInset : pageHeight
            let destination = CGRect(x: margin + padding, y: top - slice.height * scale,
                                     width: width, height: slice.height * scale)
            context.saveGState()
            context.clip(to: destination)
            context.translateBy(x: destination.minX, y: destination.minY)
            context.scaleBy(x: scale, y: scale)
            context.drawPDFPage(slice.page)
            context.restoreGState()

            if index == 0 {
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

    private static var wrappingParagraph: NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byCharWrapping
        return paragraph
    }

    private static func drawFrame(in context: CGContext, panel: CGRect, titleBar: CGFloat) {
        let shape = CGPath(roundedRect: panel, cornerWidth: 12, cornerHeight: 12, transform: nil)
        for spread in stride(from: 8.0, through: 1.0, by: -1) {
            let shadow = panel.insetBy(dx: -spread, dy: -spread).offsetBy(dx: 0, dy: -2)
            context.setFillColor(CGColor(gray: 0, alpha: 0.025))
            context.addPath(CGPath(roundedRect: shadow, cornerWidth: 12 + spread,
                                   cornerHeight: 12 + spread, transform: nil))
            context.fillPath()
        }
        context.saveGState()
        context.addPath(shape)
        context.clip()
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(panel)
        context.setFillColor(CGColor(gray: 0.94, alpha: 1))
        context.fill(CGRect(x: panel.minX, y: panel.maxY - titleBar,
                            width: panel.width, height: titleBar))
        let dots = [CGColor(red: 1, green: 0.37, blue: 0.34, alpha: 1),
                    CGColor(red: 1, green: 0.74, blue: 0.18, alpha: 1),
                    CGColor(red: 0.17, green: 0.77, blue: 0.26, alpha: 1)]
        for (index, color) in dots.enumerated() {
            context.setFillColor(color)
            context.fillEllipse(in: CGRect(x: panel.minX + 12 + CGFloat(index) * 17,
                                           y: panel.maxY - 19, width: 10, height: 10))
        }
        context.restoreGState()
        context.setStrokeColor(CGColor(gray: 0.76, alpha: 1))
        context.setLineWidth(0.7)
        context.addPath(shape)
        context.strokePath()
    }
}

struct MailExportDocument: Sendable {
    let data: Data
    let width: CGFloat
    let pageHeights: [CGFloat]

    var height: CGFloat { pageHeights.reduce(0, +) }
    // Bound allocation as well as dimensions, including for a wide reading window.
    private var maxPixelHeight: CGFloat { min(16_384, floor(32_000_000 / ceil(width * 2))) }
    var needsPNGSizeChoice: Bool { height * 2 > maxPixelHeight }

    var pngSections: [Range<Int>] {
        let step = max(1, Int(maxPixelHeight / 2))
        return stride(from: 0, to: Int(height), by: step).map { $0..<min($0 + step, Int(height)) }
    }

    func png(section: Range<Int>? = nil) throws -> Data {
        guard let provider = CGDataProvider(data: data as CFData),
              let pdf = CGPDFDocument(provider) else { throw MailExportError.imageEncoding }
        let region = section ?? 0..<Int(height)
        let scale = min(2, maxPixelHeight / CGFloat(region.count))
        let pixelWidth = max(1, Int(ceil(width * scale)))
        let pixelHeight = max(1, Int(ceil(CGFloat(region.count) * scale)))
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
