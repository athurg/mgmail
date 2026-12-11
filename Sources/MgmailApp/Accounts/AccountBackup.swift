import Foundation
import CryptoKit
import CommonCrypto
import Security

/// 只备份账号相关数据，不包含邮件缓存、同步位点或设备级偏好。
struct AccountBackup: Codable {
    var version = 1
    var createdAt = Date()
    var accounts: [StoredAccount]
    var profiles: [Profile]
    var mutedAccounts: [String]
    var refreshTokens: [String: String]
    /// 保存有效客户端（包括包内置的），refresh token 不能换一个 client ID 使用。
    var oauthClient: Data

    static func key(_ email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func validate() throws {
        guard version == 1 else { throw BackupError.message("不支持此备份版本，请升级 Mgmail。") }
        let emails = accounts.map { Self.key($0.email) }
        guard !emails.isEmpty, Set(emails).count == emails.count,
              emails.allSatisfy({ $0.contains("@") && !$0.contains("\n") }),
              Set(profiles.map(\.id)).count == profiles.count,
              profiles.allSatisfy({ !$0.id.isEmpty }),
              refreshTokens.keys.allSatisfy({ Set(emails).contains(Self.key($0)) }),
              Set(refreshTokens.keys.map(Self.key)).count == refreshTokens.count,
              refreshTokens.values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              GoogleConfig.decode(oauthClient) != nil else {
            throw BackupError.message("备份中的账号、分组或 OAuth 配置无效。")
        }
    }
}

enum BackupError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

/// 可重放、无删除的合并：邮箱忽略大小写；本机非空字段和已有分组归属优先。
struct AccountBackupMerge {
    var settings: AppSettings
    var tokensToAdd: [String: String] = [:]
    var addedAccounts = 0
    var updatedAccounts = 0
    var addedProfiles = 0

    init(backup: AccountBackup, local: AppSettings, tokens: [String: String]) throws {
        try backup.validate()
        settings = local
        var emailMap: [String: String] = [:]
        for account in local.accounts { emailMap[AccountBackup.key(account.email)] = account.email }
        let existingTokens = Set(tokens.filter { !$0.value.isEmpty }.keys.map(AccountBackup.key))
        for account in backup.accounts {
            let key = AccountBackup.key(account.email)
            if let index = settings.accounts.firstIndex(where: { AccountBackup.key($0.email) == key }) {
                var merged = settings.accounts[index]
                if merged.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    merged = StoredAccount(email: merged.email, displayName: account.displayName,
                                           note: merged.note, avatarURL: merged.avatarURL, colorHex: merged.colorHex)
                }
                if merged.note?.isEmpty != false { merged.note = account.note }
                if merged.avatarURL?.isEmpty != false { merged.avatarURL = account.avatarURL }
                if merged.colorHex?.isEmpty != false { merged.colorHex = account.colorHex }
                if merged != settings.accounts[index] { updatedAccounts += 1 }
                settings.accounts[index] = merged
            } else {
                let email = key
                settings.accounts.append(StoredAccount(email: email, displayName: account.displayName,
                                                       note: account.note, avatarURL: account.avatarURL,
                                                       colorHex: account.colorHex))
                emailMap[key] = email
                addedAccounts += 1
            }
        }
        for (email, token) in backup.refreshTokens {
            let key = AccountBackup.key(email)
            if !existingTokens.contains(key), let target = emailMap[key] { tokensToAdd[target] = token }
        }
        var assigned = Set(local.profiles.flatMap(\.memberEmails).map(AccountBackup.key))
        for profile in backup.profiles {
            let index: Int
            if let match = settings.profiles.firstIndex(where: {
                $0.id == profile.id || $0.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    .caseInsensitiveCompare(profile.name.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
            }) {
                index = match
            } else {
                settings.profiles.append(Profile(id: profile.id, name: profile.name,
                                                 colorIndex: profile.colorIndex))
                index = settings.profiles.count - 1
                addedProfiles += 1
            }
            for email in profile.memberEmails {
                let key = AccountBackup.key(email)
                if let target = emailMap[key], assigned.insert(key).inserted {
                    settings.profiles[index].memberEmails.append(target)
                }
            }
        }
        var muted = Set(local.notify.mutedAccounts.map(AccountBackup.key))
        for email in backup.mutedAccounts {
            let key = AccountBackup.key(email)
            if let target = emailMap[key], muted.insert(key).inserted {
                settings.notify.mutedAccounts.append(target)
            }
        }
        settings.notify.mutedAccounts.sort()
    }

    var summary: String {
        "新增 \(addedAccounts) 个账号，补全 \(updatedAccounts) 个账号，补充 \(tokensToAdd.count) 份登录凭据，新增 \(addedProfiles) 个分组。已有配置和登录凭据不会被覆盖。缺少或已过期的凭据需重新登录。"
    }
}

/// 密码只用于本次操作，不保存。PBKDF2-SHA256 + AES-256-GCM；认证失败不尝试解码明文。
enum AccountBackupCrypto {
    private struct Envelope: Codable {
        var format = "com.mgmail.accounts.encrypted"
        var version = 1
        var rounds = 600_000
        var salt: Data
        var sealed: Data
    }

    static func encrypt(_ backup: AccountBackup, password: String) throws -> Data {
        guard password.count >= 12 else { throw BackupError.message("备份密码至少需要 12 个字符。") }
        try backup.validate()
        var salt = Data(count: 32)
        let status = salt.withUnsafeMutableBytes {
            SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!)
        }
        guard status == errSecSuccess else { throw BackupError.message("无法生成加密随机数。") }
        let key = try derive(password, salt: salt, rounds: 600_000)
        let sealed = try AES.GCM.seal(JSONEncoder().encode(backup), using: key)
        guard let combined = sealed.combined else { throw BackupError.message("无法加密备份。") }
        let data = try JSONEncoder().encode(Envelope(salt: salt, sealed: combined))
        guard data.count <= 10 * 1024 * 1024 else { throw BackupError.message("备份文件过大。") }
        return data
    }

    static func decrypt(_ data: Data, password: String) throws -> AccountBackup {
        guard !password.isEmpty else { throw BackupError.message("请输入备份密码。") }
        guard data.count <= 10 * 1024 * 1024 else { throw BackupError.message("备份文件过大。") }
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        guard envelope.format == "com.mgmail.accounts.encrypted", envelope.version == 1,
              envelope.rounds == 600_000, envelope.salt.count == 32 else {
            throw BackupError.message("不支持此加密备份格式。")
        }
        let key = try derive(password, salt: envelope.salt, rounds: envelope.rounds)
        let plain: Data
        do {
            plain = try AES.GCM.open(AES.GCM.SealedBox(combined: envelope.sealed), using: key)
        } catch {
            throw BackupError.message("密码不正确或备份已损坏。")
        }
        let backup = try JSONDecoder().decode(AccountBackup.self, from: plain)
        try backup.validate()
        return backup
    }

    private static func derive(_ password: String, salt: Data, rounds: Int) throws -> SymmetricKey {
        let bytes = Array(password.utf8)
        var output = [UInt8](repeating: 0, count: 32)
        let status = bytes.withUnsafeBytes { passwordBytes in
            salt.withUnsafeBytes { saltBytes in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                    passwordBytes.baseAddress!.assumingMemoryBound(to: Int8.self), bytes.count,
                    saltBytes.baseAddress!.assumingMemoryBound(to: UInt8.self), salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(rounds), &output, output.count)
            }
        }
        guard status == kCCSuccess else { throw BackupError.message("无法派生备份密钥。") }
        return SymmetricKey(data: output)
    }
}
