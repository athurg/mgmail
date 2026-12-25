import Foundation

typealias JSONObject = [String: Any]

struct ToolFailure: Error {
    let code: String
    let message: String
    init(_ code: String, _ message: String) {
        self.code = code
        self.message = message
    }
    var json: JSONObject { ["error": code, "message": message] }
}

/// 直接读原子保存的快照，避开 SettingsStore 的迁移和 MailCache 的 touch。
struct MailTools {
    let root: URL
    let allowedAccount: String?

    let requestPermissions: Set<String>
    private var permissions: Set<String> {
        let allowed = AIAccess.load(root: root, flavor: AppFlavor.current)
        guard allowed.contains(.read) else { return [] }
        return requestPermissions.intersection(allowed.map(\.rawValue))
    }
    let online: Bool
    var schemas: [JSONObject] { MailTool.schemas(permissions) }

    private struct Settings: Decodable {
        let accounts: [StoredAccount]
        let profiles: [Profile]?
    }

    func load<T: Decodable>(_ type: T.Type, _ url: URL) throws -> T {
        guard let data = try? Data(contentsOf: url) else {
            throw ToolFailure("unavailable", "无法读取 \(url.lastPathComponent)，请先在 Mgmail 中配置并同步账号。")
        }
        guard let value = try? JSONDecoder().decode(type, from: data) else {
            throw ToolFailure("invalid_cache", "无法解析 \(url.lastPathComponent)。")
        }
        return value
    }

    func call(_ name: String, _ args: JSONObject) async throws -> JSONObject {
        guard let tool = MailTool.named(name) else { throw ToolFailure("unknown_tool", name) }
        if !permissions.contains(tool.permission ?? "read") {
            throw ToolFailure("disabled", "未授权，请检查设置 → AI 集成及 MCP 权限。")
        }
        try tool.validate(args)
        let settings = try load(Settings.self, root.appendingPathComponent("settings.json"))
        var accounts = settings.accounts.filter { allowedAccount == nil || $0.email == allowedAccount }
        let groups = (settings.profiles ?? []).filter { profile in
            allowedAccount == nil || accounts.contains { profile.memberEmails.contains($0.email) }
        }
        func members(_ profile: Profile) -> [StoredAccount] {
            var seen = Set<String>()
            return profile.memberEmails.compactMap { email in
                guard seen.insert(email).inserted else { return nil }
                return accounts.first { $0.email == email }
            }
        }
        if name == "groups" {
            return ["groups": groups.map { group -> JSONObject in
                let members = members(group)
                return ["id": group.id, "name": group.name, "accounts": members.map(\.email)]
            }]
        }
        var group: Profile?
        if let key = args["group"] as? String {
            let matches = groups.filter { $0.name == key }
            if let exact = groups.first(where: { $0.id == key }) {
                group = exact
            } else if matches.count > 1 {
                throw ToolFailure("ambiguous_group", "存在同名分组，请使用 groups 返回的分组 ID。")
            } else {
                group = matches.first
            }
            guard let group else { throw ToolFailure("unknown_group", "找不到该分组，请用 groups 查看。") }
            accounts = members(group)
        }
        if let email = args["account"] as? String {
            accounts = accounts.filter { $0.email == email }
            guard !accounts.isEmpty else { throw ToolFailure("unknown_account", "请使用 accounts 返回的邮箱地址。") }
        }
        if name == "accounts" {
            return ["accounts": accounts.map { ["email": $0.email, "displayName": $0.displayName] }]
        }
        if name == "unread" || name == "search" {
            return try query(name, args, accounts: accounts, group: group)
        }
        guard let email = args["account"] as? String else { throw ToolFailure("invalid_arguments", "缺少账号。") }
        let base = root.appendingPathComponent("Cache").appendingPathComponent(StorageKey.account(email))
        if name == "labels" {
            let labels = try load([GmailLabel].self, base.appendingPathComponent("labels/labels.json"))
            return ["labels": labels.map { ["id": $0.id, "name": $0.name, "type": $0.type ?? "unknown"] }]
        }
        if name == "refresh", args["id"] == nil {
            return try await refresh(email, base: base)
        }
        let pool = try load(AccountPool.self, base.appendingPathComponent("pool/pool.json"))
        if name == "read", let ids = args["ids"] as? [String] {
            let rows = ids.map { id -> JSONObject in
                guard let mail = pool.messages[id], mail.id == id else {
                    return ["id": id, "error": "not_found"]
                }
                do { return try read(mail, base: base, offset: 0) }
                catch {
                    var row = summary(mail)
                    row["error"] = failure(error).code
                    return row
                }
            }
            return ["account": email, "messages": rows, "complete": rows.allSatisfy { $0["error"] == nil }]
        }
        guard let id = args["id"] as? String, let mail = pool.messages[id], mail.id == id else {
            throw ToolFailure("not_found", "本地邮件池无此邮件。")
        }
        if name == "download" {
            let message = try cachedMessage(mail, base: base)
            return try await download(message, index: args["attachment"] as? Int ?? 0, email: email, base: base)
        }
        if name != "read" {
            return try await change(name, mail: mail, email: email, base: base, label: args["label"] as? String)
        }
        return try read(mail, base: base, offset: args["offset"] as? Int ?? 0)
    }

    // 统计只解码日期和标签，避免为每封邮件建立搜索文本。
    private struct LabelPool: Decodable {
        struct Entry: Decodable {
            let labelIds: [String]
            let date: Date?
        }
        let messages: [String: Entry]
    }

    private func query(_ name: String, _ args: JSONObject, accounts: [StoredAccount], group: Profile?) throws -> JSONObject {
        let window = try MailTimeRange(args)
        let query = MailSearchQuery.parse(args["query"] as? String ?? "")
        let label = args["label"] as? String
        var matches: [(email: String, mail: PooledMessage)] = []
        var counts: [JSONObject] = []
        var total = 0
        var unavailable: [String] = []
        for account in accounts {
            let email = account.email
            let file = root.appendingPathComponent("Cache/" + StorageKey.account(email) + "/pool/pool.json")
            do {
                if name == "unread" {
                    let pool = try load(LabelPool.self, file)
                    var index = MailboxQuery.UnreadCounts()
                    for entry in pool.messages.values where window.contains(entry.date) {
                        index.adjust(entry.labelIds, by: 1)
                    }
                    total += index["INBOX"]
                    counts.append(["email": email, "unread": index["INBOX"]])
                } else {
                    let pool = try load(AccountPool.self, file)
                    for mail in pool.messages.values where window.contains(mail.date) {
                        if let label, !mail.labelIds.contains(label) { continue }
                        if label != "TRASH" && label != "SPAM" &&
                            mail.labelIds.contains(where: { $0 == "TRASH" || $0 == "SPAM" }) { continue }
                        if query.matches(mail.searchable) { matches.append((email, mail)) }
                    }
                }
            } catch {
                if args["account"] != nil { throw error }
                unavailable.append(email)
            }
        }
        var result: JSONObject = ["complete": unavailable.isEmpty, "unavailableAccounts": unavailable]
        if window.after != nil || window.before != nil { result["timeRange"] = window.bounds }
        result["group"] = group?.name
        result["groupId"] = group?.id
        if name == "unread" {
            result["accounts"] = counts
            result["unread"] = total
        } else {
            matches.sort {
                let lhs = $0.mail.date ?? .distantPast
                let rhs = $1.mail.date ?? .distantPast
                if lhs != rhs { return lhs > rhs }
                if $0.email != $1.email { return $0.email < $1.email }
                return $0.mail.id < $1.mail.id
            }
            let page = matches.dropFirst(args["offset"] as? Int ?? 0).prefix(args["limit"] as? Int ?? 20)
            result["total"] = matches.count
            result["messages"] = page.map { item -> JSONObject in
                var row = summary(item.mail)
                row["account"] = item.email
                return row
            }
        }
        return result
    }

    private func summary(_ mail: PooledMessage) -> JSONObject {
        var row: JSONObject = ["id": mail.id, "threadId": mail.threadId, "from": mail.from,
                               "fromEmail": mail.fromEmail, "subject": mail.subject, "snippet": mail.snippet,
                               "labels": mail.labelIds, "hasAttachment": mail.hasAttachment,
                               "attachmentChecked": mail.attachmentChecked]
        row["date"] = mail.date?.ISO8601Format()
        return row
    }

    private func read(_ mail: PooledMessage, base: URL, offset: Int) throws -> JSONObject {
        let message = try cachedMessage(mail, base: base)
        var result = summary(mail)
        result["to"] = message.to
        result["cc"] = message.cc
        result["attachments"] = message.attachments.map { $0.filename }
        // 不用 WebKit 或 NSAttributedString 加载邮件中的远程资源。
        guard let doc = try? XMLDocument(xmlString: "<html><body>" + message.bodyHTML + "</body></html>",
                                         options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever]) else {
            throw ToolFailure("invalid_body", "正文解析失败。")
        }
        for node in try doc.nodes(forXPath: "//script|//style|//head|//template") { node.detach() }
        for node in try doc.nodes(forXPath: "//br|//p|//div|//li|//tr|//td") {
            (node as? XMLElement)?.addChild(XMLNode.text(withStringValue: "\n") as! XMLNode)
        }
        let text = (doc.rootElement()?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let remaining = text.dropFirst(offset)
        result["body"] = String(remaining.prefix(12000))
        if remaining.count > 12000 { result["nextOffset"] = offset + 12000 }
        result["attachmentDetails"] = message.attachments.enumerated().map { i, item -> JSONObject in
            ["index": i + 1, "name": item.filename, "size": item.size, "mimeType": item.mimeType]
        }
        return result
    }

    private func cachedMessage(_ mail: PooledMessage, base: URL) throws -> RenderedMessage {
        for (kind, key) in [("message", mail.id), ("thread", mail.threadId)] {
            let file = base.appendingPathComponent(kind).appendingPathComponent(StorageKey.sanitize(key) + ".json")
            guard let thread = try? load(CachedThread.self, file), thread.version == CachedThread.currentVersion,
                  let message = thread.messages.first(where: { $0.id == mail.id }) else { continue }
            return message
        }
        throw ToolFailure("body_unavailable", "未找到可用的缓存正文，请先在 Mgmail 中打开该邮件。")
    }
}
