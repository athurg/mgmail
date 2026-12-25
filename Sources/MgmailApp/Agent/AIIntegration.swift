import Foundation

enum AIAccess: String, CaseIterable, Codable {
    case read, refresh, write, download

    var title: String {
        switch self {
        case .read: return "读取本地邮件"
        case .refresh: return "联网刷新缓存"
        case .write: return "修改 Gmail 标签、已读状态和归档"
        case .download: return "下载附件"
        }
    }

    static func load(root: URL, flavor: AppFlavor) -> Set<Self> {
        let file = root.appendingPathComponent("ai-permissions.json")
        do {
            return try JSONDecoder().decode(Set<Self>.self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            return flavor == .dev ? [.read] : [.read, .refresh]
        } catch {
            return []
        }
    }

    static func save(_ values: Set<Self>, root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(values).write(to: root.appendingPathComponent("ai-permissions.json"), options: .atomic)
    }
}

struct AIIntegration {
    enum Item: String, CaseIterable {
        case codex = "Codex", claude = "Claude Code"

        var directory: String {
            switch self {
            case .codex: return ".agents/skills"
            case .claude: return ".claude/skills"
            }
        }
    }

    enum Status: String {
        case missing = "未安装", installed = "已安装", moved = "需修复", conflict = "路径被占用"
    }

    let flavor: AppFlavor
    let home: URL
    let resources: URL
    private let fm = FileManager.default
    var command: String { flavor == .dev ? "mgmail-dev" : "mgmail" }

    func destination(_ item: Item) -> URL {
        home.appendingPathComponent(item.directory).appendingPathComponent(command, isDirectory: false)
    }

    private func suffix() -> String {
        "MgmailAI/skills/" + command
    }

    func status(_ item: Item) -> Status {
        let path = destination(item).path
        if let link = try? fm.destinationOfSymbolicLink(atPath: path) {
            if link == resources.appendingPathComponent(suffix()).path {
                return fm.fileExists(atPath: path) ? .installed : .moved
            }
            if link.hasSuffix(".app/Contents/Resources/" + suffix()) { return .moved }
            return .conflict
        }
        return fm.fileExists(atPath: path) ? .conflict : .missing
    }

    func install(_ item: Item) throws {
        let target = resources.appendingPathComponent(suffix())
        let path = destination(item)
        guard fm.isExecutableFile(atPath: target.appendingPathComponent("scripts/" + command).path),
              fm.fileExists(atPath: target.appendingPathComponent("SKILL.md").path) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "缺少安装资源，请使用最新打包的应用。"])
        }
        let state = status(item)
        guard state != .conflict else { throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: path.path]) }
        if state == .installed { return }
        try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        if state == .moved { try uninstallLink(item) }
        try fm.createSymbolicLink(atPath: path.path, withDestinationPath: target.path)
    }

    func uninstallLink(_ item: Item) throws {
        guard [.installed, .moved].contains(status(item)) else { throw CocoaError(.fileWriteNoPermission) }
        // unlink 只移除链接本身，不递归删除 Skill 目录。
        guard unlink(destination(item).path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
