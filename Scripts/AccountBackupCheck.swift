import Foundation

@main
struct AccountBackupCheck {
    static func main() throws {
        let client = Data(#"{"installed":{"client_id":"test-client"}}"#.utf8)
        var local = AppSettings()
        local.accounts = [StoredAccount(email: "A@example.com", displayName: "本机名", note: "", colorHex: "#123456")]
        local.profiles = [Profile(id: "local", name: "工作", colorIndex: 1, memberEmails: ["A@example.com"])]
        local.display.conversationView = true
        local.currentProfileID = "local"
        let backup = AccountBackup(
            accounts: [
                StoredAccount(email: "a@EXAMPLE.com", displayName: "云端名", note: "补充备注", avatarURL: "https://example.com/avatar"),
                StoredAccount(email: "B@example.com", displayName: "新增账号"),
            ],
            profiles: [
                Profile(id: "remote", name: "工作", colorIndex: 2, memberEmails: ["b@example.com", "a@example.com"]),
                Profile(id: "other", name: "其它", colorIndex: 3, memberEmails: ["a@example.com", "b@example.com", "unknown@example.com"]),
            ],
            mutedAccounts: ["B@EXAMPLE.COM"],
            refreshTokens: ["a@example.com": "remote-token-a", "B@example.com": "remote-token-b"],
            oauthClient: client)
        let plan = try AccountBackupMerge(backup: backup, local: local, tokens: ["A@example.com": "local-token-a"])
        precondition(plan.addedAccounts == 1 && plan.updatedAccounts == 1)
        precondition(plan.settings.accounts.count == 2)
        precondition(plan.settings.accounts[0].email == "A@example.com")
        precondition(plan.settings.accounts[0].displayName == "本机名")
        precondition(plan.settings.accounts[0].note == "补充备注")
        precondition(plan.settings.accounts[0].colorHex == "#123456")
        precondition(plan.tokensToAdd == ["b@example.com": "remote-token-b"])
        precondition(plan.settings.profiles[0].memberEmails == ["A@example.com", "b@example.com"])
        precondition(plan.settings.profiles[1].memberEmails.isEmpty)
        precondition(plan.settings.notify.mutedAccounts == ["b@example.com"])
        precondition(plan.settings.display == local.display && plan.settings.currentProfileID == "local")

        let again = try AccountBackupMerge(backup: backup, local: plan.settings,
                                          tokens: ["A@example.com": "local-token-a", "b@example.com": "remote-token-b"])
        precondition(again.settings == plan.settings)
        precondition(again.addedAccounts == 0 && again.updatedAccounts == 0 && again.tokensToAdd.isEmpty)

        let empty = try AccountBackupMerge(backup: backup, local: AppSettings(), tokens: [:])
        precondition(empty.settings.accounts.count == 2 && empty.tokensToAdd.count == 2)
        precondition(empty.settings.profiles.flatMap(\.memberEmails).count == 2)

        let password = "测试密码-password-2026"
        let encrypted = try AccountBackupCrypto.encrypt(backup, password: password)
        let another = try AccountBackupCrypto.encrypt(backup, password: password)
        precondition(encrypted != another, "相同输入也必须使用新的盐和 nonce")
        precondition(!String(decoding: encrypted, as: UTF8.self).contains("remote-token"))
        let decoded = try AccountBackupCrypto.decrypt(encrypted, password: password)
        precondition(decoded.accounts == backup.accounts && decoded.refreshTokens == backup.refreshTokens)
        expectFailure { _ = try AccountBackupCrypto.decrypt(encrypted, password: "wrong-password") }
        expectFailure { _ = try AccountBackupCrypto.encrypt(backup, password: "short") }
        var envelope = try JSONSerialization.jsonObject(with: encrypted) as! [String: Any]
        var sealed = Data(base64Encoded: envelope["sealed"] as! String)!
        sealed[sealed.count - 1] ^= 1
        envelope["sealed"] = sealed.base64EncodedString()
        let tampered = try JSONSerialization.data(withJSONObject: envelope)
        expectFailure { _ = try AccountBackupCrypto.decrypt(tampered, password: password) }
        envelope["rounds"] = 1
        let weak = try JSONSerialization.data(withJSONObject: envelope)
        expectFailure { _ = try AccountBackupCrypto.decrypt(weak, password: password) }
        var invalid = backup
        invalid.version = 2
        expectFailure { try invalid.validate() }
        invalid = backup
        invalid.accounts.append(backup.accounts[0])
        expectFailure { try invalid.validate() }
        invalid = backup
        invalid.refreshTokens["not-in-backup@example.com"] = "token"
        expectFailure { try invalid.validate() }
        print("账号备份自检通过：合并去重、本机优先、分组互斥、重复导入、加密往返、错误密码、篡改与格式校验。")
    }

    static func expectFailure(_ action: () throws -> Void) {
        do {
            try action()
            preconditionFailure("应当拒绝此输入")
        } catch {}
    }
}
