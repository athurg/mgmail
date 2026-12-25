import CryptoKit
import Foundation

extension MailTools {
    private func api(_ email: String) throws -> GmailAPI {
        guard online else {
            throw ToolFailure("offline", "MGMAIL_DATA_DIR 自定义数据目录禁止访问 Gmail。")
        }
        return GmailAPI(account: email)
    }

    private func save<T: Encodable>(_ value: T, at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }

    private func updatePool(_ base: URL, _ change: (inout AccountPool) throws -> Void) throws {
        try MailCache.withPoolLock(base) {
            let url = base.appendingPathComponent("pool/pool.json")
            var pool = FileManager.default.fileExists(atPath: url.path)
                ? try load(AccountPool.self, url) : AccountPool()
            try change(&pool)
            try save(pool, at: url)
        }
    }

    // 只合并最近一页，不推进桌面端的 historyId 或回溯游标。
    func refresh(_ email: String, base: URL) async throws -> JSONObject {
        let client = try api(email)
        let labels = try await client.listLabels()
        let page = try await client.listMessages(labelId: nil, query: nil, pageToken: nil, maxResults: 50)
        let ids = (page.messages ?? []).map(\.id)
        guard let batch = await MailStore().fetchMetadata(ids, api: client), batch.failed.isEmpty else {
            throw ToolFailure("refresh_failed", "部分邮件摘要获取失败，请重试。")
        }
        let url = base.appendingPathComponent("labels/labels.json")
        let old = (try? load([GmailLabel].self, url)) ?? []
        try save(labels.map { label in
            guard let color = old.first(where: { $0.id == label.id })?.color else { return label }
            return label.withColor(color)
        }, at: url)
        try updatePool(base) { pool in
            for var item in batch.messages {
                if let previous = pool.messages[item.id] {
                    item.hasAttachment = previous.hasAttachment
                    item.attachmentChecked = previous.attachmentChecked
                }
                pool.messages[item.id] = item
            }
            pool.forget(Set(batch.gone))
            pool.refreshOldest()
        }
        return ["updated": batch.messages.count, "labels": labels.count, "scope": "latest_50"]
    }

    func change(_ name: String, mail: PooledMessage, email: String, base: URL, label: String?) async throws -> JSONObject {
        let id = mail.id
        if name == "refresh" {
            let raw = try await api(email).getMessage(id: id)
            guard raw.id == id else { throw ToolFailure("refresh_failed", "邮件 ID 不匹配。") }
            let rendered = MessageBodyLoader.render(raw)
            let body = await MessageBodyLoader.resolveInline([rendered], rawMessages: [raw], account: email)
            guard body.complete else { throw ToolFailure("refresh_failed", "内联图片下载不完整，保留原缓存。") }
            let thread = CachedThread(subject: rendered.subject, messages: body.messages)
            try save(thread, at: base.appendingPathComponent("message/" + StorageKey.sanitize(id) + ".json"))
            try updatePool(base) { pool in
                var updated = PooledMessage(raw)
                if let old = pool.messages[id], old.attachmentChecked {
                    updated.attachmentChecked = true
                    updated.hasAttachment = old.hasAttachment
                }
                pool.messages[id] = updated
                pool.refreshOldest()
            }
            return ["id": id, "updated": true]
        }

        let target: String
        let adding: Bool
        switch name {
        case "mark_read", "mark_unread":
            target = "UNREAD"
            adding = name == "mark_unread"
        case "archive", "unarchive":
            guard !mail.labelIds.contains("SPAM"), !mail.labelIds.contains("TRASH") else {
                throw ToolFailure("invalid_state", "不能对垃圾邮件或废纸篓中的邮件执行归档操作。")
            }
            target = "INBOX"
            adding = name == "unarchive"
        case "add_label", "remove_label":
            let labels = try load([GmailLabel].self, base.appendingPathComponent("labels/labels.json"))
            guard let label, labels.contains(where: { $0.id == label && $0.type == "user" }) else {
                throw ToolFailure("invalid_label", "请使用 labels 中的自定义标签 ID。")
            }
            target = label
            adding = name == "add_label"
        default: throw ToolFailure("unknown_tool", name)
        }
        try await api(email).modifyMessage(id: id, add: adding ? [target] : [], remove: adding ? [] : [target])
        do {
            try updatePool(base) { pool in
                guard let item = pool.messages[id] else { throw CocoaError(.fileNoSuchFile) }
                var labels = Set(item.labelIds)
                if adding { labels.insert(target) } else { labels.remove(target) }
                pool.messages[id]?.labelIds = labels.sorted()
            }
        } catch {
            throw ToolFailure("remote_applied", "Gmail 已修改，本地缓存更新失败，请刷新。")
        }
        return ["id": id, "action": name, "label": target, "applied": true]
    }

    func download(_ message: RenderedMessage, index: Int, email: String, base: URL) async throws -> JSONObject {
        guard index > 0, index <= message.attachments.count else {
            throw ToolFailure("invalid_attachment", "请使用 read 返回的 attachmentDetails.index。")
        }
        let item = message.attachments[index - 1]
        // Gmail 重新获取正文后 attachmentId 可能变化。消息内容不变，用位置和文件信息复用下载。
        let key = "\(message.id):\(index):\(item.size):\(item.filename)"
        let digest = SHA256.hash(data: Data(key.utf8))
        let dir = base.appendingPathComponent("attachment")
        let cache = dir.appendingPathComponent(digest.map { String(format: "%02x", $0) }.joined())
        let data: Data
        let cached: Bool
        if let bytes = try? Data(contentsOf: cache) {
            data = bytes
            cached = true
        } else {
            data = try await api(email).getAttachment(messageID: message.id, attachmentId: item.attachmentId)
            cached = false
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: cache, options: .atomic)
        }
        // 绝不使用邮件给出的目录，也不接受模型指定的任意写入路径。
        let downloads = online ? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
                               : root.appendingPathComponent("Downloads")
        let folder = downloads.appendingPathComponent("Mgmail/" + UUID().uuidString)
        let filename = (item.filename as NSString).lastPathComponent
        let file = folder.appendingPathComponent(filename.hasPrefix(".") || filename.isEmpty ? "attachment" : filename)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.write(to: file, options: .withoutOverwriting)
        } catch { throw ToolFailure("save_failed", "无法保存附件。") }
        return ["path": file.path, "bytes": data.count, "cached": cached]
    }
}
