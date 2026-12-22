import Foundation

public protocol CompletionProvider: Sendable {
    func stream(prefix: String, ticket: Ticket) -> AsyncThrowingStream<CandidateFrame, Error>
    func cancel(ticket: Ticket) async
    func reset() async
}

public extension CompletionProvider {
    func reset() async {}
}

public enum ProviderError: Error, Sendable, Equatable {
    case unavailable
    case cancelled
    case invalidRequest
    case runtimeFailure(String)
}

/// Deterministic fake provider for M0 prototyping and unit tests.
/// By default returns "d the draft tomorrow." for an exact "I will sen" suffix.
public actor FixedFakeProvider: CompletionProvider {
    public struct Rule: Sendable, Equatable {
        public let suffix: String
        public let frames: [String]
        public let confidence: Double
        public let delayNanoseconds: UInt64

        public init(
            suffix: String,
            frames: [String],
            confidence: Double = 0.92,
            delayNanoseconds: UInt64 = 0
        ) {
            self.suffix = suffix
            self.frames = frames
            self.confidence = confidence
            self.delayNanoseconds = delayNanoseconds
        }
    }

    private var rules: [Rule]
    private var cancelledTickets: Set<Ticket> = []
    private var startedTickets: [Ticket] = []
    private var staleFrameToInject: (ticket: Ticket, text: String)?

    public init(rules: [Rule]? = nil) {
        self.rules = rules ?? [
            Rule(suffix: "I will sen", frames: ["d", "d the", "d the draft tomorrow."]),
            Rule(suffix: "Please let me know if you", frames: [" need", " need anything else."]),
            Rule(suffix: "I will", frames: [" send, then"])
        ]
    }

    public func setRules(_ newRules: [Rule]) {
        self.rules = newRules
    }

    public func injectStaleFrame(ticket: Ticket, text: String) {
        self.staleFrameToInject = (ticket, text)
    }

    public func getCancelledTickets() -> Set<Ticket> {
        cancelledTickets
    }

    public func getStartedTickets() -> [Ticket] {
        startedTickets
    }

    public nonisolated func stream(prefix: String, ticket: Ticket) -> AsyncThrowingStream<CandidateFrame, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await self.recordStart(ticket: ticket)
                let matched = await self.matchRule(for: prefix)
                let stale = await self.takeStaleFrame()

                if let stale {
                    continuation.yield(
                        CandidateFrame(
                            ticket: stale.ticket,
                            sequence: 0,
                            text: stale.text,
                            firstWordConfidence: 0.95,
                            isFinal: true
                        )
                    )
                }

                guard let rule = matched else {
                    continuation.finish()
                    return
                }

                for (idx, text) in rule.frames.enumerated() {
                    if rule.delayNanoseconds > 0 {
                        try? await Task.sleep(nanoseconds: rule.delayNanoseconds)
                    }
                    let cancelled = await self.isCancelled(ticket: ticket)
                    if Task.isCancelled || cancelled {
                        continuation.finish()
                        return
                    }
                    let isFinal = (idx == rule.frames.count - 1)
                    continuation.yield(
                        CandidateFrame(
                            ticket: ticket,
                            sequence: idx + 1,
                            text: text,
                            firstWordConfidence: rule.confidence,
                            isFinal: isFinal
                        )
                    )
                }
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
        }
    }

    public func cancel(ticket: Ticket) async {
        cancelledTickets.insert(ticket)
    }

    public func reset() async {
        cancelledTickets.removeAll()
        startedTickets.removeAll()
        staleFrameToInject = nil
    }

    private func recordStart(ticket: Ticket) {
        startedTickets.append(ticket)
    }

    private func isCancelled(ticket: Ticket) -> Bool {
        cancelledTickets.contains(ticket)
    }

    private func matchRule(for prefix: String) -> Rule? {
        // Match longest suffix first so "I will sen" beats "I will".
        rules
            .filter { prefix.hasSuffix($0.suffix) }
            .max(by: { $0.suffix.count < $1.suffix.count })
    }

    private func takeStaleFrame() -> (ticket: Ticket, text: String)? {
        let value = staleFrameToInject
        staleFrameToInject = nil
        return value
    }
}
