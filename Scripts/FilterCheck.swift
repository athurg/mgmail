import Foundation

@main
struct FilterCheck {
    enum Failure: Error { case network }

    static func main() async throws {
        let json = #"""
        {"id":"old","criteria":{"from":"a@example.com","negatedQuery":"urgent","sizeComparison":"larger","size":256,"hasAttachment":true},"action":{"forward":"b@example.com","addLabelIds":["Label_1","CATEGORY_UPDATES"],"removeLabelIds":["INBOX","IMPORTANT"]}}
        """#
        for empty in ["", "{}", #"{"filter":[]}"#] {
            let rules = try GmailFilter.decodeList(Data(empty.utf8))
            precondition(rules.isEmpty)
        }
        do {
            _ = try GmailFilter.decodeList(Data("{".utf8))
            fatalError("截断的 JSON 不能当作空列表")
        } catch is DecodingError {}
        var rule = try JSONDecoder().decode(GmailFilter.self, from: Data(json.utf8))
        let list = try GmailFilter.decodeList(Data(#"{"filter":[\#(json)]}"#.utf8))
        precondition(list == [rule])
        rule.action.set(\.addLabelIds, "IMPORTANT", enabled: true)
        precondition(rule.action.removeLabelIds == ["INBOX"])
        rule.criteria.subject = "Report"
        var deleted: [String] = []
        func remove(_ id: String) { deleted.append(id) }
        func create(_ body: GmailFilter) throws -> GmailFilter {
            let data = try JSONEncoder().encode(body)
            let object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            precondition(object["id"] == nil)
            precondition(body.criteria.size == 256 && body.criteria.subject == "Report")
            precondition(body.action.addLabelIds == ["Label_1", "CATEGORY_UPDATES", "IMPORTANT"])
            precondition(body.action.forward == "b@example.com")
            var result = body
            result.id = "new"
            return result
        }
        do {
            try await rule.save(create: { _ in throw Failure.network }, delete: remove)
            fatalError()
        } catch Failure.network {}
        for id in [nil, "", "old"] {
            do {
                try await rule.save(create: { _ in GmailFilter(id: id) }, delete: remove)
                fatalError()
            } catch GmailFilter.SaveError.incomplete {}
        }
        precondition(deleted.isEmpty)
        do {
            try await rule.save(create: create, delete: { _ in throw Failure.network })
            fatalError()
        } catch GmailFilter.SaveError.incomplete {}
        try await rule.save(create: create, delete: remove)
        precondition(deleted == ["old"])
        rule.id = nil
        try await rule.save(create: create, delete: remove)
        precondition(deleted == ["old"])
        print("过滤器检查通过")
    }
}
