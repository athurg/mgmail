import Foundation

// 独立测试只读写临时目录，不接触真实应用与用户的更新包。
enum GoogleConfig {
    static let supportDirectory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
}

@main
struct UpdateCheck {
    static let fm = FileManager.default
    static let root = GoogleConfig.supportDirectory

    static func manifest(_ channel: UpdateChannel, version: String = "1.21.0") -> UpdateManifest {
        let tag = channel == .stable ? "v" + version : "main-latest"
        return UpdateManifest(version: version, build: 66, commit: "abcd", channel: channel.rawValue,
            tag: tag, url: "https://github.com/athurg/mgmail/releases/download/\(tag)/Mgmail.zip",
            asset: "Mgmail.zip", sha256: String(repeating: "a", count: 64), size: 42,
            minSystem: "14.0", builtAt: nil, notes: nil)
    }

    @MainActor static func main() async throws {
        let stable = manifest(.stable)
        let dev = manifest(.dev)
        try UpdatePolicy.validate(stable, for: .stable)
        try UpdatePolicy.validate(stable, for: .dev)
        try UpdatePolicy.validate(dev, for: .dev)
        precondition((try? UpdatePolicy.validate(dev, for: .stable)) == nil)
        precondition((try? UpdatePolicy.validate(manifest(.stable, version: "bad"), for: .stable)) == nil)
        precondition(stable.releaseID != dev.releaseID)
        let previous = manifest(.stable, version: "1.19.9")
        precondition(previous.releaseID != stable.releaseID && previous.appVersion < stable.appVersion)
        precondition(stable.appVersion > AppVersion("1.21", build: 65))
        precondition(!UpdatePolicy.supports("999.0") && !UpdatePolicy.supports("invalid"))
        precondition([0,1,2,3,4].map(UpdatePolicy.retryDelay) == [3600,300,900,1800,3600])
        let digest = UpdatePolicy.Release.Asset(name: "Mgmail.zip", digest: "sha256:" + stable.sha256, size: 42)
        precondition(UpdatePolicy.Release(assets: [digest]).matches(stable))
        precondition(!UpdatePolicy.Release(assets: []).matches(stable))
        precondition(!UpdateInstaller.universal(Data(repeating: 0, count: 48)))
        let item = UpdateInstaller.Pending(manifest: stable, channel: .stable, id: UUID())
        try fm.createDirectory(at: item.directory, withIntermediateDirectories: true)
        try Data(repeating: 0, count: 42).write(to: item.zip)
        try item.save()
        precondition(UpdateInstaller.Pending.load()?.id == item.id)
        do {
            _ = try UpdateInstaller.unpack(item)
            preconditionFailure("未拒绝损坏的下载")
        } catch UpdateError.checksumMismatch {}
        UpdateInstaller.discardPending()
        precondition(UpdateInstaller.Pending.load() == nil && !fm.fileExists(atPath: item.zip.path))
        let operation = UpdateOperation()
        let ticket = operation.generation
        var started = false
        var stale = false
        let task = Task { @MainActor in
            await operation.perform {
                started = true
                try? await Task.sleep(for: .seconds(30))
                stale = !Task.isCancelled || operation.generation == ticket
            }
        }
        while !started { await Task.yield() }
        operation.cancel()
        await task.value
        precondition(!stale && !operation.busy)
        await operation.perform { started = false }
        precondition(!started)
        try testSwap()
        try testMonitor(success: true)
        try testMonitor(success: false)
        if CommandLine.arguments.count > 2 {
            let dir = URL(fileURLWithPath: CommandLine.arguments[2])
            let m = try JSONDecoder().decode(UpdateManifest.self, from: Data(contentsOf: dir.appendingPathComponent("manifest.json")))
            try UpdatePolicy.validate(m, for: .stable)
            let fixture = UpdateInstaller.Pending(manifest: m, channel: .stable, id: UUID())
            try fm.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
            try fm.copyItem(at: dir.appendingPathComponent("Mgmail.zip"), to: fixture.zip)
            let app = try UpdateInstaller.unpack(fixture)
            precondition((try? UpdateInstaller.validateBundle(app, manifest: previous)) == nil)
            if CommandLine.arguments.contains("--online") { try await UpdatePolicy.verifyRelease(m) }
            print("✓ 正式包 \(m.version) 校验通过")
        }
        print("✓ 更新渠道、版本、重试、完整性、待安装包恢复、替换和回滚检查通过")
    }

    static func testSwap() throws {
        let old = root.appendingPathComponent("current.app")
        let new = root.appendingPathComponent("backup")
        try Data([1]).write(to: old)
        precondition((try? UpdateInstaller.swap(old, new)) == nil)
        try Data([2]).write(to: new)
        try UpdateInstaller.swap(old, new)
        precondition((try? Data(contentsOf: old)) == Data([2]))
        try UpdateInstaller.swap(old, new)
        precondition((try? Data(contentsOf: old)) == Data([1]))
    }

    static func testMonitor(success: Bool) throws {
        let dir = root.appendingPathComponent("monitor \(success)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let current = dir.appendingPathComponent("Mgmail.app")
        let backup = dir.appendingPathComponent("old")
        try Data([2]).write(to: current)
        try Data([1]).write(to: backup)
        let ack = dir.appendingPathComponent("ack")
        let fake = success ? "ack=$4\nfakeOpen() { /usr/bin/touch \"$ack\"; }" : "fakeOpen() { return 1; }"
        let script = fake + "\n" + UpdateInstaller.monitorScript.replacingOccurrences(of: "/usr/bin/open", with: "fakeOpen")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "check", "9999999", current.path, backup.path, ack.path, "check"]
        try process.run()
        process.waitUntilExit()
        precondition((try? Data(contentsOf: current)) == Data([success ? 2 : 1]))
        precondition(!fm.fileExists(atPath: backup.path))
    }
}
