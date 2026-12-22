import Foundation

public struct Ticket: Sendable, Equatable, Hashable {
    public let field: UInt64
    public let revision: UInt64
    public let request: UInt64

    public init(field: UInt64, revision: UInt64, request: UInt64) {
        self.field = field
        self.revision = revision
        self.request = request
    }
}

public enum Action: String, Sendable, Equatable, Codable {
    case word
    case all
    case dismiss
    case bypass
}

public struct Offer: Sendable, Equatable {
    public let ticket: Ticket
    public let visible: String
    public let frame: UInt64
    public let confidence: Double
    /// Text before the caret that `visible` takes the place of. Empty for an ordinary suggestion.
    public let replaced: String

    public init(ticket: Ticket, visible: String, frame: UInt64, confidence: Double = 1.0, replaced: String = "") {
        self.replaced = replaced
        self.ticket = ticket
        self.visible = visible
        self.frame = frame
        self.confidence = confidence
    }
}

public struct CandidateFrame: Sendable, Equatable {
    public let ticket: Ticket
    public let sequence: Int
    public let text: String
    public let firstWordConfidence: Double
    public let isFinal: Bool

    public init(
        ticket: Ticket,
        sequence: Int,
        text: String,
        firstWordConfidence: Double = 1.0,
        isFinal: Bool = false
    ) {
        self.ticket = ticket
        self.sequence = sequence
        self.text = text
        self.firstWordConfidence = firstWordConfidence
        self.isFinal = isFinal
    }
}

public struct CompletionConfig: Sendable, Equatable, Codable {
    public var debounceMs: Int
    public var maxWords: Int
    public var maxTokens: Int
    public var maxPrefixUTF16: Int
    public var confidenceThreshold: Double
    public var dismissCooldownMs: Int
    public var dictationSettleMs: Int
    public var frameValidityMs: Int
    public var minTriggerLength: Int

    public init(
        debounceMs: Int = 35,
        maxWords: Int = 7,
        maxTokens: Int = 24,
        maxPrefixUTF16: Int = 512,
        confidenceThreshold: Double = 0.0,
        dismissCooldownMs: Int = 750,
        dictationSettleMs: Int = 300,
        frameValidityMs: Int = 500,
        minTriggerLength: Int = 2
    ) {
        self.debounceMs = debounceMs
        self.maxWords = maxWords
        self.maxTokens = maxTokens
        self.maxPrefixUTF16 = maxPrefixUTF16
        self.confidenceThreshold = confidenceThreshold
        self.dismissCooldownMs = dismissCooldownMs
        self.dictationSettleMs = dictationSettleMs
        self.frameValidityMs = frameValidityMs
        self.minTriggerLength = minTriggerLength
    }
}

public struct FieldSnapshot: Sendable, Equatable {
    public let field: UInt64
    public let revision: UInt64
    public let prefix: String
    public let caretUTF16: Int
    public let textLengthUTF16: Int
    public let appBundleID: String
    public let isAtEnd: Bool
    public let isCollapsed: Bool

    public init(
        field: UInt64,
        revision: UInt64,
        prefix: String,
        caretUTF16: Int,
        textLengthUTF16: Int,
        appBundleID: String = "",
        isAtEnd: Bool = true,
        isCollapsed: Bool = true
    ) {
        self.field = field
        self.revision = revision
        self.prefix = prefix
        self.caretUTF16 = caretUTF16
        self.textLengthUTF16 = textLengthUTF16
        self.appBundleID = appBundleID
        self.isAtEnd = isAtEnd
        self.isCollapsed = isCollapsed
    }
}

public enum InvalidationReason: String, Sendable, Equatable {
    case focusChanged
    case selectionChanged
    case scrollOrPointer
    case dictationOrPaste
    case compositionActive
    case permissionRevoked
    case paused
    case disabled
    case expired
    case workerDisconnected
    case commitFailed
    case unsafeContent
    case systemSleepOrLock
    case manual
}

public struct CommitReservation: Sendable, Equatable {
    public let offer: Offer
    public let action: Action
    public let textToInsert: String
    public let remainingVisible: String?
    public let expectedPrefix: String

    public init(
        offer: Offer,
        action: Action,
        textToInsert: String,
        remainingVisible: String?,
        expectedPrefix: String
    ) {
        self.offer = offer
        self.action = action
        self.textToInsert = textToInsert
        self.remainingVisible = remainingVisible
        self.expectedPrefix = expectedPrefix
    }
}
