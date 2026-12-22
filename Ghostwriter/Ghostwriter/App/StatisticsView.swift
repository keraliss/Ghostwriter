import Charts
import CompletionCore
import SwiftUI

struct StatisticsTab: View {
    @ObservedObject var controller: GhostwriterController
    @State private var days: [String: UsageDay] = [:]
    @State private var span = 30
    @State private var confirmingDelete = false

    private struct Bar: Identifiable {
        let id: Date
        let words: Int
    }

    private var today: UsageDay { days[UsageStore.key(for: Date())] ?? UsageDay() }
    private var total: UsageDay { days.values.reduce(UsageDay(), +) }

    private var bars: [Bar] {
        let calendar = Calendar.current
        let start = calendar.date(byAdding: .day, value: -span + 1, to: calendar.startOfDay(for: Date())) ?? .distantPast
        return days.compactMap { key, day in
            let parts = key.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3, let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])),
                  date >= start else { return nil }
            return Bar(id: date, words: day.words)
        }.sorted { $0.id < $1.id }
    }

    /// At 40 words a minute, a common typing speed.
    private var saved: String {
        let minutes = total.words / 40
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h"
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 0) {
                    figure("Words today", today.words.formatted())
                    figure("Words in total", total.words.formatted())
                    figure("Suggestions accepted", total.completions.formatted())
                    figure("Typing time saved", saved)
                }
            } footer: {
                Text("Time saved assumes 40 words a minute.").font(.callout).foregroundStyle(.secondary)
            }

            Section {
                Picker("Show", selection: $span) {
                    Text("30 days").tag(30)
                    Text("90 days").tag(90)
                    Text("1 year").tag(365)
                }.pickerStyle(.segmented)
                if bars.isEmpty {
                    Text("Nothing accepted in this period yet.").foregroundStyle(.secondary)
                } else {
                    Chart(bars) { BarMark(x: .value("Day", $0.id, unit: .day), y: .value("Words", $0.words)).foregroundStyle(.tint) }
                        .frame(height: 190)
                        .accessibilityLabel("Words accepted per day")
                }
            } header: {
                Text("Words per day")
            }

            Section("Since Ghostwriter opened") {
                let m = controller.metricsSnapshot
                LabeledContent("Suggestions shown", value: "\(m.offersShown)")
                LabeledContent("Typical delay", value: m.medianLatencyMs.map { String(format: "%.0f ms", $0) } ?? "None yet")
                LabeledContent("Failed insertions", value: "\(m.commitFailures)")
            }

            Section {
                HStack {
                    Spacer()
                    Button("Delete Statistics…", role: .destructive) { confirmingDelete = true }
                        .confirmationDialog("Delete all statistics?", isPresented: $confirmingDelete) {
                            Button("Delete", role: .destructive) {
                                Task { try? await controller.usage.removeAll(); controller.clearMetrics(); await load() }
                            }
                        } message: { Text("This cannot be undone.") }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .onAppear { controller.refreshMetrics() }
        .task(id: controller.metricsSnapshot) { await load() }
    }

    private func figure(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value).font(.system(size: 22, weight: .semibold, design: .rounded)).monospacedDigit()
            Text(title).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func load() async {
        days = await controller.usage.all()
    }
}
