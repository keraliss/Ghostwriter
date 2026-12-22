import Foundation

public struct SessionMetricsSnapshot: Sendable, Equatable, Codable {
    public var offersShown: Int = 0
    public var wordAccepts: Int = 0
    public var fullAccepts: Int = 0
    public var dismissals: Int = 0
    public var bypasses: Int = 0
    public var timeouts: Int = 0
    public var immediateUndos: Int = 0
    public var commitFailures: Int = 0
    public var suppressedSecrets: Int = 0
    public var warmLatenciesMs: [Double] = []

    public init() {}

    public var medianLatencyMs: Double? {
        Self.percentile(warmLatenciesMs, p: 50)
    }

    public var p95LatencyMs: Double? {
        Self.percentile(warmLatenciesMs, p: 95)
    }

    /// Nearest-rank percentile (p in 0...100).
    public static func percentile(_ values: [Double], p: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let rank = Int(ceil((p / 100.0) * Double(sorted.count)))
        let index = max(0, min(sorted.count - 1, rank - 1))
        return sorted[index]
    }
}

/// Aggregate-only, resettable metrics recorder. Never stores document or completion text.
public actor MetricsRecorder {
    private var snapshot = SessionMetricsSnapshot()
    private let maxLatencySamples: Int

    public init(maxLatencySamples: Int = 5000) {
        self.maxLatencySamples = maxLatencySamples
    }

    public func recordOffer(warmLatencyMs: Double?) {
        snapshot.offersShown += 1
        if let ms = warmLatencyMs, ms >= 0 {
            snapshot.warmLatenciesMs.append(ms)
            if snapshot.warmLatenciesMs.count > maxLatencySamples {
                snapshot.warmLatenciesMs.removeFirst(snapshot.warmLatenciesMs.count - maxLatencySamples)
            }
        }
    }

    public func recordAccept(action: Action) {
        switch action {
        case .word: snapshot.wordAccepts += 1
        case .all: snapshot.fullAccepts += 1
        case .dismiss: snapshot.dismissals += 1
        case .bypass: snapshot.bypasses += 1
        }
    }

    public func recordTimeout() { snapshot.timeouts += 1 }
    public func recordImmediateUndo() { snapshot.immediateUndos += 1 }
    public func recordCommitFailure() { snapshot.commitFailures += 1 }
    public func recordSuppressedSecret() { snapshot.suppressedSecrets += 1 }

    public func currentSnapshot() -> SessionMetricsSnapshot {
        snapshot
    }

    public func reset() {
        snapshot = SessionMetricsSnapshot()
    }
}
