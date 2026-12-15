// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// A civil day is sortable as ASCII and has no time of day to shift across time zones.
enum DailyTasksDate: Equatable, Sendable {
    case due(String), unclear, undated

    static func today(_ now: Date = Date(), in zone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return String(
            format: "%04d-%02d-%02d", calendar.component(.year, from: now),
            calendar.component(.month, from: now), calendar.component(.day, from: now))
    }

    /// One literal, final @due(YYYY-MM-DD) word. Ignore escapes, inline code and
    /// bracketed link text/destinations. An unclosed span never contributes a date.
    static func parse(_ label: String) -> Self {
        guard label.utf8.contains(64) else { return .undated }
        let bytes = Array(label.utf8)
        var index = 0, ticks = 0, brackets = 0, destination = 0
        var start: Int?
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 96 {
                let first = index
                repeat { index += 1 } while index < bytes.count && bytes[index] == 96
                if ticks == 0 { ticks = index - first } else if ticks == index - first { ticks = 0 }
                continue
            }
            defer { index += 1 }
            guard ticks == 0 else { continue }
            if byte == 92 {
                index += 1
                continue
            }
            if destination > 0 {
                if byte == 40 { destination += 1 }
                if byte == 41 { destination -= 1 }
                continue
            }
            if byte == 91 { brackets += 1 }
            if byte == 93 && brackets > 0 {
                brackets -= 1
                if brackets == 0 && index + 1 < bytes.count && bytes[index + 1] == 40 {
                    destination = 1
                    index += 1
                }
            }
            guard brackets == 0, byte == 64, index == 0 || bytes[index - 1] == 32 || bytes[index - 1] == 9,
                bytes[index...].starts(with: "@due(".utf8)
            else { continue }
            guard start == nil else { return .unclear }
            start = index + 5
        }
        guard let start else { return .undated }
        guard bytes.count == start + 11, bytes.last == 41 else { return .unclear }
        let date = Array(bytes[start..<(start + 10)])
        guard date[4] == 45, date[7] == 45 else { return .unclear }
        func number(_ range: Range<Int>) -> Int? {
            guard date[range].allSatisfy({ (48...57).contains($0) }) else { return nil }
            return date[range].reduce(0) { $0 * 10 + Int($1) - 48 }
        }
        guard let year = number(0..<4), year > 0, let month = number(5..<7), (1...12).contains(month),
            let day = number(8..<10)
        else { return .unclear }
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let lengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard (1...lengths[month - 1]).contains(day) else { return .unclear }
        return .due(String(decoding: date, as: UTF8.self))
    }

    /// Keep tasks grouped by civil date, followed by invalid dates and then undated tasks.
    var key: String {
        switch self {
        case .due(let date): return date
        case .unclear: return "a"
        case .undated: return "b"
        }
    }
}
