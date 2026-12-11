import Foundation

struct ICloudAccountBackupFile: Identifiable, Sendable {
    let url: URL
    let date: Date
    var id: String { url.lastPathComponent }
}

/// 所有 iCloud IO 都离开主线程；根目录而非 Documents，不向 Finder 公布容器。
actor ICloudAccountBackupStore {
    static let shared = ICloudAccountBackupStore()

    private func directory() throws -> URL {
        let fm = FileManager.default
        guard let identifier = Bundle.main.object(forInfoDictionaryKey: "MgmailICloudContainer") as? String,
              !identifier.isEmpty else {
            throw BackupError.message("此应用尚未配置 iCloud 私有容器。请使用带 iCloud 权限和有效 Apple 签名的构建。")
        }
        guard fm.ubiquityIdentityToken != nil else {
            throw BackupError.message("iCloud 不可用。请登录系统 iCloud 并开启 iCloud Drive。")
        }
        guard let root = fm.url(forUbiquityContainerIdentifier: identifier) else {
            throw BackupError.message("无法访问 iCloud 私有容器。请检查签名、描述文件、容器授权和网络连接。")
        }
        let dir = root.appendingPathComponent("AccountBackups", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func list() async throws -> [ICloudAccountBackupFile] {
        let dir = try directory()
        // contentsOfDirectory 只能保证看见本机文件；MetadataQuery 发现尚未下载的云端备份。
        let remote = try await ICloudBackupDiscovery.urls(in: dir)
        let local = try FileManager.default.contentsOfDirectory(at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])
        return Set(local + remote)
            .filter { $0.pathExtension == "mgmailbackup" }
            .map { url in
                ICloudAccountBackupFile(url: url,
                    date: (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
            }
            .sorted { $0.date > $1.date }
    }

    func export(_ backup: AccountBackup, password: String) throws {
        let data = try AccountBackupCrypto.encrypt(backup, password: password)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        let url = try directory().appendingPathComponent("\(stamp)-\(UUID().uuidString).mgmailbackup")
        try coordinated(url, writing: true) { target in
            try data.write(to: target, options: [.atomic, .completeFileProtectionUnlessOpen])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        }
    }

    func read(_ file: ICloudAccountBackupFile, password: String) throws -> AccountBackup {
        // 不接收任意路径：只允许当前私有容器中的直接子文件。
        let dir = try directory()
        let url = dir.appendingPathComponent(file.url.lastPathComponent)
        let values = try url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true else { throw BackupError.message("备份文件不能是符号链接。") }
        if let status = values.ubiquitousItemDownloadingStatus, status == .notDownloaded {
            try FileManager.default.startDownloadingUbiquitousItem(at: url)
            throw BackupError.message("正在从 iCloud 下载此备份，请稍后再次点击「预览合并」。")
        }
        var data = Data()
        try coordinated(url, writing: false) { target in
            let size = try target.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= 10 * 1024 * 1024 else { throw BackupError.message("备份文件过大。") }
            data = try Data(contentsOf: target)
        }
        return try AccountBackupCrypto.decrypt(data, password: password)
    }

    private func coordinated(_ url: URL, writing: Bool, action: (URL) throws -> Void) throws {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var actionError: Error?
        let accessor: (URL) -> Void = { target in
            do { try action(target) } catch { actionError = error }
        }
        if writing {
            coordinator.coordinate(writingItemAt: url, options: [], error: &coordinationError, byAccessor: accessor)
        } else {
            coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError, byAccessor: accessor)
        }
        if let error = coordinationError { throw error }
        if let error = actionError { throw error }
    }
}

/// NSMetadataQuery 需要带 run loop 的线程，不能直接在后台 actor executor 上启动。
@MainActor
private final class ICloudBackupDiscovery {
    private let query = NSMetadataQuery()
    private var observer: NSObjectProtocol?
    private var continuation: CheckedContinuation<[URL], Error>?
    private var timeout: DispatchWorkItem?
    private let directory: URL

    private init(directory: URL) { self.directory = directory }

    static func urls(in directory: URL) async throws -> [URL] {
        let discovery = ICloudBackupDiscovery(directory: directory)
        return try await withCheckedThrowingContinuation { continuation in
            discovery.continuation = continuation
            discovery.query.searchScopes = [NSMetadataQueryUbiquitousDataScope]
            discovery.query.predicate = NSPredicate(format: "%K ENDSWITH %@", NSMetadataItemFSNameKey, ".mgmailbackup")
            discovery.observer = NotificationCenter.default.addObserver(
                forName: .NSMetadataQueryDidFinishGathering, object: discovery.query, queue: .main
            ) { _ in
                Task { @MainActor in discovery.finish(timedOut: false) }
            }
            let timeout = DispatchWorkItem { discovery.finish(timedOut: true) }
            discovery.timeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: timeout)
            if !discovery.query.start() { discovery.finish(timedOut: true) }
        }
    }

    private func finish(timedOut: Bool) {
        guard let continuation else { return }
        self.continuation = nil
        query.disableUpdates()
        let urls = (query.results as? [NSMetadataItem] ?? []).compactMap {
            $0.value(forAttribute: NSMetadataItemURLKey) as? URL
        }.filter { $0.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL }
        query.stop()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        timeout?.cancel()
        timeout = nil
        if timedOut {
            continuation.resume(throwing: BackupError.message("查询 iCloud 备份超时，请检查网络后刷新列表。"))
        } else {
            continuation.resume(returning: urls)
        }
    }
}
