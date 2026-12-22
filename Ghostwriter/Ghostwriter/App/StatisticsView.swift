import Charts
import CompletionCore
import SwiftUI

/// The numbers shown on Overview and Statistics.
struct UsageFigures {
    var days: [String: UsageDay] = [:]
    var today: UsageDay { days[UsageStore.key(for: Date())] ?? UsageDay() }
    var total: UsageDay { days.values.reduce(UsageDay(), +) }

    /// At 40 words a minute, a common typing speed.
    var saved: String {
        let minutes = total.words / 40
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h"
    }
}

struct Figure: View {
    let title: String
    let value: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value).font(Theme.serif(26, .medium)).monospacedDigit().foregroundStyle(Theme.ink)
            Text(title).font(.system(size: 12)).foregroundStyle(Theme.soft)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// A fine grid of dots that lights up around the pointer.
private struct DotField: View {
    @State private var pointer: CGPoint?

    private func dots(_ color: Color) -> some View {
        Canvas { context, size in
            var path = Path()
            for x in stride(from: 7.0, to: size.width, by: 11) {
                for y in stride(from: 7.0, to: size.height, by: 11) { path.addEllipse(in: CGRect(x: x, y: y, width: 1.6, height: 1.6)) }
            }
            context.fill(path, with: .color(color))
        }
    }

    var body: some View {
        GeometryReader { area in
            let spot = pointer ?? CGPoint(x: area.size.width * 0.86, y: area.size.height * 0.3)
            ZStack {
                dots(Theme.line)
                dots(Theme.accent).mask {
                    RadialGradient(colors: [.black, .clear], center: UnitPoint(x: spot.x / max(area.size.width, 1), y: spot.y / max(area.size.height, 1)),
                                   startRadius: 0, endRadius: 170)
                }
            }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            if case .active(let point) = phase { pointer = point } else { withAnimation(.easeOut(duration: 0.5)) { pointer = nil } }
        }
        .accessibilityHidden(true)
    }
}

struct StatisticsTab: View {
    @ObservedObject var controller: GhostwriterController
    @State private var figures = UsageFigures()
    @State private var span = 30
    @State private var picked: Date?
    @State private var confirmingDelete = false

    private struct Bar: Identifiable {
        let id: Date
        let words: Int
    }

    private var start: Date {
        let calendar = Calendar.current
        return calendar.date(byAdding: .day, value: -span + 1, to: calendar.startOfDay(for: Date())) ?? .distantPast
    }

    private var bars: [Bar] {
        let calendar = Calendar.current
        return figures.days.compactMap { key, day in
            let parts = key.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3, let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])),
                  date >= start else { return nil }
            return Bar(id: date, words: day.words)
        }.sorted { $0.id < $1.id }
    }

    private var pickedBar: Bar? { picked.flatMap { date in bars.first { Calendar.current.isDate($0.id, inSameDayAs: date) } } }

    var body: some View {
        Page(title: "Statistics", subtitle: "Only counts are kept, never your text.") {
            hero
            chart
            session
            HStack {
                Note("Time saved assumes 40 words a minute.")
                Spacer()
                Button("Delete Statistics…") { confirmingDelete = true }.buttonStyle(.danger)
                    .confirmationDialog("Delete all statistics?", isPresented: $confirmingDelete) {
                        Button("Delete", role: .destructive) {
                            Task { try? await controller.usage.removeAll(); controller.clearMetrics(); await load() }
                        }
                    } message: { Text("This cannot be undone.") }
            }
        }
        .onAppear { controller.refreshMetrics() }
        .task(id: controller.metricsSnapshot) { await load() }
    }

    private var hero: some View {
        VStack(alignment: .leading, spacing: 26) {
            VStack(alignment: .leading, spacing: 2) {
                Text(figures.total.words.formatted()).font(Theme.serif(68, .medium)).monospacedDigit().foregroundStyle(Theme.ink)
                Text(figures.total.words == 1 ? "word you did not have to type" : "words you did not have to type")
                    .font(Theme.serif(18)).foregroundStyle(Theme.soft)
            }.accessibilityElement(children: .combine)
            HStack(spacing: 12) {
                Figure(title: "Words today", value: figures.today.words.formatted())
                Figure(title: "Suggestions accepted", value: figures.total.completions.formatted())
                Figure(title: "Typing time saved", value: figures.saved)
            }
        }
        .allowsHitTesting(false)
        .padding(26)
        .background { DotField() }
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .surface(18)
    }

    private var chart: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Words per day").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.ink)
                if let pickedBar {
                    Text("\(pickedBar.id.formatted(.dateTime.day().month())): \(pickedBar.words.formatted())")
                        .font(.system(size: 12)).monospacedDigit().foregroundStyle(Theme.soft)
                }
                Spacer()
                Picker("Period", selection: $span) {
                    Text("30 days").tag(30)
                    Text("90 days").tag(90)
                    Text("1 year").tag(365)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            if bars.isEmpty {
                Text("Nothing accepted in this period yet.").font(.system(size: 13)).foregroundStyle(Theme.soft)
                    .frame(maxWidth: .infinity, minHeight: 170)
            } else {
                Chart(bars) { bar in
                    BarMark(x: .value("Day", bar.id, unit: .day), y: .value("Words", bar.words))
                        .foregroundStyle(pickedBar == nil || pickedBar?.id == bar.id ? Theme.accent : Theme.accent.opacity(0.35))
                        .cornerRadius(3)
                }
                .chartXScale(domain: start...(Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: Date())) ?? Date()))
                .chartXSelection(value: $picked)
                .chartXAxis { AxisMarks(values: .automatic(desiredCount: 5)) { AxisValueLabel().foregroundStyle(Theme.soft) } }
                .chartYAxis {
                    AxisMarks(values: .automatic(desiredCount: 3)) {
                        AxisGridLine().foregroundStyle(Theme.line)
                        AxisValueLabel().foregroundStyle(Theme.soft)
                    }
                }
                .frame(height: 180)
                .accessibilityLabel("Words accepted per day")
            }
        }.padding(20).surface()
    }

    private var session: some View {
        let m = controller.metricsSnapshot
        return Panel(title: "Since Ghostwriter opened") {
            HStack(spacing: 12) {
                Figure(title: "Suggestions shown", value: "\(m.offersShown)")
                Figure(title: "Typical delay", value: m.medianLatencyMs.map { String(format: "%.0f ms", $0) } ?? "–")
                Figure(title: "Failed insertions", value: "\(m.commitFailures)")
            }.padding(20)
        }
    }

    private func load() async { figures = UsageFigures(days: await controller.usage.all()) }
}
