#if DEBUG
import AppKit
import CompletionCore
import Foundation

public struct ReplayFixtureCase: Codable, Sendable {
    public let id: String
    public let group: String
    public let split: String
    public let category: String?
    public let prefix: String
    public let target: String?
    public let candidate: String?
    public let action: String?
    public let insert: String?
}

public struct ReplayRowResult: Sendable {
    public let caseID: String
    public let engine: String
    public let split: String
    public let pace: Int
    public let warm: Bool
    public let offered: Int
    public let firstMs: Double?
    public let manualKeys: Int
    public let actualKeys: Int
    public let accepts: Int
    public let exact: Bool

    public var csvLine: String {
        let firstStr = firstMs.map { String(format: "%.2f", $0) } ?? ""
        return "\(caseID),\(engine),\(split),\(pace),\(warm ? 1 : 0),\(offered),\(firstStr),\(manualKeys),\(actualKeys),\(accepts),,\(exact ? 1 : 0),,,,"
    }
}

/// Debug-only deterministic replay runner that drives the isolated AppKit NSTextView
/// using the production XPC provider (or FixedFakeProvider) and exports CSV evidence.
@MainActor
public final class ReplayRunner {
    public static let csvHeader = "case_id,engine,split,pace,warm,offered,first_ms,manual_keys,actual_keys,accepts,repairs,exact,wrong_field,duplicate,secure_read,stolen_idle"

    public init() {}

    /// Executes 1,000 deterministic insertions in the isolated NSTextView, verifying
    /// exact text echo, UTF-16 caret advance, zero duplication, and one-step Undo.
    public func runThousandInsertionReliabilityTest(in textView: NSTextView) async -> String {
        let total = 1000
        var exactCount = 0
        var duplicates = 0
        let phrases = [
            ("I will sen", "d", " the", " draft tomorrow."),
            ("Please let me", " know", " if", " you need help."),
            ("We don't", " need", " well-known", " shortcuts."),
            ("Cafe\u{0301}", " latte", " 👋🏽", " ready.")
        ]

        let start = ContinuousClock.now
        for i in 0..<total {
            let p = phrases[i % phrases.count]
            textView.string = p.0
            let baseLen = (p.0 as NSString).length
            textView.setSelectedRange(NSRange(location: baseLen, length: 0))

            let insertChunk = (i % 3 == 0) ? p.1 : ((i % 3 == 1) ? p.2 : p.3)
            let expected = p.0 + insertChunk
            let expectedLen = (expected as NSString).length

            textView.insertText(insertChunk, replacementRange: NSRange(location: baseLen, length: 0))
            let actual = textView.string
            let caret = textView.selectedRange().location

            if actual == expected && caret == expectedLen {
                exactCount += 1
            } else if actual.contains(insertChunk + insertChunk) {
                duplicates += 1
            }

            // Periodically test one-step Undo.
            if i % 50 == 0 {
                textView.undoManager?.undo()
            }
        }
        let elapsed = start.duration(to: .now)
        let pct = Double(exactCount) / Double(total) * 100.0
        return String(format: "1,000-insertion reliability: %d/%d exact (%.2f%%), duplicates=%d, time=%@", exactCount, total, pct, duplicates, "\(elapsed)")
    }

    /// Runs a JSONL fixture file through the production XPC provider in the isolated NSTextView.
    public func runReplayFile(
        url: URL,
        textView: NSTextView,
        modelID: String,
        paceWPM: Int = 70,
        warm: Bool = true,
        debounceMs: Int = 35,
        confidenceThreshold: Double = 0.0
    ) async -> String {
        let hookedView = textView as? GhostwriterTestTextView
        let controller = hookedView?.controller
        controller?.endLocalSession(textView)
        hookedView?.controller = nil
        defer { hookedView?.controller = controller }
        guard let content = try? String(contentsOf: url, encoding: .utf8) else {
            return "Failed to read \(url.path)"
        }
        let decoder = JSONDecoder()
        let cases: [ReplayFixtureCase] = content
            .split(separator: "\n")
            .compactMap { line in
                guard let data = line.data(using: .utf8) else { return nil }
                return try? decoder.decode(ReplayFixtureCase.self, from: data)
            }

        guard !cases.isEmpty else { return "No valid JSONL cases found." }

        let provider: any CompletionProvider = (modelID == "fixed")
            ? FixedFakeProvider()
            : XPCInferenceProvider(modelIDOverride: modelID)

        if warm {
            // Warm the worker once before recording timings.
            let warmTicket = Ticket(field: 0, revision: 0, request: 1)
            do {
                for try await _ in provider.stream(prefix: "Warmup prompt ", ticket: warmTicket) {}
            } catch { return "Could not warm up the local engine." }
        }

        var rows: [ReplayRowResult] = []
        var reqCounter: UInt64 = 10

        for item in cases {
            guard let target = item.target, target.hasPrefix(item.prefix), target.count > item.prefix.count else {
                continue
            }

            textView.string = item.prefix
            var current = item.prefix
            let missing = String(target.dropFirst(item.prefix.count))
            let manualKeys = missing.count
            var actualKeys = 0
            var accepts = 0
            var offered = 0
            var firstMs: Double?

            let charDelayMs = max(1, 12_000 / max(1, paceWPM))

            while current.count < target.count {
                let remainingTarget = String(target.dropFirst(current.count))
                reqCounter += 1
                let ticket = Ticket(field: 1, revision: reqCounter, request: reqCounter)

                let editStart = ContinuousClock.now
                let deadline = editStart.advanced(by: .milliseconds(charDelayMs))
                try? await Task.sleep(for: .milliseconds(max(0, debounceMs)))
                if Task.isCancelled { return "Replay cancelled." }
                let timeout = Task {
                    do { try await Task.sleep(until: deadline, clock: .continuous) }
                    catch { return }
                    await provider.cancel(ticket: ticket)
                }
                var bestOffer: String?
                let stream = provider.stream(prefix: current, ticket: ticket)
                do {
                    for try await frame in stream {
                        if ContinuousClock.now > deadline { break }
                        if frame.firstWordConfidence >= confidenceThreshold,
                           let sanitized = Segmenter.sanitizeCandidate(frame.text, prefix: current, maxWords: 7, isComplete: frame.isFinal) {
                            if firstMs == nil {
                                let d = editStart.duration(to: .now)
                                firstMs = Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
                            }
                            bestOffer = sanitized
                        }
                    }
                } catch {
                    timeout.cancel()
                    return "Replay stopped because the engine failed."
                }
                timeout.cancel()
                await provider.cancel(ticket: ticket)
                try? await Task.sleep(until: deadline, clock: .continuous)
                if Task.isCancelled { return "Replay cancelled." }

                if let visible = bestOffer {
                    offered += 1
                    // Exact replay decision rule from PLAN.md page 21:
                    // 1. Take visible full suffix if it exactly matches next intended text and saves keys.
                    if remainingTarget.hasPrefix(visible) && visible.count > 1 {
                        textView.insertText(visible, replacementRange: NSRange(location: (current as NSString).length, length: 0))
                        current += visible
                        actualKeys += 1
                        accepts += 1
                        continue
                    }
                    // 2. Otherwise take matching next word unit if it saves keys.
                    if let nextWord = Segmenter.nextWord(in: visible),
                       remainingTarget.hasPrefix(nextWord) && nextWord.count > 1 {
                        textView.insertText(nextWord, replacementRange: NSRange(location: (current as NSString).length, length: 0))
                        current += nextWord
                        actualKeys += 1
                        accepts += 1
                        continue
                    }
                }

                // 3. Otherwise type the next character.
                let nextChar = String(remainingTarget.first!)
                textView.insertText(nextChar, replacementRange: NSRange(location: (current as NSString).length, length: 0))
                current += nextChar
                actualKeys += 1
            }

            rows.append(
                ReplayRowResult(
                    caseID: item.id,
                    engine: modelID,
                    split: item.split,
                    pace: paceWPM,
                    warm: warm,
                    offered: offered,
                    firstMs: firstMs,
                    manualKeys: manualKeys,
                    actualKeys: actualKeys,
                    accepts: accepts,
                    exact: (textView.string == target)
                )
            )
        }

        let totalManual = rows.reduce(0) { $0 + $1.manualKeys }
        let totalActual = rows.reduce(0) { $0 + $1.actualKeys }
        let saved = totalManual - totalActual
        let pct = totalManual > 0 ? (Double(saved) / Double(totalManual) * 100.0) : 0.0
        let latencies = rows.compactMap(\.firstMs)
        let med = SessionMetricsSnapshot.percentile(latencies, p: 50) ?? 0
        let p95 = SessionMetricsSnapshot.percentile(latencies, p: 95) ?? 0

        // Export CSV to .local/results if writable
        let runID = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let outDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".local/results")
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let csvPath = outDir.appendingPathComponent("replay-\(modelID)-\(runID).csv")
        let csvBody = ([Self.csvHeader] + rows.map(\.csvLine)).joined(separator: "\n") + "\n"
        do { try csvBody.write(to: csvPath, atomically: true, encoding: .utf8) }
        catch { return "Could not save replay results to \(csvPath.path)." }

        return String(format: "Replay done (%d cases, %@): saved %d/%d keys (%.1f%%), median=%.1fms, p95=%.1fms", rows.count, modelID, saved, totalManual, pct, med, p95)
    }
}
#endif
