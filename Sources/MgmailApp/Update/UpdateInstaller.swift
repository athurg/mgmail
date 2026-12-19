import AppKit
import CryptoKit
import Foundation

/// 更新过程里的错误，界面上原样给用户看。
enum UpdateError: LocalizedError {
    case invalid(String)
    case badResponse(Int?)
    case checksumMismatch
    case commandFailed(String, String)
    case bundleMissing
    case versionMismatch(expected: Int, got: String)
    case notWritable(String)

    var errorDescription: String? {
        switch self {
        case .invalid(let message): return message
        case .badResponse(let code):
            return code.map { "服务器返回 \($0)" } ?? "服务器没有正常响应"
        case .checksumMismatch:
            return "安装包校验和不符，下载的文件可能损坏或被篡改"
        case .commandFailed(let tool, let output):
            return "\(tool) 失败：\(output)"
        case .bundleMissing:
            return "安装包里没有 Mgmail.app"
        case .versionMismatch(let expected, let got):
            return "安装包里的构建号（\(got)）和公告的（\(expected)）不一致"
        case .notWritable(let path):
            return "没有权限改写 \(path)，请手动替换应用"
        }
    }
}

/// 下载、校验、解包、替换自身、重启——更新落地的那几步。
///
/// 全是文件和子进程操作，不碰界面，所以不绑主线程；进度通过回调报出去。
enum UpdateInstaller {
    /// 下载和解包的暂存目录：`~/Library/Application Support/Mgmail/updates`。
    static var stagingDirectory: URL {
        GoogleConfig.supportDirectory.appendingPathComponent("updates", isDirectory: true)
    }

    struct Pending: Codable {
        let manifest: UpdateManifest
        let channel: UpdateChannel
        let id: UUID

        var directory: URL { stagingDirectory.appendingPathComponent(id.uuidString) }
        var zip: URL { directory.appendingPathComponent("Mgmail.zip") }
        static var receipt: URL { stagingDirectory.appendingPathComponent("pending.json") }

        func save() throws {
            try JSONEncoder().encode(self).write(to: Self.receipt, options: .atomic)
        }

        static func load() -> Pending? {
            guard let data = try? Data(contentsOf: receipt) else { return nil }
            return try? JSONDecoder().decode(Self.self, from: data)
        }
    }

    static func discardPending() {
        if let item = Pending.load() { try? FileManager.default.removeItem(at: item.directory) }
        try? FileManager.default.removeItem(at: Pending.receipt)
    }

    static func download(_ item: Pending, from url: URL,
                         progress: @escaping @Sendable (Double) -> Void) async throws {
        let manifest = item.manifest
        let fm = FileManager.default
        try Task.checkCancellation()
        try fm.createDirectory(at: item.directory, withIntermediateDirectories: true)
        let zip = item.zip

        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        let http = response as? HTTPURLResponse
        guard let http, (200..<300).contains(http.statusCode) else {
            throw UpdateError.badResponse(http?.statusCode)
        }
        let total = http.expectedContentLength > 0 ? Int(http.expectedContentLength) : manifest.size

        fm.createFile(atPath: zip.path, contents: nil)
        let handle = try FileHandle(forWritingTo: zip)
        defer { try? handle.close() }
        var hasher = SHA256()
        var buffer = Data()
        buffer.reserveCapacity(1 << 16)
        var received = 0
        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= 1 << 16 {
                try handle.write(contentsOf: buffer)
                hasher.update(data: buffer)
                received += buffer.count
                buffer.removeAll(keepingCapacity: true)
                if total > 0 { progress(min(1, Double(received) / Double(total))) }
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            hasher.update(data: buffer)
            received += buffer.count
        }
        progress(1)
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == manifest.sha256.lowercased() else { throw UpdateError.checksumMismatch }

        // 用 ditto 解包：zip 是 ditto 打的（带 macOS 元数据），别的解包器未必还原得出签名
        guard received == manifest.size else { throw UpdateError.checksumMismatch }
        try Task.checkCancellation()
        _ = try unpack(item)
    }

    static func unpack(_ item: Pending) throws -> URL {
        let manifest = item.manifest
        let data = try Data(contentsOf: item.zip, options: .mappedIfSafe)
        guard data.count == manifest.size,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == manifest.sha256.lowercased()
        else { throw UpdateError.checksumMismatch }
        let unpacked = item.directory.appendingPathComponent("unpacked", isDirectory: true)
        if FileManager.default.fileExists(atPath: unpacked.path) {
            try FileManager.default.removeItem(at: unpacked)
        }
        try run("/usr/bin/ditto", ["-x", "-k", item.zip.path, unpacked.path])
        let app = unpacked.appendingPathComponent("Mgmail.app")
        try validateBundle(app, manifest: manifest)
        return app
    }

    static func validateBundle(_ app: URL, manifest: UpdateManifest) throws {
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              info["CFBundleIdentifier"] as? String == "com.mgmail.app",
              info["MgmailFlavor"] as? String == "release",
              info["CFBundleExecutable"] as? String == "Mgmail",
              info["CFBundleShortVersionString"] as? String == manifest.version else {
            throw UpdateError.invalid("安装包的应用标识、类型或版本不符")
        }
        let build = info["CFBundleVersion"] as? String ?? "?"
        guard build == String(manifest.build) else {
            throw UpdateError.versionMismatch(expected: manifest.build, got: build)
        }
        guard let minimum = info["LSMinimumSystemVersion"] as? String, UpdatePolicy.supports(minimum) else {
            throw UpdateError.invalid("安装包不支持当前 macOS 版本")
        }
        let binary = app.appendingPathComponent("Contents/MacOS/Mgmail")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else { throw UpdateError.bundleMissing }
        // 直接读 FAT 头，用户机器无需安装 Xcode 命令行工具。
        let data = try Data(contentsOf: binary, options: .mappedIfSafe)
        guard universal(data) else { throw UpdateError.invalid("安装包缺少 Intel 或 Apple Silicon 架构") }
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", "--all-architectures", app.path])
    }

    static func universal(_ data: Data) -> Bool {
        func word(_ offset: Int) -> UInt32 {
            data.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
        }
        guard data.count >= 8, word(0) == 0xcafebabe || word(0) == 0xcafebabf else { return false }
        let stride = word(0) == 0xcafebabe ? 20 : 32
        let count = Int(word(4))
        guard count <= (data.count - 8) / stride else { return false }
        let types = Set((0..<count).map { word(8 + stride * $0) })
        return types.contains(0x01000007) && types.contains(0x0100000c)
    }

    // 新旧包位于同一目录，交换失败时原路径仍然可用。
    static func swap(_ current: URL, _ backup: URL) throws {
        guard renamex_np(current.path, backup.path, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func install(_ item: Pending, replacing current: URL) throws {
        let fm = FileManager.default
        let parent = current.deletingLastPathComponent()
        guard fm.isWritableFile(atPath: parent.path) else { throw UpdateError.notWritable(parent.path) }
        let backup = parent.appendingPathComponent(".Mgmail-backup-\(UUID().uuidString)")
        let staged = try unpack(item)
        do {
            try fm.copyItem(at: staged, to: backup)
            try run("/usr/bin/xattr", ["-cr", backup.path])
            try validateBundle(backup, manifest: item.manifest)
            try swap(current, backup)
        } catch {
            try? fm.removeItem(at: backup)
            throw error
        }
        do {
            try startMonitor(current: current, backup: backup)
        } catch {
            do { try swap(current, backup) } catch {
                throw UpdateError.invalid("恢复旧版失败，备份保留在 \(backup.path)：\(error.localizedDescription)")
            }
            try? fm.removeItem(at: backup)
            throw error
        }
        discardPending()
    }

    static func acknowledgeLaunch() {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--mgmail-update"), i + 1 < args.count,
              let id = UUID(uuidString: args[i+1]) else { return }
        try? Data().write(to: acknowledgement(id), options: .atomic)
    }

    private static func acknowledgement(_ id: UUID) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("mgmail-launched-" + id.uuidString)
    }

    // open -W 在应用退出后才结束。只有新进程完成启动才清理旧包。
    static let monitorScript = #"""
    while kill -0 "$1" 2>/dev/null; do sleep 0.2; done
    /usr/bin/open -n -W "$2" --args --mgmail-update "$5" &
    launcher=$!
    while kill -0 "$launcher" 2>/dev/null && [ ! -f "$4" ]; do sleep 0.5; done
    if [ -f "$4" ]; then
        /bin/rm -f "$4"
        /bin/rm -rf "$3"
    elif /bin/mv "$2" "$3.failed"; then
        if /bin/mv "$3" "$2"; then
            /usr/bin/open "$2"
        else
            /bin/mv "$3.failed" "$2"
            /usr/bin/logger "Mgmail rollback failed: $3"
        fi
    else
        /usr/bin/logger "Mgmail backup retained: $3"
    fi
    """#

    private static func startMonitor(current: URL, backup: URL) throws {
        let id = UUID()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", monitorScript, "mgmail-update", String(getpid()), current.path,
                             backup.path, acknowledgement(id).path, id.uuidString]
        try process.run()
    }

    private static func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardError = pipe
        process.standardOutput = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let text = String(data: output, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw UpdateError.commandFailed((tool as NSString).lastPathComponent,
                                            text.isEmpty ? "退出码 \(process.terminationStatus)" : text)
        }
    }
}
