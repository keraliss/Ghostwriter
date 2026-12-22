import Foundation

// Exercises the same model, reducer, segmenter and reservations as Release.
// The host is a string. This does not measure AX, XPC, UI rendering, or user decisions.
private struct Sample: Decodable {
    let id, split, prefix, target: String
}

@main
struct Replay {
    static func main() throws {
        let args = CommandLine.arguments
        let url = URL(fileURLWithPath: args[1])
        let lock = try JSONDecoder().decode(GWModelLock.self, from: Data(contentsOf: URL(fileURLWithPath: "Config/model.json")))
        guard try GWModelLock.computeSHA256(of: url) == lock.sha256 else { throw CocoaError(.fileReadCorruptFile) }
        let engine = GWEngine()
        try engine.loadModel(atPath: url.path)
        defer { engine.unloadModel() }
        let lines = try String(contentsOfFile: "Fixtures/eval_120.jsonl", encoding: .utf8).split(separator: "\n")
        let cases = try lines.map { try JSONDecoder().decode(Sample.self, from: Data($0.utf8)) }.filter { $0.split == "heldout" }
        precondition(cases.count == 40)
        let pace = Int(args[2])!
        precondition((10...200).contains(pace))
        let interval = UInt64(12_000_000_000 / pace)
        var csv = "case_id,pace_wpm,manual_keys,actual_keys,accepts,offers,exact\n"
        var events = "case_id,step,first_offer_ms\n"
        var manual = 0, assisted = 0, accepted = 0
        var request: Int64 = 0
        let now = { DispatchTime.now().uptimeNanoseconds }
        for sample in cases {
            engine.resetContext()
            let config = CompletionConfig(debounceMs: 35, maxWords: 7, confidenceThreshold: 0)
            var sm = CompletionStateMachine(config: config, initiallyEnabled: true)
            var draft = sample.prefix
            precondition(sample.target.hasPrefix(draft))
            let baseline = sample.target.count - draft.count
            var steps = 0, accepts = 0, offers = 0
            var edited = true
            while draft != sample.target {
                let start = now()
                let deadline = start + interval
                var first: UInt64?
                if edited {
                    let snap = FieldSnapshot(field: 1, revision: UInt64(steps+1), prefix: draft,
                                             caretUTF16: draft.utf16.count, textLengthUTF16: draft.utf16.count)
                    let effects = sm.handleEdit(snapshot: snap, nowNanoseconds: start)
                    for effect in effects {
                        guard case .scheduleDebounce(let ticket, let delay, _) = effect else { continue }
                        Thread.sleep(forTimeInterval: Double(delay) / 1000)
                        let work = sm.debounceFired(ticket: ticket, freshSnapshot: snap)
                        guard case .startInference(_, let prefix, _) = work.first else { continue }
                        request += 1
                        let result = engine.generate(forPrefix: prefix, requestID: request, maxTokens: 24,
                            maxWords: 7, timeoutMs: max(1, Int(interval / 1_000_000) - delay)) { seq, suffix, conf, final in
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
                let ready = now()
                if ready < deadline { Thread.sleep(forTimeInterval: Double(deadline - ready) / 1e9) }
                steps += 1
                let latency = first.map { String(format: "%.2f", Double($0-start)/1e6) } ?? ""
                events += "\(sample.id),\(steps),\(latency)\n"
                let remaining = sample.target.dropFirst(draft.count)
                edited = true
                if let offer = sm.currentOffer {
                    offers += 1
                    for action in [Action.all, .word] {
                        let chunk = action == .all ? offer.visible : (Segmenter.nextWord(in: offer.visible) ?? "")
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
            csv += "\(sample.id),\(pace),\(baseline),\(steps),\(accepts),\(offers),1\n"
            manual += baseline
            assisted += steps
            accepted += accepts
        }
        try csv.write(toFile: args[3] + ".csv", atomically: true, encoding: .utf8)
        try events.write(toFile: args[3] + "-steps.csv", atomically: true, encoding: .utf8)
        print("Held-out cases \(cases.count), pace \(pace) WPM, reference keys \(manual), assisted \(assisted), accepts \(accepted)")
    }
}
