import Foundation
import UsageCore

enum Display {
    private static let locale = Locale(identifier: "zh_CN")

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    private static let dateTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter
    }()

    private static let groupingFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 0
        return formatter
    }()

    static func time(_ date: Date) -> String {
        timeFormatter.string(from: date)
    }

    static func dateTime(_ date: Date) -> String {
        dateTimeFormatter.string(from: date)
    }

    static func percent(_ value: Double) -> String {
        "\(Int(value.rounded()))%"
    }

    static func count(_ value: Int64?) -> String {
        guard let value else { return "—" }
        return groupingFormatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    static func compactCount(_ value: Int64?) -> String {
        guard let value else { return "—" }
        let magnitude = abs(Double(value))
        if magnitude >= 1_000_000 {
            return String(format: "%.2fM", Double(value) / 1_000_000)
        }
        if magnitude >= 10_000 {
            return String(format: "%.1fK", Double(value) / 1_000)
        }
        return groupingFormatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    static func speed(_ value: Double) -> String {
        String(format: "%.1f tok/s", value)
    }

    static func speedBasis(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "无可信时长" }
        if raw.hasPrefix("mixed") {
            return "混合时长口径"
        }
        if raw.contains("duration") {
            return "生成 tokens ÷ 实测时长"
        }
        return raw
    }

    /// Short relative age for a cached reading. Always paired with an absolute
    /// time in a tooltip so "刚刚" never hides the real timestamp.
    static func freshness(_ date: Date, now: Date = Date()) -> String {
        let interval = max(0, now.timeIntervalSince(date))
        if interval < 90 { return "刚刚" }
        let minutes = Int(interval / 60)
        if minutes < 60 { return "\(minutes) 分钟前" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours) 小时前" }
        let days = hours / 24
        return "\(days) 天前"
    }

    /// Compact stamp for cached readings: today shows only the clock, older
    /// data keeps the date so a stale number cannot look recent.
    static func stamp(_ date: Date, now: Date = Date()) -> String {
        if Calendar.current.isDate(date, inSameDayAs: now) {
            return time(date)
        }
        return dateTime(date)
    }

    static func reset(_ date: Date, now: Date = Date()) -> String {
        let interval = date.timeIntervalSince(now)
        if interval <= 0 {
            return "即将重置"
        }
        let minutes = Int(interval / 60)
        if minutes < 60 {
            return "\(max(1, minutes)) 分后重置"
        }
        let hours = minutes / 60
        let remainder = minutes % 60
        if hours < 24 {
            return remainder == 0 ? "\(hours) 小时后重置" : "\(hours) 小时 \(remainder) 分后重置"
        }
        let days = hours / 24
        return "\(days) 天后重置"
    }
}

extension UsageSource {
    var title: String {
        switch self {
        case .codex:
            return "Codex"
        case .openCode:
            return "OpenCode"
        case .ccSwitch:
            return "CC Switch"
        case .antigravity:
            return "Antigravity"
        }
    }

    var suggestedPath: String {
        let home = NSHomeDirectory()
        switch self {
        case .codex:
            return home + "/.codex/sessions"
        case .openCode:
            return home + "/.local/share/opencode"
        case .ccSwitch:
            return home + "/.cc-switch"
        case .antigravity:
            return ""
        }
    }

    var hint: String {
        switch self {
        case .codex:
            return "Codex 会话目录（通常是 .codex/sessions）"
        case .openCode:
            return "包含 opencode*.db 的目录，或单个 .db 文件"
        case .ccSwitch:
            return "包含 cc-switch 数据库的目录，或单个 .db 文件"
        case .antigravity:
            return "Antigravity 会话数据库或 JSON/JSONL 导出目录"
        }
    }
}
