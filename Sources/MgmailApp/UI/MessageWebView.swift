import SwiftUI
import WebKit

/// 编译并缓存「阻止远程内容」的规则列表（仿 Mail 的默认拦截跟踪像素）。
/// 只拦截 http(s) 资源，保留 data: 内联图片。
///
/// 跟着 WebKit 待在主线程上：`WKContentRuleListStore` 整套都是主线程隔离的。
@MainActor
final class RemoteContentBlocker {
    static let shared = RemoteContentBlocker()

    /// 缓存的是「编译这件事」而不是编译结果。
    ///
    /// 缓存结果的话，切换邮件时几封正文同时来要规则，都会看到「还没有」而各编一遍——
    /// await 之间是可以被插进来的，`@MainActor` 挡不住这种重入。
    /// 存下任务就只会编译一次，后来的都在同一个任务上等。
    private var compilation: Task<WKContentRuleList?, Never>?

    private static let ruleJSON = """
    [{"trigger":{"url-filter":"^https?://","resource-type":["image","style-sheet","script","font","media","raw","svg-document"]},"action":{"type":"block"}}]
    """

    func ruleList() async -> WKContentRuleList? {
        if let compilation { return await compilation.value }
        let task = Task { @MainActor () -> WKContentRuleList? in
            guard let store = WKContentRuleListStore.default() else { return nil }
            return await withCheckedContinuation { cont in
                store.compileContentRuleList(forIdentifier: "block-remote",
                                             encodedContentRuleList: Self.ruleJSON) { list, _ in
                    cont.resume(returning: list)
                }
            }
        }
        compilation = task
        return await task.value
    }
}

/// WKWebView 子类：纵向滚轮事件不自己消费，转发给外层 SwiftUI ScrollView，
/// 这样在多封邮件的会话里滚动时是整体滚动，而不是只滚动鼠标下的那一封。
///
/// 横向的那一半得留下来自己滚。外层 ScrollView 只有纵轴，横向事件递出去就是石沉大海，
/// 而超出窗口宽度的正文（宽表格、大图、不折行的长串）本来就只有这一条路能看全。
final class PassthroughWebView: WKWebView {
    /// 正文这会儿有没有超出可视宽度，由页面脚本量出来告诉我们。
    ///
    /// 没超出就不该截胡横滑：那时候自己滚不动，事件却也到不了外层，
    /// 触控板上斜着滑一下会莫名其妙地卡住。
    var hasHorizontalOverflow = false

    /// 这一串滚动事件是不是自己留着横滚。
    ///
    /// 手势一开始就定下来，中途不改主意：滑动很少是正南正北的，逐个事件判断的话
    /// 一次滑动会在自己和外层之间来回跳，内容一顿一顿的。
    private var keepsGesture = false

    override func scrollWheel(with event: NSEvent) {
        // 触控板手势在 .began 那一下定方向，后续的 .changed 和惯性滑行都沿用；
        // 传统滚轮没有 phase，每个事件各自判断。
        if event.phase == .began || (event.phase.isEmpty && event.momentumPhase.isEmpty) {
            keepsGesture = wantsHorizontalScroll(event)
        }
        if keepsGesture {
            super.scrollWheel(with: event)
        } else {
            nextResponder?.scrollWheel(with: event)
        }
    }

    /// 这一下是不是冲着横向来的：正文确实横向溢出，且手势偏横——
    /// 或者按住了 shift，那是只有一个滚轮的鼠标表达「横着滚」的方式。
    private func wantsHorizontalScroll(_ event: NSEvent) -> Bool {
        guard hasHorizontalOverflow else { return false }
        if event.modifierFlags.contains(.shift) { return true }
        return abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
    }
}

/// 正文 WebView 的回收站：用完的不销毁，洗干净留给下一封。
///
/// 每个新建的 WKWebView 都要 WebKit 给它配一个渲染进程、把本机装的字体挨个登记过去，
/// 这些全在主线程上——拿真实数据量下来，点一封邮件主线程要忙的那段时间里，
/// 三分之一以上花在这儿，而且和邮件多大、列表多长都没关系，每点一下交一次。
/// 留着用过的那个，进程和字体都是现成的，下一封只是往里换一页内容。
@MainActor
enum WebViewPool {
    private static var idle: [PassthroughWebView] = []
    /// 最多留几个闲着的。一串会话展开好几封时会同时用掉几个，再多留就是白占内存。
    private static let capacity = 4

    static func take() -> PassthroughWebView {
        idle.popLast() ?? make()
    }

    /// 还回来：先换成空白页，再入库。
    ///
    /// 不清的话，下一封拿到它的那一瞬间，上面还是上一封的正文。
    static func recycle(_ view: PassthroughWebView) {
        view.navigationDelegate = nil
        view.stopLoading()
        view.hasHorizontalOverflow = false
        guard idle.count < capacity else { return }
        view.loadHTMLString("", baseURL: nil)
        idle.append(view)
    }

    /// 提前备好一个，第一封邮件也不必等渲染进程冷启动。
    static func warmUp() {
        guard idle.isEmpty else { return }
        let view = make()
        view.loadHTMLString("", baseURL: nil)
        idle.append(view)
    }

    private static func make() -> PassthroughWebView {
        let view = PassthroughWebView(frame: .zero, configuration: WKWebViewConfiguration())
        view.setValue(false, forKey: "drawsBackground") // 透明背景，融入 SwiftUI
        return view
    }
}

/// 正文卡片的高度记忆与 WebKit 预热。
///
/// 正文要等 HTML 解析完、脚本回报高度之后才撑得开——在此之前卡片只有初始高度，
/// 用户看到的就是「标题已经换了，正文却空着」。这里从两头缩短那段空白：
/// 提前把渲染进程拉起来（见 `WebViewPool`），并记住每封邮件量到过的高度，
/// 再打开时直接按那个高度铺开。
@MainActor
enum MessageBodyLayout {
    private static var heights: [String: CGFloat] = [:]
    /// 与 `heights` 同步维护的写入顺序，用来把它裁在上限之内。
    private static var order: [String] = []
    /// 记多少封的高度。这只是个开屏加速的提示值，记不住最多是正文先塌一下再撑开，
    /// 所以没必要为它无限占着内存——长期开着的窗口会一直往里加。
    private static let capacity = 400

    static func height(for messageID: String) -> CGFloat {
        heights[messageID] ?? 40
    }

    static func remember(_ height: CGFloat, for messageID: String) {
        if heights.updateValue(height, forKey: messageID) == nil {
            order.append(messageID)
        }
        guard order.count > capacity else { return }
        let drop = order.count - capacity
        for old in order.prefix(drop) { heights.removeValue(forKey: old) }
        order.removeFirst(drop)
    }

    /// 提前把 WebKit 的渲染进程拉起来，第一封邮件的正文就不必等进程冷启动。
    static func warmUp() {
        WebViewPool.warmUp()
    }
}

/// 用 WKWebView 渲染邮件 HTML 正文，自适应高度，默认拦截远程内容。
struct MessageWebView: NSViewRepresentable {
    let html: String
    let blockRemote: Bool
    /// 用来记住这封正文的高度，下次打开直接按它铺开。
    var messageID: String = ""
    @Binding var height: CGFloat
    var textReader: TextReader?
    var translation: MailTranslationDOM.Translation?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> WKWebView {
        // 从回收站领一个（见 `WebViewPool`），没有闲着的才新建
        let webView = WebViewPool.take()
        // 让页面能把内容高度变化（图片加载、布局变动）回传给宿主。
        webView.configuration.userContentController.add(context.coordinator, name: "heightChanged")
        webView.navigationDelegate = context.coordinator
        textReader?.webView = webView
        context.coordinator.load(in: webView)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        let translationChanged = context.coordinator.parent.translation != translation
        context.coordinator.parent = self
        // html 或 blockRemote 变化时重新加载
        if context.coordinator.lastHTML != html || context.coordinator.lastBlockRemote != blockRemote {
            context.coordinator.load(in: webView)
        } else if translationChanged {
            context.coordinator.updateTranslation(in: webView)
        }
    }

    /// 视图销毁时移除脚本消息处理器，避免 userContentController 强引用 coordinator 泄漏；
    /// web view 本身不扔，还给回收站。
    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "heightChanged")
        if let reader = coordinator.parent.textReader, reader.webView === webView {
            reader.webView = nil
        }
        if let reusable = webView as? PassthroughWebView {
            WebViewPool.recycle(reusable)
        }
    }

    @MainActor
    final class TextReader: ObservableObject {
        fileprivate weak var webView: WKWebView?
        @Published var rejectedTranslation: MailTranslationDOM.Translation?

        func read() async throws -> [String] {
            guard let webView, let coordinator = webView.navigationDelegate as? Coordinator,
                  coordinator.parent.textReader === self else { throw ReadError.pageNotReady }
            return try await coordinator.readText(in: webView)
        }

        fileprivate enum ReadError: LocalizedError {
            case pageNotReady

            var errorDescription: String? { "正文尚未加载完成，请稍后重试。" }
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var parent: MessageWebView
        var lastHTML: String?
        var lastBlockRemote: Bool?
        /// 自己发起的那一次加载，以及它的页面是不是已经换上来了。
        ///
        /// web view 是复用的（见 `WebViewPool`），接手时上面可能还有上一封没走干净的
        /// 尾巴：迟到的高度回报、回收时那张空白页的加载完成。只认自己这一页的，
        /// 否则这封信会先按别人的高度铺一下。
        private var navigation: WKNavigation?
        private var committed = false
        private var loadID = UUID()

        init(_ parent: MessageWebView) { self.parent = parent }

        @MainActor
        fileprivate func readText(in webView: WKWebView) async throws -> [String] {
            guard committed, let navigation else { throw TextReader.ReadError.pageNotReady }
            let result: Any = try await withCheckedThrowingContinuation { continuation in
                webView.callAsyncJavaScript(
                    MailTranslationDOM.read, in: nil, in: .defaultClient
                ) { continuation.resume(with: $0) }
            }
            guard committed, navigation === self.navigation, webView.navigationDelegate === self,
                  let text = result as? [String] else { throw TextReader.ReadError.pageNotReady }
            return text
        }

        @MainActor
        fileprivate func updateTranslation(in webView: WKWebView) {
            guard committed, let navigation else { return }
            let translation = parent.translation
            let arguments: [String: Any] = [
                "source": translation?.source ?? [],
                "target": translation.map { $0.target as Any } ?? NSNull()
            ]
            webView.callAsyncJavaScript(MailTranslationDOM.display, arguments: arguments,
                                        in: nil, in: .defaultClient) { [weak self, weak webView] result in
                guard let self, let webView, let translation,
                      webView.navigationDelegate === self, self.navigation === navigation,
                      self.parent.translation == translation else { return }
                // 解析过程中页还没准备好；didFinish 会重新尝试。
                if case .success(let value) = result, value is NSNull { return }
                if (try? result.get() as? Bool) != true {
                    self.parent.textReader?.rejectedTranslation = translation
                }
            }
        }

        /// 收到页面回传的内容尺寸，同步更新宿主 frame，避免内部产生纵向溢出滚动；
        /// 横向溢没溢出则交给 web view，它据此决定横滑要不要留下自己滚。
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard committed, message.name == "heightChanged", let payload = message.body as? [String: Any],
                  let h = (payload["height"] as? NSNumber)?.doubleValue else { return }
            let overflowX = (payload["overflowX"] as? NSNumber)?.boolValue ?? false
            let webView = message.webView
            Task { @MainActor in
                (webView as? PassthroughWebView)?.hasHorizontalOverflow = overflowX
                self.apply(max(CGFloat(h), 40))
            }
        }

        @MainActor
        private func apply(_ height: CGFloat) {
            parent.height = height
            if !parent.messageID.isEmpty {
                MessageBodyLayout.remember(height, for: parent.messageID)
            }
        }

        func load(in webView: WKWebView) {
            lastHTML = parent.html
            lastBlockRemote = parent.blockRemote
            let html = parent.html
            let block = parent.blockRemote
            committed = false
            navigation = nil
            let loadID = UUID()
            self.loadID = loadID
            Task { @MainActor in
                let list = block ? await RemoteContentBlocker.shared.ruleList() : nil
                // 规则编译期间可能换了邮件或远程内容设置，只加载最后一次请求。
                guard webView.navigationDelegate === self, self.loadID == loadID else { return }
                webView.configuration.userContentController.removeAllContentRuleLists()
                if let list {
                    webView.configuration.userContentController.add(list)
                }
                self.navigation = webView.loadHTMLString(Self.wrap(html), baseURL: nil)
            }
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            if navigation === self.navigation { committed = true }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard navigation === self.navigation else { return }
            if parent.translation != nil {
                updateTranslation(in: webView)
            }
            // 关掉 WKWebView 内部滚动视图的弹性，配合精确高度，让内部无内容可滚，
            // 滚轮事件顺着响应链交给外层 ScrollView 整体滚动。
            disableInternalScrollElasticity(webView)
            // 脚本万一没跑起来（正文里有东西把它顶掉了），这儿自己量一次兜底。
            webView.evaluateJavaScript(Self.measureJS) { result, _ in
                guard self.navigation === navigation, webView.navigationDelegate === self,
                      let payload = result as? [String: Any],
                      let h = (payload["height"] as? NSNumber)?.doubleValue else { return }
                (webView as? PassthroughWebView)?.hasHorizontalOverflow =
                    (payload["overflowX"] as? NSNumber)?.boolValue ?? false
                self.apply(max(CGFloat(h), 40))
            }
        }

        /// 首段上边距可能与 body 折叠，scrollHeight 不含正文起点到页面顶部的距离。
        /// 用文档坐标计算底边，避免用视口高度作下限，窗口变宽时正文仍能缩短。
        private static let measureJS = """
        (function () {
          var body = document.body, doc = document.documentElement;
          var rect = body.getBoundingClientRect();
          return {
            height: Math.ceil(window.scrollY + Math.max(rect.bottom, rect.top + body.scrollHeight)),
            overflowX: doc.scrollWidth > doc.clientWidth + 1
          };
        })()
        """

        /// 递归找到 WKWebView 内部的 NSScrollView 并关闭其弹性滚动。
        private func disableInternalScrollElasticity(_ view: NSView) {
            if let scrollView = view as? NSScrollView {
                scrollView.verticalScrollElasticity = .none
                scrollView.horizontalScrollElasticity = .none
            }
            view.subviews.forEach { disableInternalScrollElasticity($0) }
        }

        // 用户点击正文里的链接：不在内嵌 web view 里打开，交给系统浏览器（且仅普通导航）。
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url {
                NSWorkspace.shared.open(url)
                decisionHandler(.cancel)
            } else {
                decisionHandler(.allow)
            }
        }

        /// 共用的正文基础排版样式。
        private static let baseStyles = """
        html,body{margin:0;padding:0;background:transparent;}
        body{font-family:-apple-system,'PingFang SC',system-ui,sans-serif;font-size:14px;
             line-height:1.5;word-wrap:break-word;overflow-wrap:break-word;}
        img{max-width:100%;height:auto;}
        a{color:#0a84ff;}
        blockquote{border-left:3px solid #ccc;margin:0;padding-left:12px;color:#666;}
        pre{white-space:pre-wrap;word-wrap:break-word;}
        table{max-width:100%;}
        """

        /// 包一层基础样式，保证中文字体与自适应宽度。
        static func wrap(_ body: String) -> String {
            """
            <!doctype html><html><head><meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <style>
            :root { color-scheme: light dark; }
            \(baseStyles)
            body{color:canvastext;}
            </style></head><body>\(body)
            <script>
            (function () {
              function report() {
                window.webkit.messageHandlers.heightChanged.postMessage(\(measureJS));
              }
              // 内容尺寸变化（图片加载、字体就绪、窗口宽度变动）时都重新上报。
              // 窗口变窄会让原本放得下的正文溢出，横滚要跟着开；变宽则反过来。
              if (window.ResizeObserver) {
                var ro = new ResizeObserver(report);
                ro.observe(document.body);          // 内容高度
                ro.observe(document.documentElement); // 可视宽度
              }
              window.addEventListener('load', report);
              Array.prototype.forEach.call(document.images, function (img) {
                if (!img.complete) { img.addEventListener('load', report); img.addEventListener('error', report); }
              });
              report();
            })();
            </script>
            </body></html>
            """
        }

        /// 专供长截图离线渲染的包装：固定浅色配色，避免系统深色模式下邮件自带的
        /// `@media (prefers-color-scheme: dark)` 导致白底浅字；同时省去高度监听脚本。
        static func wrapForExport(_ body: String) -> String {
            """
            <!doctype html><html><head><meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <style>
            :root { color-scheme: light; }
            \(baseStyles)
            body{color:#1d1d1f;}
            </style></head><body>\(body)</body></html>
            """
        }
    }
}
