import Foundation
import os

final class InferenceWorker: NSObject, GWWorker, @unchecked Sendable {
    private weak var connection: NSXPCConnection?
    private let decodeQueue = DispatchQueue(label: "local.keraliss.Ghostwriter.InferenceService.decode", qos: .userInitiated)
    private let stateLock = NSLock()

    private let engine = GWEngine()
    private let verifier = ModelVerifier()
    private var latestRequestedID: Int64 = 0
    private var cancelledIDs: Set<Int64> = []
    private var idleTimer: DispatchSourceTimer?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private let idleUnloadSeconds: UInt64 = 300 // 5-minute idle unload per plan

    #if DEBUG
    private let allowDebugModels = true
    #else
    private let allowDebugModels = false
    #endif

    init(connection: NSXPCConnection) {
        self.connection = connection
        super.init()
        setupMemoryPressureHandler()
    }

    deinit {
        idleTimer?.cancel()
        memoryPressureSource?.cancel()
        engine.unloadModel()
    }

    private func setupMemoryPressureHandler() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: decodeQueue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.engine.unloadModel()
        }
        source.resume()
        self.memoryPressureSource = source
    }

    private func scheduleIdleUnloadLocked() {
        idleTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: decodeQueue)
        timer.schedule(deadline: .now() + .seconds(Int(idleUnloadSeconds)))
        timer.setEventHandler { [weak self] in
            self?.engine.unloadModel()
        }
        timer.resume()
        idleTimer = timer
    }

    func start(_ payload: NSData, reply: @escaping (Int) -> Void) {
        guard let req = GWInferenceRequest.decodeEnvelope(payload, allowDebugModels: allowDebugModels) else {
            reply(GWReplyCode.invalid.rawValue)
            return
        }

        // Replace any superseded queued request and cancel active engine job immediately outside decodeQueue.
        stateLock.lock()
        let previous = latestRequestedID
        latestRequestedID = req.id
        cancelledIDs.removeAll(keepingCapacity: true)
        stateLock.unlock()

        if previous > 0 && previous != req.id {
            engine.cancelRequestID(previous)
        }

        decodeQueue.async { [weak self] in
            guard let self else {
                reply(GWReplyCode.unavailable.rawValue)
                return
            }

            if self.isSupersededOrCancelled(req.id) {
                reply(GWReplyCode.cancelled.rawValue)
                return
            }

            self.scheduleIdleUnloadLocked()

            // Debug-only fake mode for XPC protocol verification tests.
            #if DEBUG
            if req.modelID == "fake" {
                let code = self.runFakeStream(request: req)
                reply(code.rawValue)
                return
            }
            #endif

            do {
                let id = req.modelID ?? "qwen"
                let path = ModelVerifier.modelsDirectory.appendingPathComponent(id + ".gguf").path
                if !self.engine.isLoaded || self.engine.loadedModelPath != path {
                    let url = try self.verifier.resolveVerifiedModelURL(id)
                    try self.engine.loadModel(atPath: url.path)
                }
            } catch {
                reply(GWReplyCode.unavailable.rawValue)
                return
            }

            if self.isSupersededOrCancelled(req.id) {
                reply(GWReplyCode.cancelled.rawValue)
                return
            }

            self.engine.background = req.background ?? ""
            let result = self.engine.generate(
                forPrefix: req.prefix,
                requestID: req.id,
                maxTokens: req.maxTokens,
                maxWords: req.maxWords,
                timeoutMs: 500
            ) { [weak self] sequence, suffix, confidence, isFinal in
                guard let self, !self.isSupersededOrCancelled(req.id) else { return }
                let frame = GWInferenceFrame(
                    id: req.id,
                    sequence: sequence,
                    suffix: suffix,
                    confidence: confidence,
                    isFinal: isFinal
                )
                if let data = try? frame.encodeEnvelope() {
                    let proxy = self.connection?.remoteObjectProxy as? GWFrames
                    proxy?.show(data)
                }
            }

            reply(result.rawValue)
        }
    }

    func cancel(_ id: Int64) {
        stateLock.lock()
        cancelledIDs.insert(id)
        if cancelledIDs.count > 256 {
            cancelledIDs.removeAll()
            cancelledIDs.insert(id)
        }
        stateLock.unlock()
        engine.cancelRequestID(id)
    }

    func reset(_ reply: @escaping () -> Void) {
        stateLock.lock()
        let current = latestRequestedID
        latestRequestedID = 0
        cancelledIDs.removeAll()
        stateLock.unlock()

        if current > 0 {
            engine.cancelRequestID(current)
        }

        decodeQueue.async { [weak self] in
            self?.engine.resetContext()
            reply()
        }
    }

    private func isSupersededOrCancelled(_ id: Int64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return id != latestRequestedID || cancelledIDs.contains(id)
    }

    #if DEBUG
    private func runFakeStream(request: GWInferenceRequest) -> GWReplyCode {
        let proxy = connection?.remoteObjectProxy as? GWFrames
        let frames: [String]
        if request.prefix.hasSuffix("I will sen") {
            frames = ["d", "d the draft tomorrow."]
        } else {
            frames = [" next", " next word."]
        }

        for (index, text) in frames.enumerated() {
            if isSupersededOrCancelled(request.id) {
                return .cancelled
            }
            let frame = GWInferenceFrame(
                id: request.id,
                sequence: index + 1,
                suffix: text,
                confidence: 0.95,
                isFinal: index == frames.count - 1
            )
            if let data = try? frame.encodeEnvelope() {
                proxy?.show(data)
            }
            if index == 0 {
                Thread.sleep(forTimeInterval: 0.03)
            }
        }
        return isSupersededOrCancelled(request.id) ? .cancelled : .done
    }
    #endif
}

final class ServiceDelegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        newConnection.exportedInterface = NSXPCInterface(with: GWWorker.self)
        newConnection.remoteObjectInterface = NSXPCInterface(with: GWFrames.self)
        let worker = InferenceWorker(connection: newConnection)
        newConnection.exportedObject = worker
        newConnection.invalidationHandler = {
            worker.reset {}
        }
        newConnection.resume()
        return true
    }
}
