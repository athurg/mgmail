import Foundation

/// 导入仅在主线程确认时应用，不跨 await，避免预览期间修改的设置被旧快照覆盖。
@MainActor
enum AccountBackupImport {
    static func snapshot() throws -> AccountBackup {
        let settings = SettingsStore.shared.current
        guard let client = effectiveClientData() else {
            throw BackupError.message("找不到有效的 OAuth 客户端配置。")
        }
        let backup = AccountBackup(accounts: settings.accounts, profiles: settings.profiles,
                                   mutedAccounts: settings.notify.mutedAccounts,
                                   refreshTokens: tokens(for: settings), oauthClient: client)
        try backup.validate()
        return backup
    }

    static func preview(_ backup: AccountBackup) throws -> AccountBackupMerge {
        try checkClient(backup)
        let local = SettingsStore.shared.current
        return try AccountBackupMerge(backup: backup, local: local, tokens: tokens(for: local))
    }

    static func apply(_ backup: AccountBackup, appState: AppState) throws -> String {
        guard !appState.isSigningIn else { throw BackupError.message("请等待账号登录完成后再导入。") }
        let plan = try preview(backup)
        // 记录本次要改的文件，任何写入失败都回滚；已有令牌绝不重写。
        var originals: [(URL, Data?)] = []
        func write(_ data: Data, to url: URL) throws {
            let fm = FileManager.default
            let original = fm.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
            originals.append((url, original))
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            try data.write(to: url, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        do {
            let local = SettingsStore.shared.current
            if local.accounts.isEmpty || effectiveClientData() == nil {
                try write(backup.oauthClient, to: GoogleConfig.clientFileURL)
            }
            for (email, token) in plan.tokensToAdd {
                try write(Data(token.utf8), to: TokenStore.fileURL(for: email))
            }
            try SettingsStore.shared.updatePersisting { current in
                // 只修改账号相关的项；其它设置包括当前分组选择保持本机值。
                current.accounts = plan.settings.accounts
                current.profiles = plan.settings.profiles
                current.notify.mutedAccounts = plan.settings.notify.mutedAccounts
            }
        } catch {
            var rollbackFailed = false
            for (url, original) in originals.reversed() {
                do {
                    if let original {
                        try original.write(to: url, options: .atomic)
                        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                    } else if FileManager.default.fileExists(atPath: url.path) {
                        try FileManager.default.removeItem(at: url)
                    }
                } catch { rollbackFailed = true }
            }
            throw BackupError.message(rollbackFailed
                ? "导入失败，部分凭据文件未能回滚。请检查本地磁盘权限后重试。"
                : "导入失败，已撤销本次凭据写入。请检查本地磁盘空间和权限。")
        }
        appState.accounts = AccountStore.load()
        appState.profiles = ProfileStore.load()
        appState.refreshConfigStatus()
        appState.selectDefaultInboxIfNeeded()
        appState.requestSync(account: nil)
        return plan.summary
    }

    private static func effectiveClientData() -> Data? {
        for url in [GoogleConfig.clientFileURL, GoogleConfig.bundledClientFileURL].compactMap({ $0 }) {
            if let data = try? Data(contentsOf: url), GoogleConfig.decode(data) != nil { return data }
        }
        return nil
    }

    private static func checkClient(_ backup: AccountBackup) throws {
        try backup.validate()
        if !SettingsStore.shared.current.accounts.isEmpty,
           let local = GoogleConfig.load(),
           local.clientID != GoogleConfig.decode(backup.oauthClient)?.clientID {
            throw BackupError.message("此备份使用了不同的 Google OAuth 客户端，无法与本机账号安全合并。请使用相同客户端配置的备份。")
        }
        if !SettingsStore.shared.current.accounts.isEmpty, GoogleConfig.load() == nil {
            throw BackupError.message("本机已有账号但缺少 OAuth 配置，无法确认客户端是否兼容。请先恢复本机 OAuth 配置。")
        }
    }

    private static func tokens(for settings: AppSettings) -> [String: String] {
        var result: [String: String] = [:]
        for account in settings.accounts {
            if let token = TokenStore.refreshToken(for: account.email) { result[account.email] = token }
        }
        return result
    }
}
