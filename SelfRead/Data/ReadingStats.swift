import Foundation
import Observation

/// 阅读统计：每日阅读时长、每日阅读章节数、每本书累计时长。
/// 仅在阅读器处于前台、且最近 2 分钟内有翻页 / 滚动时计时。
@MainActor
@Observable
final class ReadingStats {
    struct Day: Codable, Hashable {
        var seconds: Double = 0
        var chapters: Int = 0
    }

    struct Data: Codable {
        var days: [String: Day] = [:]
        var books: [String: Double] = [:]
        var bookTitles: [String: String] = [:]
    }

    private(set) var data = Data()

    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private var lastActivity: Date?
    @ObservationIgnored private var lastChapter: (book: String, chapter: Int)?
    @ObservationIgnored private var dirty = false
    @ObservationIgnored private var lastSave = Date()

    static let idleLimit: TimeInterval = 120

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        fileURL = dir.appending(path: "stats.json")
        if let raw = try? Foundation.Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(Data.self, from: raw) {
            data = decoded
        }
    }

    static func dayKey(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// 阅读位置变化（翻页 / 滚动）时调用
    func recordActivity(book: BookMeta, chapter: Int) {
        lastActivity = .now
        data.bookTitles[book.id] = book.title
        if lastChapter?.book != book.id || lastChapter?.chapter != chapter {
            if lastChapter != nil {
                data.days[Self.dayKey(.now), default: Day()].chapters += 1
                dirty = true
            }
            lastChapter = (book.id, chapter)
        }
    }

    /// 计时心跳：最近有活动才累计
    func tick(book: BookMeta, seconds: Double) {
        guard let lastActivity, Date().timeIntervalSince(lastActivity) < Self.idleLimit else { return }
        data.days[Self.dayKey(.now), default: Day()].seconds += seconds
        data.books[book.id, default: 0] += seconds
        dirty = true
        // 每分钟落盘一次，进程被系统结束或崩溃时最多丢 1 分钟
        if Date().timeIntervalSince(lastSave) > 60 { save() }
    }

    /// 换源：累计时长并入新的书籍编号
    func move(from oldId: String, to book: BookMeta) {
        guard oldId != book.id else { return }
        if let seconds = data.books.removeValue(forKey: oldId) { data.books[book.id, default: 0] += seconds }
        data.bookTitles[oldId] = nil
        data.bookTitles[book.id] = book.title
        // 同一章换了来源，不算新读一章
        lastChapter = nil
        dirty = true
    }

    /// 离开阅读器：重置活动状态
    func endSession() {
        lastActivity = nil
        lastChapter = nil
        save()
    }

    func save() {
        guard dirty, let raw = try? JSONEncoder().encode(data) else { return }
        try? raw.write(to: fileURL, options: .atomic)
        dirty = false
        lastSave = .now
    }

    // MARK: 查询

    func seconds(on date: Date) -> Double { data.days[Self.dayKey(date)]?.seconds ?? 0 }

    func chapters(on date: Date) -> Int { data.days[Self.dayKey(date)]?.chapters ?? 0 }

    /// 最近 n 天（含今天），按日期升序
    func recentDays(_ n: Int) -> [(date: Date, seconds: Double)] {
        let today = Calendar.current.startOfDay(for: .now)
        return (0..<n).reversed().compactMap { offset in
            guard let date = Calendar.current.date(byAdding: .day, value: -offset, to: today) else { return nil }
            return (date, seconds(on: date))
        }
    }

    var thisWeekSeconds: Double {
        guard let start = Calendar.current.dateInterval(of: .weekOfYear, for: .now)?.start else { return 0 }
        return recentDays(7).filter { $0.date >= start }.reduce(0) { $0 + $1.seconds }
    }

    var topBooks: [(id: String, title: String, seconds: Double)] {
        data.books.map { ($0.key, data.bookTitles[$0.key] ?? $0.key, $0.value) }
            .sorted { $0.2 > $1.2 }
    }
}
