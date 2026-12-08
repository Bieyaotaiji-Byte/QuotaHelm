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

    /// Compact token counts use K/M/B/T/P/E. A value that would round to
    /// `1000.0M` is promoted to the next unit first, so no row ever reads
    /// "1000M". The exact Int64 stays available through `count(_:)` for help
    /// tips and VoiceOver; this function only shortens what is drawn.
    static func compactCount(_ value: Int64?) -> String {
        guard let value else { return "—" }
        let negative = value < 0
        let magnitude = value.magnitude
        guard magnitude >= 1_000 else {
            let exact = groupingFormatter.string(from: NSNumber(value: value)) ?? "\(value)"
            return exact
        }

        var unitIndex = 0
        while unitIndex + 1 < compactUnits.count,
              magnitude >= compactUnits[unitIndex + 1].threshold {
            unitIndex += 1
        }
        // Promote before formatting when the rounded number would print as
        // 1000 in the current unit. The comparison is integer-only, so a
        // binary Double cannot make 999,999 look like 1000.00M.
        while unitIndex + 1 < compactUnits.count,
              magnitude >= compactUnits[unitIndex].rollover {
            unitIndex += 1
        }

        let unit = compactUnits[unitIndex]
        let scaled = Double(magnitude) / Double(unit.divisor)
        let number = String(
            format: "%.\(unit.decimals)f",
            locale: posixLocale,
            scaled
        )
        return (negative ? "-" : "") + number + unit.suffix
    }

    private struct CompactUnit {
        let divisor: UInt64
        let suffix: String
        let decimals: Int
        /// Smallest magnitude that belongs in this unit.
        let threshold: UInt64
        /// Smallest magnitude whose fixed-decimal rendering would reach
        /// 1000.0 in this unit (round half up).
        let rollover: UInt64
    }

    private static let compactUnits: [CompactUnit] = {
        let specs: [(UInt64, String, Int)] = [
            (1_000, "K", 1),
            (1_000_000, "M", 2),
            (1_000_000_000, "B", 2),
            (1_000_000_000_000, "T", 2),
            (1_000_000_000_000_000, "P", 2),
            (1_000_000_000_000_000_000, "E", 2)
        ]
        return specs.map { divisor, suffix, decimals in
            let factor = UInt64(pow(10.0, Double(decimals)))
            let rollover: UInt64
            if divisor > UInt64.max / 1_000 {
                // The largest unit has no successor; it is never promoted.
                rollover = .max
            } else {
                rollover = divisor * 1_000 - divisor / (2 * factor)
            }
            return CompactUnit(
                divisor: divisor,
                suffix: suffix,
                decimals: decimals,
                threshold: divisor,
                rollover: rollover
            )
        }
    }()

    private static let posixLocale = Locale(identifier: "en_US_POSIX")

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
    /// Sources the usage overview is allowed to aggregate. CC Switch is kept
    /// for decoding history but is deliberately absent; newer sources stay out
    /// until their own panel work opts in.
    static let overviewSources = dashboardSources

    /// Sources the settings and picker may expose. CC Switch is the only
    /// deliberate exclusion; using `allCases` keeps any source another branch
    /// adds configurable without this file knowing its enum case.
    static var configurableUsageSources: [UsageSource] {
        dashboardSources
    }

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
        case .dsh:
            return "DSH / Next"
        case .dshNext:
            return "DSH Next"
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
        case .dsh:
            return home + "/.dsh/sessions"
        case .dshNext:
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
        case .dsh:
            return "DSH 会话目录，也包含写入同一目录的 DSH Next 会话"
        case .dshNext:
            return "仅填写独立的 DSH Next 会话目录"
        }
    }
}
