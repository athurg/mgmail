import Foundation

struct GmailFilter: Codable, Equatable {
    var id: String?
    var criteria = Criteria()
    var action = Action()

    static func decodeList(_ data: Data) throws -> [Self] {
        // 部分没有过滤器的账号返回 204 No Content。
        guard !data.isEmpty else { return [] }
        struct Response: Decodable { let filter: [GmailFilter]? }
        return try JSONDecoder().decode(Response.self, from: data).filter ?? []
    }

    struct Criteria: Codable, Equatable {
        var from, to, subject, query, negatedQuery: String?
        var hasAttachment, excludeChats: Bool?
        var size: Int32?
        var sizeComparison: String?

        var summary: String {
            [from.map { "来自 " + $0 }, to.map { "发给 " + $0 },
             subject.map { "主题 " + $0 }, query, negatedQuery.map { "排除 " + $0 },
             hasAttachment == true ? "有附件" : nil, excludeChats == true ? "排除聊天" : nil,
             size.map { (sizeComparison == "larger" ? "大于 " : "小于 ") + String($0) + " 字节" }]
                .compactMap { $0 }.joined(separator: " · ")
        }
    }

    struct Action: Codable, Equatable {
        var addLabelIds, removeLabelIds: [String]?
        var forward: String?

        static let additions = ["STARRED": "加星标", "IMPORTANT": "标为重要", "TRASH": "移到垃圾箱"]
        static let removals = ["INBOX": "跳过收件箱", "UNREAD": "标为已读",
                               "SPAM": "永不归入垃圾邮件", "IMPORTANT": "永不标为重要"]

        func summary(_ names: [String: String]) -> String {
            var parts = (addLabelIds ?? []).map { Self.additions[$0] ?? "添加 " + (names[$0] ?? $0) }
            parts += (removeLabelIds ?? []).map { Self.removals[$0] ?? "移除 " + (names[$0] ?? $0) }
            if let forward { parts.append("转发至 " + forward) }
            return parts.joined(separator: " · ")
        }

        mutating func set(_ key: WritableKeyPath<Self, [String]?>, _ id: String, enabled: Bool) {
            var ids = self[keyPath: key] ?? []
            ids.removeAll { $0 == id }
            if enabled { ids.append(id) }
            self[keyPath: key] = ids.isEmpty ? nil : ids
            if enabled {
                let opposite = key == \.addLabelIds ? \Self.removeLabelIds : \Self.addLabelIds
                set(opposite, id, enabled: false)
            }
        }
    }

    enum SaveError: LocalizedError {
        case incomplete(String)
        var errorDescription: String? {
            switch self {
            case .incomplete(let reason):
                return "新规则已创建，未能确认旧规则已删除。请刷新核对，避免重复执行。\n" + reason
            }
        }
    }

    // Gmail 没有 update。只有收到新的、不同的 ID，才可以删除旧规则。
    func save(create: (Self) async throws -> Self, delete: (String) async throws -> Void) async throws {
        var body = self
        body.id = nil
        let created = try await create(body)
        guard let id else { return }
        guard let newID = created.id, !newID.isEmpty, newID != id else {
            throw SaveError.incomplete("Gmail 未返回不同的规则 ID。")
        }
        do { try await delete(id) }
        catch { throw SaveError.incomplete(error.localizedDescription) }
    }
}
