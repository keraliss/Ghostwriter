import CompletionCore
import Foundation

/// App-side `CompletionProvider` communicating with `InferenceService` over `NSXPCConnection`.
/// - Enforces strict reverse-frame ordering (rejects late, reordered, or shortened frames).
/// - Retries once on disconnect on the next eligible edit; after 2 consecutive failures
///   transitions to unavailable and requires explicit resume.
public final class XPCInferenceProvider: CompletionProvider, @unchecked Sendable {
    private final class FrameReceiver: NSObject, GWFrames {
        weak var owner: XPCInferenceProvider?
        func show(_ payload: NSData) {
            guard let frame = GWInferenceFrame.decodeEnvelope(payload) else { return }
            owner?.handleIncomingFrame(frame)
        }
    }

    private struct ActiveRequest {
        let ticket: Ticket
        let continuation: AsyncThrowingStream<CandidateFrame, Error>.Continuation
        var lastSequence: Int = 0
        var lastSuffixLength: Int = 0
    }

    private let lock = NSLock()
    private var connection: NSXPCConnection?
    private let receiver = FrameReceiver()
    private var nextRequestID: Int64 = 1
    private var activeRequests: [Int64: ActiveRequest] = [:]
    private var ticketToID: [Ticket: Int64] = [:]
    private var consecutiveFailures: Int = 0
    private var requiresExplicitResume: Bool = false

    public var modelIDOverride: String? {
        get {
            lock.lock(); defer { lock.unlock() }
            return _modelIDOverride
        }
        set {
            lock.lock()
            _modelIDOverride = newValue
            lock.unlock()
        }
    }
    private var _modelIDOverride: String?

    var background: String {
        get { lock.withLock { _background } }
        set { lock.withLock { _background = String(decoding: Array(newValue.utf16.prefix(GWProtocolLimits.maxBackgroundUTF16)), as: UTF16.self) } }
    }
    private var _background = ""

    public var maxTokens: Int = GWProtocolLimits.maxTokensCeiling
    public var maxWords: Int = GWProtocolLimits.maxWordsCeiling
    public var onDisconnect: (@Sendable (Bool) -> Void)?

    public init(modelIDOverride: String? = nil) {
        self._modelIDOverride = modelIDOverride
        self.receiver.owner = self
    }

    deinit {
        invalidateConnection()
    }

    public func resumeAfterFailure() {
        lock.lock()
        consecutiveFailures = 0
        requiresExplicitResume = false
        lock.unlock()
    }

    public var isLockedOutAfterFailures: Bool {
        lock.lock(); defer { lock.unlock() }
        return requiresExplicitResume
    }

    private func ensureConnectionLocked() -> NSXPCConnection? {
        if requiresExplicitResume {
            return nil
        }
        if let existing = connection {
            return existing
        }

        let conn = NSXPCConnection(serviceName: GWProtocolLimits.serviceBundleID)
        conn.remoteObjectInterface = NSXPCInterface(with: GWWorker.self)
        conn.exportedInterface = NSXPCInterface(with: GWFrames.self)
        conn.exportedObject = receiver

        conn.interruptionHandler = { [weak self, weak conn] in
            if let conn { self?.handleConnectionDropped(conn) }
        }
        conn.invalidationHandler = { [weak self, weak conn] in
            if let conn { self?.handleConnectionDropped(conn) }
        }
        conn.resume()
        connection = conn
        return conn
    }

    private func invalidateConnection() {
        lock.lock()
        let conn = connection
        connection = nil
        let pending = activeRequests
        activeRequests.removeAll()
        ticketToID.removeAll()
        lock.unlock()

        conn?.invalidate()
        for (_, req) in pending {
            req.continuation.finish(throwing: ProviderError.unavailable)
        }
    }

    private func handleConnectionDropped(_ dropped: NSXPCConnection) {
        lock.lock()
        guard connection === dropped else { lock.unlock(); return }
        connection = nil
        consecutiveFailures += 1
        let lockedOut = (consecutiveFailures >= 2)
        if lockedOut {
            requiresExplicitResume = true
        }
        let pending = activeRequests
        activeRequests.removeAll()
        ticketToID.removeAll()
        let callback = onDisconnect
        lock.unlock()

        dropped.invalidate()
        for (_, req) in pending {
            req.continuation.finish(throwing: ProviderError.runtimeFailure("Worker disconnected"))
        }
        callback?(lockedOut)
    }

    public func stream(prefix: String, ticket: Ticket) -> AsyncThrowingStream<CandidateFrame, Error> {
        AsyncThrowingStream { continuation in
            lock.lock()
            guard let conn = ensureConnectionLocked() else {
                lock.unlock()
                continuation.finish(throwing: ProviderError.unavailable)
                return
            }

            let reqID = nextRequestID
            nextRequestID += 1

            var slice = prefix[...]
            while slice.utf16.count > GWProtocolLimits.maxPrefixUTF16 {
                slice.removeFirst()
            }
            let boundedPrefix = String(slice)

            let request = GWInferenceRequest(
                id: reqID,
                prefix: boundedPrefix,
                maxTokens: min(maxTokens, GWProtocolLimits.maxTokensCeiling),
                maxWords: min(maxWords, GWProtocolLimits.maxWordsCeiling),
                modelID: _modelIDOverride,
                background: _background.isEmpty ? nil : _background
            )

            guard let payload = try? request.encodeEnvelope() else {
                lock.unlock()
                continuation.finish(throwing: ProviderError.invalidRequest)
                return
            }

            activeRequests[reqID] = ActiveRequest(ticket: ticket, continuation: continuation)
            ticketToID[ticket] = reqID
            lock.unlock()

            continuation.onTermination = { @Sendable [weak self] _ in
                Task {
                    await self?.cancel(ticket: ticket)
                }
            }

            let proxy = conn.remoteObjectProxyWithErrorHandler { [weak self] _ in
                self?.handleConnectionDropped(conn)
            } as? GWWorker

            guard let proxy else {
                finishRequest(id: reqID, code: .unavailable)
                return
            }

            proxy.start(payload) { [weak self] rawCode in
                let code = GWReplyCode(rawValue: rawCode) ?? .runtimeFailure
                self?.finishRequest(id: reqID, code: code)
            }
        }
    }

    public func cancel(ticket: Ticket) async {
        let (reqID, active, conn): (Int64?, ActiveRequest?, NSXPCConnection?) = lock.withLock {
            let id = ticketToID.removeValue(forKey: ticket)
            let act = id.flatMap { activeRequests.removeValue(forKey: $0) }
            return (id, act, connection)
        }

        active?.continuation.finish()
        if let reqID, let proxy = conn?.remoteObjectProxy as? GWWorker {
            proxy.cancel(reqID)
        }
    }

    public func reset() async {
        let (pending, conn): ([Int64: ActiveRequest], NSXPCConnection?) = lock.withLock {
            let copy = activeRequests
            activeRequests.removeAll()
            ticketToID.removeAll()
            return (copy, connection)
        }

        for (_, req) in pending {
            req.continuation.finish()
        }

        guard let proxy = conn?.remoteObjectProxy as? GWWorker else { return }
        // XPC dispatches in order. The service serializes reset and start on decodeQueue.
        // Waiting for a reply here would strand every new request on disconnect.
        proxy.reset {}
    }

    private func handleIncomingFrame(_ frame: GWInferenceFrame) {
        lock.lock()
        guard var active = activeRequests[frame.id] else {
            lock.unlock()
            return
        }

        // Reject late, reordered, or shortened frames!
        guard frame.sequence > active.lastSequence,
              frame.suffix.count >= active.lastSuffixLength else {
            lock.unlock()
            return
        }

        active.lastSequence = frame.sequence
        active.lastSuffixLength = frame.suffix.count
        activeRequests[frame.id] = active
        let ticket = active.ticket
        let continuation = active.continuation
        lock.unlock()

        continuation.yield(
            CandidateFrame(
                ticket: ticket,
                sequence: frame.sequence,
                text: frame.suffix,
                firstWordConfidence: frame.confidence,
                isFinal: frame.isFinal
            )
        )
    }

    private func finishRequest(id: Int64, code: GWReplyCode) {
        lock.lock()
        guard let active = activeRequests.removeValue(forKey: id) else {
            lock.unlock()
            return
        }
        ticketToID.removeValue(forKey: active.ticket)
        if code == .done || code == .cancelled {
            consecutiveFailures = 0
        }
        lock.unlock()

        switch code {
        case .done, .cancelled:
            active.continuation.finish()
        case .unavailable:
            active.continuation.finish(throwing: ProviderError.unavailable)
        case .invalid:
            active.continuation.finish(throwing: ProviderError.invalidRequest)
        case .runtimeFailure:
            active.continuation.finish(throwing: ProviderError.runtimeFailure("Worker failed"))
        }
    }
}
