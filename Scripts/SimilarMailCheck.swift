import Foundation

@main
struct SimilarMailCheck {
    struct Row: SimilarMailRow {
        let id: String
        var messageCount = 1
        var account = "a"
        var fromEmail = "sender@example.org"
        var subject = "周报"
        var snippet = "本周进度"
        var hasAttachment = false
        var date: Date? = Date(timeIntervalSince1970: 7200)
        var similarPosition: SimilarMailPosition?
    }

    static func main() {
        let first = Row(id: "1")
        let unrelated = Row(id: "2", subject: "其他")
        let cross = Row(id: "3", account: "b", fromEmail: "Sender@example.org")
        let same = Row(id: "4", date: Date(timeIntervalSince1970: 3600))
        let earlier = Row(id: "5", date: Date(timeIntervalSince1970: 3599))
        let grouped = groupSimilarMail([first, unrelated, cross, same, earlier])
        precondition(grouped.map(\.id) == ["1", "3", "4", "2", "5"])
        precondition(grouped.map(\.similarPosition) == [
            .init(index: 1, count: 3), .init(index: 2, count: 3),
            .init(index: 3, count: 3), nil, nil
        ])
        let remaining = groupSimilarMail([grouped[2], earlier])
        precondition(remaining.first?.similarPosition == .init(index: 1, count: 2))
        precondition(groupSimilarMail([grouped[1]])[0].similarPosition == nil)

        for other in [Row(id: "thread", messageCount: 2), Row(id: "6", fromEmail: "other@example.org"),
                      Row(id: "7", snippet: "不同内容"), Row(id: "8", hasAttachment: true)] {
            precondition(groupSimilarMail([first, other]).allSatisfy { $0.similarPosition == nil })
        }
        for incomplete in [Row(id: "9", snippet: " "), Row(id: "10", date: nil),
                           Row(id: "11", fromEmail: "")] {
            precondition(groupSimilarMail([incomplete, incomplete]).allSatisfy { $0.similarPosition == nil })
        }
        print("✓ 相似邮件分组检查通过")
    }
}
