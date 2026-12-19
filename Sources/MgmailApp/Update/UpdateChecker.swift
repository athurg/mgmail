import AppKit
import SwiftUI

/// 检查更新的状态机：问 GitHub 有没有新版、下载、装上、重启。
///
/// 触发有三处：定时同步每一轮顺带问一次（按小时节流）、菜单里的「检查更新…」、
/// 设置页里的按钮。后两处是用户明确要的，不节流，结果也直接告诉他；
/// 定时那一路发现新版才出声，而且同一个版本一次启动里只问一遍，
/// 「跳过此版本」则记到磁盘上、下次启动也不再提。
@MainActor
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    enum Phase: Equatable {
        case idle
        case checking
        case upToDate
        case available(UpdateManifest)
        /// 下载中，进度 0…1。
        case downloading(UpdateManifest, Double)
        /// 已下载解包，等用户点重启。
        case ready(UpdateManifest, UUID)
        case installing
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var lastCheckedAt: Date?

    /// 调试用：环境变量 `MGMAIL_UPDATE_MANIFEST_URL` 指到本地起的 HTTP 服务上，
    /// 不用真发一个 Release 也能把下载、校验、替换、重启整条路走一遍。
    static let manifestOverride: URL? = AppFlavor.current.canSelfUpdate ? nil : ProcessInfo.processInfo
        .environment["MGMAIL_UPDATE_MANIFEST_URL"].flatMap(URL.init(string:))
    /// 这个进程能不能更新自己：`swift run` 直接跑的裸可执行文件没有 bundle，无从替换；
    /// 开发包（`Mgmail Dev.app`）有 bundle 但换成正式包就不是它自己了，同样不参与——
    /// 除非带着上面那个调试变量启动，那是明确要在开发包上把整条链路走一遍。
    static let isAvailable = AppVersion.current != nil
        && (AppFlavor.current.canSelfUpdate || manifestOverride != nil)
    private var failures = 0
    private var prompted = Set<String>()
    private var resumePrompt = false
    /// 打开设置窗口的办法。SwiftUI 的 `openSettings` 只在视图环境里拿得到，由 `RootView` 注入。
    var openSettings: (@MainActor () -> Void)?
    private let operation = UpdateOperation()

    /// 有弹窗正等用户答复。
    private var prompting = false

    private init() {
        guard Self.isAvailable, let item = UpdateInstaller.Pending.load(), let current = AppVersion.current else { return }
        guard item.channel == channel, item.manifest.appVersion > current,
              (try? UpdatePolicy.validate(item.manifest, for: channel, local: Self.manifestOverride != nil)) != nil,
              FileManager.default.fileExists(atPath: item.zip.path) else {
            UpdateInstaller.discardPending()
            return
        }
        phase = .ready(item.manifest, item.id)
        resumePrompt = true
    }

    // MARK: - 偏好

    var channel: UpdateChannel {
        UpdateChannel(rawValue: SettingsStore.shared.current.update.channel) ?? .stable
    }

    var autoCheck: Bool {
        SettingsStore.shared.current.update.autoCheck
    }

    func resumeIfNeeded() async {
        guard resumePrompt, case .ready(let manifest, _) = phase else { return }
        resumePrompt = false
        await offerRelaunch(manifest)
    }

    // MARK: - 检查

    /// 定时同步每一轮都会来问，这里决定要不要真的去查。
    func checkIfDue() async {
        guard Self.isAvailable, autoCheck, !operation.busy, !prompting else { return }
        if let last = lastCheckedAt, Date().timeIntervalSince(last) < UpdatePolicy.retryDelay(failures: failures) { return }
        // 正在下载或已经下好等重启：别把状态冲掉
        switch phase {
        case .downloading, .ready, .installing: return
        default: break
        }
        await check()
        guard case .available(let manifest) = phase else { return }
        guard manifest.releaseID != SettingsStore.shared.current.update.skippedRelease,
              prompted.insert(manifest.releaseID).inserted else { return }
        // 定时发现的：用户多半在别的应用里，Dock 图标跳一下提醒有话要说，不抢焦点
        NSApp.requestUserAttention(.informationalRequest)
        // 不在这里等他答复：这一路是同步每一轮末尾顺带调的，等下去下一轮同步也跟着停
        Task { await offerInstall(manifest) }
    }

    /// 菜单里的「检查更新…」：查完直接告诉用户结果。
    func checkFromMenu() {
        // 上一个弹窗还挂在窗口上，再点一次菜单只会叠出第二个
        guard !prompting, !operation.busy else { return }
        Task {
            if case .ready(let manifest, _) = phase {
                await offerRelaunch(manifest)
                return
            }
            await check()
            switch phase {
            case .available(let manifest):
                await offerInstall(manifest)
            case .upToDate:
                let alert = NSAlert()
                alert.messageText = "已是最新版本"
                alert.informativeText = "当前 \(AppVersion.current?.fullText ?? "")，\(channel.title)渠道没有更新的版本。"
                alert.addButton(withTitle: "好")
                await present(alert)
            case .failed(let text):
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "检查更新失败"
                alert.informativeText = text
                alert.addButton(withTitle: "好")
                await present(alert)
            default:
                break
            }
        }
    }

    /// 去 GitHub 拿 manifest，和自己比一比。渠道要看几份就拿几份，版本最高的那份算数；
    /// 全都拿不到才算失败，只要有一份到手就按那份说。
    func check() async {
        await operation.perform { await self.checkChannel() }
    }

    private func checkChannel() async {
        guard let current = AppVersion.current else { return }
        let selected = channel
        phase = .checking
        let urls = Self.manifestOverride.map { [$0] } ?? channel.manifestURLs
        var newest: UpdateManifest?
        var firstFailure: String?
        for url in urls {
            do {
                let manifest = try await fetchManifest(url)
                try UpdatePolicy.validate(manifest, for: url == UpdateChannel.dev.manifestURL ? .dev : .stable,
                                          local: Self.manifestOverride != nil)
                if newest.map({ manifest.appVersion > $0.appVersion }) ?? true { newest = manifest }
            } catch {
                if Task.isCancelled { return }
                firstFailure = firstFailure ?? ActivityLog.message(for: error)
            }
        }
        guard !Task.isCancelled, selected == channel else { return }
        failures = firstFailure == nil ? 0 : failures + 1
        lastCheckedAt = Date()
        if let newest {
            phase = newest.appVersion > current ? .available(newest) : .upToDate
        } else {
            phase = .failed(firstFailure ?? "")
        }
    }

    private func fetchManifest(_ url: URL) async throws -> UpdateManifest {
        let token = ActivityLog.shared.begin(.init(kind: .other, title: "检查更新（\(channel.title)）"),
                                             account: nil, method: "GET", url: url)
        do {
            var request = URLRequest(url: url)
            // GitHub 的跳转目标带签名参数，缓存住就一直是旧的那份
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, response) = try await URLSession.shared.data(for: request)
            let http = response as? HTTPURLResponse
            guard let http, (200..<300).contains(http.statusCode) else {
                throw UpdateError.badResponse(http?.statusCode)
            }
            let manifest = try JSONDecoder().decode(UpdateManifest.self, from: data)
            ActivityLog.shared.finish(token, statusCode: http.statusCode, bytes: data.count)
            return manifest
        } catch {
            ActivityLog.shared.finish(token, statusCode: nil, error: ActivityLog.message(for: error))
            throw error
        }
    }

    // MARK: - 下载与安装

    /// 下载并解包。完成后停在 `.ready`，什么时候重启由用户定。
    func download() async {
        guard case .available(let manifest) = phase else { return }
        let selected = channel
        await operation.perform { await self.fetchPackage(manifest, selected: selected) }
    }

    private func fetchPackage(_ manifest: UpdateManifest, selected: UpdateChannel) async {
        guard selected == channel, let url = URL(string: manifest.url) else { return }
        let item = UpdateInstaller.Pending(manifest: manifest, channel: selected, id: UUID())
        let ticket = operation.generation
        phase = .downloading(manifest, 0)
        let token = ActivityLog.shared.begin(.init(kind: .other, title: "下载更新 \(manifest.version)"),
                                             account: nil, method: "GET", url: url)
        do {
            try UpdatePolicy.validate(manifest, for: selected, local: Self.manifestOverride != nil)
            if Self.manifestOverride == nil { try await UpdatePolicy.verifyRelease(manifest) }
            try await UpdateInstaller.download(item, from: url) { [weak self] fraction in
                Task { @MainActor in
                    guard let self, self.operation.generation == ticket, case .downloading = self.phase else { return }
                    self.phase = .downloading(manifest, fraction)
                }
            }
            try Task.checkCancellation()
            guard selected == channel else { throw CancellationError() }
            try item.save()
            ActivityLog.shared.finish(token, statusCode: 200, bytes: manifest.size)
            phase = .ready(manifest, item.id)
        } catch {
            try? FileManager.default.removeItem(at: item.directory)
            let text = ActivityLog.message(for: error)
            ActivityLog.shared.finish(token, statusCode: nil, error: text)
            if !Task.isCancelled && ticket == operation.generation { phase = .failed(text) }
        }
    }

    func installAndRelaunch() async {
        await operation.perform { await self.installPending() }
    }

    private func installPending() async {
        guard case .ready(let manifest, let id) = phase else { return }
        guard let item = UpdateInstaller.Pending.load(), item.id == id,
              item.manifest == manifest, item.channel == channel else {
            phase = .failed("待安装版本已失效，请重新检查更新")
            return
        }
        do {
            try UpdatePolicy.validate(manifest, for: channel, local: Self.manifestOverride != nil)
            phase = .installing
            // 从磁盘恢复的清单也必须与发布仓库一致。
            if Self.manifestOverride == nil { try await UpdatePolicy.verifyRelease(manifest) }
            try Task.checkCancellation()
            guard channel == item.channel else { return }
            try UpdateInstaller.install(item, replacing: Bundle.main.bundleURL)
            NSApp.terminate(nil)
        } catch {
            guard !Task.isCancelled else { return }
            phase = .failed(ActivityLog.message(for: error))
        }
    }

    func skip() {
        guard case .available(let manifest) = phase else { return }
        SettingsStore.shared.update {
            $0.update.skippedRelease = manifest.releaseID
            $0.update.skippedBuild = 0
        }
        phase = .upToDate
    }

    func reset() {
        operation.cancel()
        failures = 0
        lastCheckedAt = nil
        resumePrompt = false
        UpdateInstaller.discardPending()
        phase = .idle
    }

    // MARK: - 弹窗

    /// 发现新版：问装不装。装的话把设置窗口开到「更新」页让人看得见进度，下完再问一次要不要重启。
    private func offerInstall(_ manifest: UpdateManifest) async {
        guard !prompting, phase == .available(manifest) else { return }
        let alert = NSAlert()
        alert.messageText = "\(AppFlavor.current.displayName) 有新版本：\(manifest.appVersion.fullText)"
        var lines = ["当前版本 \(AppVersion.current?.fullText ?? "")。"]
        if let notes = manifest.notes, !notes.isEmpty {
            lines.append("")
            lines.append(String(notes.prefix(600)))
        }
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: "下载并安装")
        alert.addButton(withTitle: "稍后")
        alert.addButton(withTitle: "跳过此版本")
        let ticket = operation.generation
        let response = await present(alert)
        guard ticket == operation.generation, phase == .available(manifest) else { return }
        switch response {
        case .alertFirstButtonReturn:
            showUpdatesPane()
            await download()
            if case .ready(let ready, _) = phase, ready == manifest { await offerRelaunch(manifest) }
        case .alertThirdButtonReturn:
            skip()
        default:
            break
        }
    }

    /// 下好了：问现在重启还是等会儿。等会儿的话设置页里还有按钮。
    private func offerRelaunch(_ manifest: UpdateManifest) async {
        let alert = NSAlert()
        alert.messageText = "\(manifest.appVersion.description) 已下载好"
        alert.informativeText = "点击“重新启动”安装。选择“稍后”会保留安装包，下次打开时再询问。开着的撰写窗口会关掉，先把没写完的存成草稿。"
        alert.addButton(withTitle: "重新启动")
        alert.addButton(withTitle: "稍后")
        let original = phase
        if await present(alert) == .alertFirstButtonReturn, phase == original {
            await installAndRelaunch()
        }
    }

    /// 弹出 `alert` 并等用户点按钮。挂在当前窗口上当 sheet，出场规则见 `ModalHost`。
    @discardableResult
    private func present(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        prompting = true
        defer { prompting = false }
        return await alert.present()
    }

    /// 把设置窗口开到「更新」页，下载进度在那里看。
    private func showUpdatesPane() {
        UserDefaults.standard.set(SettingsTab.updates.rawValue, forKey: SettingsKey.settingsTab)
        openSettings?()
    }
}
