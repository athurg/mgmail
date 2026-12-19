import Foundation

struct SimilarMailPosition: Equatable, Hashable {
    let index: Int
    let count: Int
}

protocol SimilarMailRow {
    var messageCount: Int { get }
    var fromEmail: String { get }
    var subject: String { get }
    var snippet: String { get }
    var date: Date? { get }
    var hasAttachment: Bool { get }
    var similarPosition: SimilarMailPosition? { get set }
}

private struct PreviewKey: Hashable {
    let sender: String
    let subject: String
    let snippet: String
    let hasAttachment: Bool
}

/// 输入已按时间倒序。每组固定以最新一封为准，避免连续的定时通知把时间窗口越拉越长。
func groupSimilarMail<Row: SimilarMailRow>(_ rows: [Row]) -> [Row] {
    var latest: [PreviewKey: Int] = [:]
    var followers: [Int: [Int]] = [:]
    var moved = Set<Int>()
    for (i, row) in rows.enumerated() {
        // 不能凭最后一封的摘要把含其他往来的整串会话一起操作。
        guard row.messageCount == 1, let date = row.date, row.fromEmail.contains("@"),
              row.snippet.contains(where: { !$0.isWhitespace }) else { continue }
        let key = PreviewKey(sender: row.fromEmail.lowercased(), subject: row.subject,
                             snippet: row.snippet, hasAttachment: row.hasAttachment)
        if let first = latest[key], let start = rows[first].date,
           start.timeIntervalSince(date) <= 3600 {
            followers[first, default: []].append(i)
            moved.insert(i)
        } else {
            latest[key] = i
        }
    }

    var result: [Row] = []
    result.reserveCapacity(rows.count)
    for i in rows.indices where !moved.contains(i) {
        var row = rows[i]
        guard let rest = followers[i] else {
            row.similarPosition = nil
            result.append(row)
            continue
        }
        row.similarPosition = SimilarMailPosition(index: 1, count: rest.count + 1)
        result.append(row)
        for (offset, j) in rest.enumerated() {
            var copy = rows[j]
            copy.similarPosition = SimilarMailPosition(index: offset + 2, count: rest.count + 1)
            result.append(copy)
        }
    }
    return result
}
