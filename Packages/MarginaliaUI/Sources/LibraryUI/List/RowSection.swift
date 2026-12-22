import Foundation
import MarginaliaCore

struct RowSection: Identifiable, Equatable {
    enum Period: Int, Sendable { case today, week, earlier
        var title: String { switch self { case .today: "Today"; case .week: "This Week"; case .earlier: "Earlier" } }
    }
    let period: Period
    var rows: [ItemRow]
    var id: Period { period }

    /// Expects `rows` sorted newest-first.
    static func group(_ rows: [ItemRow], now: Date = .now, calendar: Calendar = .current) -> [RowSection] {
        let today = calendar.startOfDay(for: now), week = calendar.date(byAdding: .day, value: -6, to: today) ?? today
        var sections: [RowSection] = []
        for row in rows {
            let period: Period = row.addedAt >= today ? .today : row.addedAt >= week ? .week : .earlier
            if sections.last?.period == period { sections[sections.count - 1].rows.append(row) }
            else if let i = sections.firstIndex(where: { $0.period == period }) { sections[i].rows.append(row) }
            else { sections.append(RowSection(period: period, rows: [row])) }
        }
        return sections.sorted { $0.period.rawValue < $1.period.rawValue }
    }
}
