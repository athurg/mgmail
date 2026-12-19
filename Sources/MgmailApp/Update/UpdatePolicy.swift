import Foundation

struct UpdatePolicy {
    static func retryDelay(failures: Int) -> TimeInterval {
        switch failures {
        case 1: return 300
        case 2: return 900
        case 3: return 1800
        default: return 3600
        }
    }

    static func supports(_ minimum: String?) -> Bool {
        guard let minimum else { return true }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return numeric(minimum) && AppVersion(minimum, build: 0) <=
            AppVersion("\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)", build: 0)
    }

    private static func numeric(_ version: String) -> Bool {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        return (1...3).contains(parts.count) && parts.allSatisfy { UInt32($0) != nil && !$0.hasPrefix("+") }
    }

    static func validate(_ m: UpdateManifest, for channel: UpdateChannel, local: Bool = false) throws {
        guard numeric(m.version), m.build > 0, m.size > 0, m.asset == "Mgmail.zip",
              m.sha256.count == 64, m.sha256.allSatisfy(\.isHexDigit) else {
            throw UpdateError.invalid("更新清单格式不正确")
        }
        guard supports(m.minSystem) else { throw UpdateError.invalid("需要 macOS \(m.minSystem ?? "") 或更高版本") }
        if local { return }
        let stable = m.channel == "stable" && m.tag == "v" + m.version
        let dev = channel == .dev && m.channel == "dev" && m.tag == "main-latest"
        guard stable || dev,
              m.url == "https://github.com/athurg/mgmail/releases/download/\(m.tag)/Mgmail.zip" else {
            throw UpdateError.invalid("更新渠道、版本或下载地址与官方发布记录不符")
        }
    }

    // 仅在下载时向固定仓库核对独立于 manifest.json 的 GitHub 资产摘要。
    struct Release: Decodable {
        struct Asset: Decodable {
            let name: String
            let digest: String?
            let size: Int
        }
        let assets: [Asset]
        func matches(_ manifest: UpdateManifest) -> Bool {
            assets.contains { $0.name == manifest.asset && $0.size == manifest.size &&
                $0.digest == "sha256:" + manifest.sha256.lowercased() }
        }
    }

    static func verifyRelease(_ manifest: UpdateManifest) async throws {
        guard let url = URL(string: "https://api.github.com/repos/athurg/mgmail/releases/tags/\(manifest.tag)") else {
            throw UpdateError.invalid("无效的发布标签")
        }
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.host == "api.github.com" else {
            throw UpdateError.badResponse((response as? HTTPURLResponse)?.statusCode)
        }
        guard try JSONDecoder().decode(Release.self, from: data).matches(manifest) else {
            throw UpdateError.invalid("安装包与 GitHub 发布记录不一致，请重新检查更新")
        }
    }
}

extension UpdateManifest {
    var releaseID: String { "\(channel)/\(version)/\(build)" }
}

/// 每次切换渠道使旧任务及其已入队的进度回调失效。
@MainActor
final class UpdateOperation {
    private var operation: Task<Void, Never>?
    private(set) var generation = 0
    var busy: Bool { operation != nil }

    func perform(_ work: @escaping @MainActor () async -> Void) async {
        guard !busy else { return }
        let ticket = generation
        let task = Task { @MainActor in
            guard !Task.isCancelled else { return }
            await work()
        }
        operation = task
        await task.value
        if ticket == generation { operation = nil }
    }

    func cancel() {
        generation &+= 1
        operation?.cancel()
        operation = nil
    }
}
