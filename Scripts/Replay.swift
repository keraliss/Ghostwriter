import Foundation

// Exercises the same model, reducer, segmenter and reservations as Release.
// The host is a string. This does not measure AX, XPC, UI rendering, or user decisions.
//
// A simulated typist walks each target one character at a time. When the visible
// suggestion (or its next word) matches what is left and saves a key, it accepts.
// Otherwise it types the next character. Keys saved is the share of the
// reference keystrokes it did not have to press.

private struct Sample: Decodable {
    let id, prefix, target: String
    let split, category, context: String?
}

private struct Options {
    var model = ""
    var cases: [String] = []
    var split: String? = "heldout"
    var exclude: Set<String> = ["bengali_mixed"]
    var pace = 0
    var out = ".local/results/replay"
    var lock: String?

    static let usage = """
    Usage: replay --model PATH [--cases FILE]... [--split NAME|all] [--exclude CAT,CAT|none]
                  [--pace WPM|0] [--out PREFIX] [--lock CONFIG.json]
      --cases    JSONL with id, prefix, target and optional split, category, context.
                 Repeatable. Defaults to the English fixtures in Fixtures/.
      --split    Keep only this split. Default heldout. "all" keeps every case.
      --exclude  Categories to skip. Default bengali_mixed.
      --pace     Typing speed in words per minute. 0 (default) waits for every answer
                 and skips the debounce sleep, so runs are quick and repeatable.
      --lock     Refuse to run unless the model matches this lock file.
    """

    static func parse(_ args: [String]) -> Options {
        var o = Options()
        var i = 1
        func value() -> String {
            i += 1
            guard i < args.count else { fail("Missing value for \(args[i - 1])") }
            return args[i]
        }
        while i < args.count {
            switch args[i] {
            case "--model": o.model = value()
            case "--cases": o.cases.append(value())
            case "--split": let v = value(); o.split = v == "all" ? nil : v
            case "--exclude": let v = value(); o.exclude = v == "none" ? [] : Set(v.split(separator: ",").map(String.init))
            case "--pace": o.pace = Int(value()) ?? -1
            case "--out": o.out = value()
            case "--lock": o.lock = value()
            case "-h", "--help": print(usage); exit(0)
            default: fail("Unknown argument \(args[i])")
            }
            i += 1
        }
        if o.model.isEmpty { fail("--model is required") }
        if o.pace != 0 && !(10...200).contains(o.pace) { fail("--pace must be 0 or 10...200") }
        if o.cases.isEmpty {
            o.cases = ["eval_120", "chat_36", "context_20", "reply_46"].map { "Fixtures/\($0).jsonl" }
        }
        return o
    }

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("\(message)\n\n\(usage)\n".utf8))
        exit(2)
    }
}

private struct Outcome {
    let id, category: String
    let manual, actual, accepts, offers: Int
}

/// Deterministic, so the same results always give the same interval.
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private func savedShare(_ rows: [Outcome]) -> Double {
    let manual = rows.reduce(0) { $0 + $1.manual }
    let actual = rows.reduce(0) { $0 + $1.actual }
    return manual == 0 ? 0 : Double(manual - actual) / Double(manual)
}

/// 95% bootstrap interval over cases, as percentages.
private func bootstrapInterval(_ rows: [Outcome]) -> (Double, Double) {
    guard rows.count > 1 else { return (savedShare(rows) * 100, savedShare(rows) * 100) }
    var rng = SplitMix64(state: 42)
    var shares: [Double] = []
    for _ in 0..<2000 {
        shares.append(savedShare((0..<rows.count).map { _ in rows[Int.random(in: 0..<rows.count, using: &rng)] }))
    }
    shares.sort()
    return (shares[50] * 100, shares[1949] * 100)
}

private func percentile(_ values: [Double], _ p: Double) -> Double? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    return sorted[min(sorted.count - 1, max(0, Int((p * Double(sorted.count)).rounded(.up)) - 1))]
}

@main
struct Replay {
    static func main() async throws {
        let o = Options.parse(CommandLine.arguments)
        // What a new user's model reads before the draft: the opening and starters, no examples.
        let base = await WritingStore().background(about: "", app: "replay", draft: "")
        try run(o, base: base)
    }

    fileprivate static func run(_ o: Options, base: String) throws {
        let url = URL(fileURLWithPath: o.model)
        let digest = try GWModelLock.computeSHA256(of: url)
        if let lockPath = o.lock {
            let lock = try JSONDecoder().decode(GWModelLock.self, from: Data(contentsOf: URL(fileURLWithPath: lockPath)))
            guard digest == lock.sha256 else { Options.fail("Model does not match \(lockPath)") }
        }

        var cases: [Sample] = []
        for path in o.cases {
            let lines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n")
            cases += try lines.map { try JSONDecoder().decode(Sample.self, from: Data($0.utf8)) }
        }
        cases = cases.filter { s in
            (o.split == nil || s.split == o.split) && !o.exclude.contains(s.category ?? "uncategorised")
        }
        guard !cases.isEmpty else { Options.fail("No cases left after filtering") }
        for s in cases where !s.target.hasPrefix(s.prefix) { Options.fail("Case \(s.id): target does not start with prefix") }

        let engine = GWEngine()
        try engine.loadModel(atPath: url.path)
        defer { engine.unloadModel() }

        let paced = o.pace > 0
        let interval = paced ? UInt64(12_000_000_000 / o.pace) : 0
        var csv = "case_id,category,pace_wpm,manual_keys,actual_keys,accepts,offers\n"
        var events = "case_id,step,first_offer_ms\n"
        var outcomes: [Outcome] = []
        var latencies: [Double] = []
        var request: Int64 = 0
        let now = { DispatchTime.now().uptimeNanoseconds }
        let started = now()

        for sample in cases {
            let screen = sample.context.map { Surroundings.clean([$0], limit: 900) } ?? ""
            engine.background = Surroundings.background(base, clipboard: "", screen: screen)
            engine.resetContext()
            let config = CompletionConfig(debounceMs: 35, maxWords: 7, confidenceThreshold: 0)
            var sm = CompletionStateMachine(config: config, initiallyEnabled: true)
            var draft = sample.prefix
            let baseline = sample.target.count - draft.count
            var steps = 0, accepts = 0, offers = 0
            var edited = true
            while draft != sample.target {
                let start = now()
                let deadline = paced ? start + interval : UInt64.max
                var first: UInt64?
                if edited {
                    let snap = FieldSnapshot(field: 1, revision: UInt64(steps + 1), prefix: draft,
                                             caretUTF16: draft.utf16.count, textLengthUTF16: draft.utf16.count)
                    let effects = sm.handleEdit(snapshot: snap, nowNanoseconds: start)
                    for effect in effects {
                        guard case .scheduleDebounce(let ticket, let delay, _) = effect else { continue }
                        if paced { Thread.sleep(forTimeInterval: Double(delay) / 1000) }
                        let work = sm.debounceFired(ticket: ticket, freshSnapshot: snap)
                        guard case .startInference(_, let prefix, _) = work.first else { continue }
                        request += 1
                        let timeout = paced ? max(1, Int(interval / 1_000_000) - delay) : 500
                        let result = engine.generate(forPrefix: prefix, requestID: request, maxTokens: 24,
                            maxWords: 7, timeoutMs: timeout) { seq, suffix, conf, final in
                            let timestamp = now()
                            guard timestamp <= deadline else { return }
                            let frame = CandidateFrame(ticket: ticket, sequence: seq, text: suffix,
                                                       firstWordConfidence: conf, isFinal: final)
                            _ = sm.handleCandidate(frame, nowNanoseconds: timestamp)
                            if sm.currentOffer != nil && first == nil { first = now() }
                        }
                        precondition(result.rawValue == 0)
                    }
                }
                if sm.currentOffer != nil && first == nil { first = now() }
                if paced {
                    let ready = now()
                    if ready < deadline { Thread.sleep(forTimeInterval: Double(deadline - ready) / 1e9) }
                }
                steps += 1
                let latency = first.map { Double($0 - start) / 1e6 }
                if let latency { latencies.append(latency) }
                events += "\(sample.id),\(steps),\(latency.map { String(format: "%.2f", $0) } ?? "")\n"
                let remaining = sample.target.dropFirst(draft.count)
                edited = true
                // Spelling corrections rewrite earlier text, which this typist never needs.
                if let offer = sm.currentOffer, offer.replaced.isEmpty {
                    offers += 1
                    for action in [Action.all, .word] {
                        // Same text the reducer reserves: the word action keeps attached punctuation.
                        let chunk = action == .all ? offer.visible : (Segmenter.splitFirstWord(in: offer.visible)?.word ?? "")
                        guard chunk.count > 1 && remaining.hasPrefix(chunk) else { continue }
                        _ = sm.handleAction(action, frame: offer.frame, nowNanoseconds: now())
                        guard case .committing(let reservation) = sm.phase else { break }
                        precondition(reservation.textToInsert == chunk)
                        draft += chunk
                        _ = sm.commitVerified(reservation: reservation, newPrefix: draft, nowNanoseconds: now())
                        edited = false
                        accepts += 1
                        break
                    }
                }
                if edited {
                    _ = sm.keyDownDisarm()
                    draft.append(remaining.first!)
                }
                precondition(steps <= baseline && sample.target.hasPrefix(draft))
            }
            precondition(accepts > 0 || steps == baseline)
            let category = sample.category ?? "uncategorised"
            outcomes.append(Outcome(id: sample.id, category: category, manual: baseline, actual: steps,
                                    accepts: accepts, offers: offers))
            csv += "\(sample.id),\(category),\(o.pace),\(baseline),\(steps),\(accepts),\(offers)\n"
        }

        let seconds = Double(now() - started) / 1e9
        var summary = """
        Model \(url.lastPathComponent), sha256 \(digest.prefix(12)), \(paced ? "\(o.pace) WPM" : "unpaced"), \
        \(cases.count) cases, \(String(format: "%.0f", seconds)) s

        | Category | Cases | Keys | Saved | 95% interval | Accepts |
        | --- | ---: | ---: | ---: | ---: | ---: |

        """
        let groups = Dictionary(grouping: outcomes, by: \.category).sorted { $0.key < $1.key }
        for (name, rows) in groups + [("all", outcomes)] {
            let (low, high) = bootstrapInterval(rows)
            let label = name == "all" ? "**All**" : name
            summary += "| \(label) | \(rows.count) | \(rows.reduce(0) { $0 + $1.manual }) | "
                + String(format: "%.1f%% | %.1f–%.1f%% | ", savedShare(rows) * 100, low, high)
                + "\(rows.reduce(0) { $0 + $1.accepts }) |\n"
        }
        if let median = percentile(latencies, 0.5), let p95 = percentile(latencies, 0.95) {
            summary += String(format: "\nTime to suggestion: median %.1f ms, p95 %.1f ms\n", median, p95)
        }
        try csv.write(toFile: o.out + ".csv", atomically: true, encoding: .utf8)
        try events.write(toFile: o.out + "-steps.csv", atomically: true, encoding: .utf8)
        try summary.write(toFile: o.out + "-summary.md", atomically: true, encoding: .utf8)
        print(summary)
    }
}
