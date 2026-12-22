import Charts
import SwiftUI

/// 阅读统计：今日 / 本周时长、近 30 天每日时长、各书累计时长
struct StatsView: View {
    @Environment(AppModel.self) private var app
    @Environment(ReaderSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @State private var selectedDate: Date?

    var body: some View {
        let stats = app.stats
        let days = stats.recentDays(30)
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        statTile("今日", value: Self.minutesText(stats.seconds(on: .now)))
                        statTile("本周", value: Self.minutesText(stats.thisWeekSeconds))
                        statTile("今日章节", value: "\(stats.chapters(on: .now))")
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }

                Section {
                    chart(days)
                        .frame(height: 200)
                        .padding(.vertical, 8)
                } header: {
                    Text("近 30 天阅读时长（分钟）")
                } footer: {
                    Text("点按或拖动柱子查看当天时长。只统计阅读器在前台且 2 分钟内有翻页或滚动的时间。")
                }

                Section("各书累计") {
                    if stats.topBooks.isEmpty {
                        Text("还没有阅读记录").foregroundStyle(.secondary)
                    }
                    ForEach(stats.topBooks, id: \.id) { book in
                        LabeledContent(settings.display(book.title), value: Self.minutesText(book.seconds))
                    }
                }
            }
            .navigationTitle("阅读统计")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
    }

    // MARK: 组件

    private func statTile(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title2.weight(.semibold)).monospacedDigit()
                .minimumScaleFactor(0.6).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func chart(_ days: [(date: Date, seconds: Double)]) -> some View {
        Chart {
            ForEach(days, id: \.date) { day in
                BarMark(
                    x: .value("日期", day.date, unit: .day),
                    y: .value("分钟", day.seconds / 60),
                    width: .ratio(0.7)  // 柱间保留间隙
                )
                .foregroundStyle(Color("ChartBar"))
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: 4, topTrailingRadius: 4))
                .opacity(selectedDate == nil || Calendar.current.isDate(day.date, inSameDayAs: selectedDate!) ? 1 : 0.35)
            }
            if let selectedDate, let day = days.first(where: { Calendar.current.isDate($0.date, inSameDayAs: selectedDate) }) {
                RuleMark(x: .value("日期", day.date, unit: .day))
                    .foregroundStyle(.secondary.opacity(0.3))
                    .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        VStack(spacing: 2) {
                            Text(day.date, format: .dateTime.month().day()).font(.caption2).foregroundStyle(.secondary)
                            Text(Self.minutesText(day.seconds)).font(.caption.weight(.semibold))
                        }
                        .padding(6)
                        .background(.background, in: RoundedRectangle(cornerRadius: 8))
                        .shadow(color: .black.opacity(0.12), radius: 4, y: 1)
                    }
            }
        }
        .chartXSelection(value: $selectedDate)
        .chartXAxis {
            AxisMarks(values: .stride(by: .day, count: 7)) { _ in
                AxisValueLabel(format: .dateTime.month(.defaultDigits).day(), centered: true)
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading) { _ in
                AxisGridLine().foregroundStyle(.secondary.opacity(0.2))
                AxisValueLabel()
            }
        }
    }

    static func minutesText(_ seconds: Double) -> String {
        let minutes = Int(seconds / 60)
        if minutes >= 60 { return "\(minutes / 60) 小时 \(minutes % 60) 分" }
        return "\(minutes) 分钟"
    }
}
