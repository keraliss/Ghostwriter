import Foundation

/// Clock abstraction for deterministic unit tests and production timing.
public protocol MonotonicClock: Sendable {
    var nowNanoseconds: UInt64 { get }
    func sleep(nanoseconds: UInt64) async throws
}

public struct SystemMonotonicClock: MonotonicClock {
    public init() {}

    public var nowNanoseconds: UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }

    public func sleep(nanoseconds: UInt64) async throws {
        try await Task.sleep(nanoseconds: nanoseconds)
    }
}

/// Pure, synchronous state representation of the completion lifecycle.
public enum EnginePhase: Sendable, Equatable {
    case disabled
    case paused
    case idle
    case debouncing(ticket: Ticket, prefix: String)
    case predicting(ticket: Ticket, prefix: String)
    case visible(offer: Offer, prefix: String)
    case committing(reservation: CommitReservation)
    case cooldown(field: UInt64, untilNanoseconds: UInt64)
}

/// Side effects emitted by the pure state machine (`Reducer`).
public enum ReducerEffect: Sendable, Equatable {
    case hideOverlay
    case disarmTap
    case showOverlay(Offer)
    case armTap(Offer)
    case scheduleDebounce(ticket: Ticket, delayMs: Int, snapshot: FieldSnapshot)
    case startInference(ticket: Ticket, prefix: String, appBundleID: String)
    case cancelInference(ticket: Ticket)
    case executeCommit(CommitReservation)
    case purgeWorker
}

/// Pure deterministic state machine for Ghostwriter completions.
/// Every focus change advances `field`, every edit advances `revision`,
/// every inference request advances `request`, and every painted preview advances `frame`.
public struct CompletionStateMachine: Sendable {
    public private(set) var phase: EnginePhase = .paused
    public private(set) var currentField: UInt64 = 0
    public private(set) var currentRevision: UInt64 = 0
    public private(set) var currentRequest: UInt64 = 0
    public private(set) var currentFrame: UInt64 = 0
    public private(set) var activeTicket: Ticket?
    public private(set) var config: CompletionConfig
    private var lastOfferTimestampNs: UInt64 = 0

    public init(config: CompletionConfig = CompletionConfig(), initiallyEnabled: Bool = false) {
        self.config = config
        self.phase = initiallyEnabled ? .idle : .paused
    }

    public var currentOffer: Offer? {
        if case .visible(let offer, _) = phase {
            return offer
        }
        return nil
    }

    public mutating func updateConfig(_ newConfig: CompletionConfig) {
        self.config = newConfig
    }

    // MARK: - Lifecycle events

    public mutating func setPaused(_ paused: Bool) -> [ReducerEffect] {
        if paused {
            return transitionToInactive(.paused)
        } else {
            guard phase == .paused else { return [] }
            phase = .idle
            return []
        }
    }

    public mutating func setDisabled(_ disabled: Bool) -> [ReducerEffect] {
        if disabled {
            return transitionToInactive(.disabled)
        } else {
            guard phase == .disabled else { return [] }
            phase = .idle
            return []
        }
    }

    public mutating func invalidate(reason: InvalidationReason) -> [ReducerEffect] {
        var effects: [ReducerEffect] = [.disarmTap, .hideOverlay]
        if let ticket = activeTicket {
            effects.append(.cancelInference(ticket: ticket))
            activeTicket = nil
        }
        if reason == .focusChanged || reason == .paused || reason == .disabled || reason == .systemSleepOrLock {
            currentField &+= 1
            currentRevision = 0
            effects.append(.purgeWorker)
        }
        switch phase {
        case .disabled, .paused:
            break
        default:
            phase = .idle
        }
        return effects
    }

    public mutating func focusChanged() -> [ReducerEffect] {
        invalidate(reason: .focusChanged)
    }

    /// Called before an ordinary key reaches the editor so Tab/grave cannot fire on stale UI.
    public mutating func keyDownDisarm() -> [ReducerEffect] {
        if case .visible = phase {
            return [.disarmTap]
        }
        return []
    }

    // MARK: - Edit handling

    public mutating func handleEdit(
        snapshot: FieldSnapshot,
        nowNanoseconds: UInt64,
        personalPhraseSuffix: String? = nil,
        fix: TextFix? = nil
    ) -> [ReducerEffect] {
        guard phase != .disabled, phase != .paused else { return [] }

        // If committing, ignore intermediate notifications until commit completes or fails.
        if case .committing = phase {
            return []
        }

        // Check cooldown after Escape dismiss.
        if case .cooldown(let cooledField, let untilNs) = phase {
            if cooledField == snapshot.field && nowNanoseconds < untilNs {
                return []
            }
            phase = .idle
        }

        // Must be collapsed selection at end of field with safe non-trivial content.
        guard snapshot.isCollapsed, snapshot.isAtEnd else {
            return invalidate(reason: .selectionChanged)
        }

        guard SafetyFilter.isSafeForInference(snapshot.prefix) else {
            return invalidate(reason: .unsafeContent)
        }

        let fieldChanged = (snapshot.field != currentField)
        if fieldChanged {
            currentField = snapshot.field
        }
        currentRevision = max(currentRevision &+ 1, snapshot.revision)

        // Check if we can consume a matching typed prefix from an already-visible offer!
        if !fieldChanged, case .visible(let offer, let oldPrefix) = phase, offer.replaced.isEmpty {
            if snapshot.prefix.hasPrefix(oldPrefix), snapshot.prefix.count > oldPrefix.count {
                let delta = String(snapshot.prefix.dropFirst(oldPrefix.count))
                if let remaining = Segmenter.consumeTypedPrefix(typedDelta: delta, from: offer.visible) {
                    currentRequest &+= 1
                    currentFrame &+= 1
                    let newTicket = Ticket(field: currentField, revision: currentRevision, request: currentRequest)
                    let newOffer = Offer(
                        ticket: newTicket,
                        visible: remaining,
                        frame: currentFrame,
                        confidence: offer.confidence
                    )
                    activeTicket = newTicket
                    phase = .visible(offer: newOffer, prefix: snapshot.prefix)
                    lastOfferTimestampNs = nowNanoseconds
                    return [.showOverlay(newOffer), .armTap(newOffer)]
                }
            }
        }

        // Otherwise cancel any active inference and hide stale preview.
        var effects: [ReducerEffect] = [.disarmTap, .hideOverlay]
        if let old = activeTicket {
            effects.append(.cancelInference(ticket: old))
            activeTicket = nil
        }

        // Skip trivial fields unless finishing an existing offer (handled above).
        let trimmed = snapshot.prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= config.minTriggerLength else {
            phase = .idle
            return effects
        }

        // A typo in the word just finished comes before new words.
        if let fix, !fix.wrong.isEmpty, !fix.right.isEmpty, snapshot.prefix.hasSuffix(fix.wrong) {
            currentRequest &+= 1
            currentFrame &+= 1
            let ticket = Ticket(field: currentField, revision: currentRevision, request: currentRequest)
            let offer = Offer(ticket: ticket, visible: fix.right, frame: currentFrame, replaced: fix.wrong)
            activeTicket = ticket
            phase = .visible(offer: offer, prefix: snapshot.prefix)
            lastOfferTimestampNs = nowNanoseconds
            return effects + [.showOverlay(offer), .armTap(offer)]
        }

        // Immediate approved personal phrase lookup beats debounce/model when unique and valid.
        if let phraseSuffix = personalPhraseSuffix,
           let clamped = Segmenter.clampToMaxWords(phraseSuffix, maxWords: config.maxWords) {
            currentRequest &+= 1
            currentFrame &+= 1
            let ticket = Ticket(field: currentField, revision: currentRevision, request: currentRequest)
            let offer = Offer(ticket: ticket, visible: clamped, frame: currentFrame, confidence: 1.0)
            activeTicket = ticket
            phase = .visible(offer: offer, prefix: snapshot.prefix)
            lastOfferTimestampNs = nowNanoseconds
            effects.append(.showOverlay(offer))
            effects.append(.armTap(offer))
            return effects
        }

        // Advance ticket and schedule debounce.
        currentRequest &+= 1
        let ticket = Ticket(field: currentField, revision: currentRevision, request: currentRequest)
        activeTicket = ticket
        phase = .debouncing(ticket: ticket, prefix: snapshot.prefix)
        effects.append(.scheduleDebounce(ticket: ticket, delayMs: config.debounceMs, snapshot: snapshot))
        return effects
    }

    public mutating func debounceFired(ticket: Ticket, freshSnapshot: FieldSnapshot) -> [ReducerEffect] {
        guard case .debouncing(let pendingTicket, let pendingPrefix) = phase,
              pendingTicket == ticket,
              activeTicket == ticket else {
            return []
        }

        guard freshSnapshot.field == ticket.field,
              freshSnapshot.prefix.utf16.elementsEqual(pendingPrefix.utf16),
              freshSnapshot.isCollapsed,
              freshSnapshot.isAtEnd,
              SafetyFilter.isSafeForInference(freshSnapshot.prefix) else {
            return invalidate(reason: .focusChanged)
        }

        phase = .predicting(ticket: ticket, prefix: freshSnapshot.prefix)
        return [.startInference(ticket: ticket, prefix: freshSnapshot.prefix, appBundleID: freshSnapshot.appBundleID)]
    }

    // MARK: - Inference stream frames

    public mutating func handleCandidate(
        _ frame: CandidateFrame,
        nowNanoseconds: UInt64
    ) -> [ReducerEffect] {
        // Reject frames for retired/stale tickets immediately.
        guard let active = activeTicket, active == frame.ticket else {
            return []
        }

        let currentPrefix: String
        switch phase {
        case .predicting(let ticket, let prefix) where ticket == frame.ticket:
            currentPrefix = prefix
        case .visible(let offer, let prefix) where offer.ticket == frame.ticket:
            currentPrefix = prefix
        default:
            return []
        }

        // Enforce confidence threshold on first visible word.
        guard frame.firstWordConfidence >= config.confidenceThreshold else {
            return []
        }

        guard let sanitized = Segmenter.sanitizeCandidate(
            frame.text,
            prefix: currentPrefix,
            maxWords: config.maxWords,
            isComplete: frame.isFinal
        ) else {
            return []
        }

        // Freeze already-displayed prefix if we are already visible and the new candidate doesn't extend it cleanly.
        if case .visible(let existingOffer, _) = phase {
            if !sanitized.hasPrefix(existingOffer.visible) || sanitized == existingOffer.visible {
                return []
            }
        }

        currentFrame &+= 1
        let offer = Offer(
            ticket: frame.ticket,
            visible: sanitized,
            frame: currentFrame,
            confidence: frame.firstWordConfidence
        )
        phase = .visible(offer: offer, prefix: currentPrefix)
        lastOfferTimestampNs = nowNanoseconds
        return [.showOverlay(offer), .armTap(offer)]
    }

    // MARK: - Actions (Tab, Grave, Escape, Option+Tab)

    public mutating func handleAction(
        _ action: Action,
        frame: UInt64,
        nowNanoseconds: UInt64,
        clippedVisibleOverride: String? = nil
    ) -> [ReducerEffect] {
        switch action {
        case .dismiss:
            let field = currentField
            var effects: [ReducerEffect] = [.disarmTap, .hideOverlay]
            if let ticket = activeTicket {
                effects.append(.cancelInference(ticket: ticket))
                activeTicket = nil
            }
            let cooldownNs = UInt64(max(0, config.dismissCooldownMs)) * 1_000_000
            phase = .cooldown(field: field, untilNanoseconds: nowNanoseconds &+ cooldownNs)
            return effects

        case .bypass:
            return invalidate(reason: .manual)

        case .word, .all:
            guard case .visible(let offer, let prefix) = phase,
                  offer.frame == frame else {
                return []
            }

            // Check expiry window (default 500 ms).
            let validityNs = UInt64(max(0, config.frameValidityMs)) * 1_000_000
            if lastOfferTimestampNs > 0 && nowNanoseconds >= lastOfferTimestampNs &+ validityNs {
                return invalidate(reason: .expired)
            }

            // If preview was visually clipped, acceptance uses exactly what fit on screen.
            let visibleText = offer.replaced.isEmpty ? clippedVisibleOverride ?? offer.visible : offer.visible
            guard Segmenter.isOfferable(visibleText) else {
                return invalidate(reason: .manual)
            }

            let textToInsert: String
            let remaining: String?

            if action == .word && offer.replaced.isEmpty {
                guard let split = Segmenter.splitFirstWord(in: visibleText) else {
                    return invalidate(reason: .manual)
                }
                textToInsert = split.word
                remaining = split.remainder
            } else {
                textToInsert = visibleText
                remaining = nil
            }

            let reservation = CommitReservation(
                offer: offer,
                action: action,
                textToInsert: textToInsert,
                remainingVisible: remaining,
                expectedPrefix: prefix
            )

            // Freeze, cancel any ongoing decoding, enter committing.
            var effects: [ReducerEffect] = [.disarmTap, .hideOverlay]
            if let ticket = activeTicket {
                effects.append(.cancelInference(ticket: ticket))
                activeTicket = nil
            }
            phase = .committing(reservation: reservation)
            effects.append(.executeCommit(reservation))
            return effects
        }
    }

    public mutating func commitVerified(
        reservation: CommitReservation,
        newPrefix: String,
        nowNanoseconds: UInt64
    ) -> [ReducerEffect] {
        guard case .committing(let active) = phase, active == reservation else {
            return []
        }

        currentRevision &+= 1

        if let remainder = reservation.remainingVisible,
           Segmenter.hasVisibleWord(remainder) {
            currentRequest &+= 1
            currentFrame &+= 1
            let newTicket = Ticket(field: currentField, revision: currentRevision, request: currentRequest)
            let nextOffer = Offer(
                ticket: newTicket,
                visible: remainder,
                frame: currentFrame,
                confidence: reservation.offer.confidence
            )
            activeTicket = newTicket
            phase = .visible(offer: nextOffer, prefix: newPrefix)
            lastOfferTimestampNs = nowNanoseconds
            return [.showOverlay(nextOffer), .armTap(nextOffer)]
        }

        phase = .idle
        return [.disarmTap, .hideOverlay]
    }

    public mutating func commitFailed(reservation: CommitReservation) -> [ReducerEffect] {
        guard case .committing(let active) = phase, active == reservation else {
            return []
        }
        activeTicket = nil
        phase = .idle
        return [.disarmTap, .hideOverlay]
    }

    public mutating func renewFrameValidity(nowNanoseconds: UInt64) {
        if case .visible = phase {
            lastOfferTimestampNs = nowNanoseconds
        }
    }

    public mutating func checkExpiry(nowNanoseconds: UInt64) -> [ReducerEffect] {
        guard case .visible = phase else { return [] }
        let validityNs = UInt64(max(0, config.frameValidityMs)) * 1_000_000
        if lastOfferTimestampNs > 0 && nowNanoseconds >= lastOfferTimestampNs &+ validityNs {
            return invalidate(reason: .expired)
        }
        return []
    }

    // MARK: - Private helpers

    private mutating func transitionToInactive(_ target: EnginePhase) -> [ReducerEffect] {
        var effects: [ReducerEffect] = [.disarmTap, .hideOverlay, .purgeWorker]
        if let ticket = activeTicket {
            effects.append(.cancelInference(ticket: ticket))
            activeTicket = nil
        }
        phase = target
        return effects
    }
}
