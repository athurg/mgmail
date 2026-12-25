import Foundation

/// 相对时间按实际经过的小时数计算，日期按本机时区解释。统一使用左闭右开区间。
struct MailTimeRange {
    enum Period: String, CaseIterable {
        case today, yesterday
        case threeDays = "three-days"
    }

    let after: Date?
    let before: Date?

    init(_ args: JSONObject, now: Date = Date()) throws {
        let days = args["days"] as? Int
        let hours = args["hours"] as? Int
        let end = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970 * 1000) / 1000)
        if let preset = args["period"] as? String {
            guard let period = Period(rawValue: preset), days == nil, hours == nil,
                  args["after"] == nil, args["before"] == nil else {
                throw ToolFailure("invalid_arguments", "period 仅支持 today、yesterday、three-days，不能与其他时间条件组合。")
            }
            let calendar = Calendar.current
            let midnight = calendar.startOfDay(for: end)
            switch period {
            case .today:
                after = midnight
                before = end
            case .yesterday:
                // 跨夏令时切换时，上一自然日可能不是 24 小时。
                after = calendar.startOfDay(for: midnight.addingTimeInterval(-1))
                before = midnight
            case .threeDays:
                after = end.addingTimeInterval(-72 * 3600)
                before = end
            }
        } else if days != nil || hours != nil {
            guard days == nil || hours == nil, args["after"] == nil, args["before"] == nil else {
                throw ToolFailure("invalid_arguments", "days、hours、绝对时间范围只能选一种。")
            }
            before = end
            after = end.addingTimeInterval(-Double((days ?? 0) * 24 + (hours ?? 0)) * 3600)
        } else {
            after = try (args["after"] as? String).map(Self.parse)
            before = try (args["before"] as? String).map(Self.parse)
            if let after, let before, after >= before {
                throw ToolFailure("invalid_arguments", "after 必须早于 before。")
            }
        }
    }

    func contains(_ date: Date?) -> Bool {
        guard let date else { return after == nil && before == nil }
        if let after, date < after { return false }
        if let before, date >= before { return false }
        return true
    }

    var bounds: [String: String] {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var result: [String: String] = [:]
        result["after"] = after.map(formatter.string)
        result["before"] = before.map(formatter.string)
        return result
    }

    private static func parse(_ value: String) throws -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.isLenient = false
        if value.wholeMatch(of: #/[0-9]{4}-[0-9]{2}-[0-9]{2}/#) != nil {
            formatter.timeZone = .current
            formatter.dateFormat = "yyyy-MM-dd"
        } else if value.wholeMatch(of: #/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,3})?(Z|[+-][0-9]{2}:[0-9]{2})/#) != nil {
            formatter.dateFormat = value.contains(".") ? "yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX" : "yyyy-MM-dd'T'HH:mm:ssXXXXX"
        } else {
            throw ToolFailure("invalid_arguments", "请使用 YYYY-MM-DD 或带时区的 ISO 8601 时间，例如 2026-12-22T09:00:00+08:00。")
        }
        guard let date = formatter.date(from: value) else {
            throw ToolFailure("invalid_arguments", "无效日期或时间。")
        }
        return date
    }
}
