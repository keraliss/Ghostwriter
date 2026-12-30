import Foundation
import CryptoKit
import os

@objc(GWWorker) public protocol GWWorker {
    func start(_ payload: NSData, reply: @escaping (Int) -> Void)
    func cancel(_ id: Int64)
    func reset(_ reply: @escaping () -> Void)
}

@objc(GWFrames) public protocol GWFrames {
    func show(_ payload: NSData)
}

public enum GWReplyCode: Int, Sendable {
    case done = 0
    case cancelled = 1
    case unavailable = 2
    case invalid = 3
    case runtimeFailure = 4
}

public enum GWProtocolLimits {
    public static let protocolVersion: Int = 1
    public static let maxEnvelopeBytes: Int = 16384
    public static let maxPrefixUTF16: Int = 512
    public static let maxBackgroundUTF16: Int = 3500
    public static let maxTokensCeiling: Int = 24
    public static let maxWordsCeiling: Int = 7
    public static let serviceBundleID: String = "local.keraliss.Ghostwriter.InferenceService"
}

public struct GWInferenceRequest: Codable, Sendable, Equatable {
    public let version: Int
    public let id: Int64
    public let prefix: String
    public let maxTokens: Int
    public let maxWords: Int
    public let modelID: String?
    /// Notes about the writer and samples of their writing, placed before the prefix.
    public let background: String?

    public init(
        version: Int = GWProtocolLimits.protocolVersion,
        id: Int64,
        prefix: String,
        maxTokens: Int = GWProtocolLimits.maxTokensCeiling,
        maxWords: Int = GWProtocolLimits.maxWordsCeiling,
        modelID: String? = nil,
        background: String? = nil
    ) {
        self.version = version
        self.id = id
        self.prefix = prefix
        self.maxTokens = maxTokens
        self.maxWords = maxWords
        self.modelID = modelID
        self.background = background
    }

    public func isValid(allowDebugModels: Bool) -> Bool {
        guard version == GWProtocolLimits.protocolVersion,
              id > 0,
              !prefix.isEmpty,
              prefix.utf16.count <= GWProtocolLimits.maxPrefixUTF16,
              (background?.utf16.count ?? 0) <= GWProtocolLimits.maxBackgroundUTF16,
              maxTokens >= 1 && maxTokens <= GWProtocolLimits.maxTokensCeiling,
              maxWords >= 1 && maxWords <= GWProtocolLimits.maxWordsCeiling else {
            return false
        }
        if let modelID {
            guard GWModelLock.modelIDs.contains(modelID) || (allowDebugModels && modelID == "fake") else { return false }
        }
        return true
    }

    public func encodeEnvelope() throws -> NSData {
        let data = try JSONEncoder().encode(self)
        guard data.count <= GWProtocolLimits.maxEnvelopeBytes else {
            throw NSError(domain: "Ghostwriter.XPC", code: GWReplyCode.invalid.rawValue)
        }
        return data as NSData
    }

    public static func decodeEnvelope(_ payload: NSData, allowDebugModels: Bool) -> GWInferenceRequest? {
        guard payload.length > 0 && payload.length <= GWProtocolLimits.maxEnvelopeBytes else {
            return nil
        }
        let data = payload as Data
        guard let req = try? JSONDecoder().decode(GWInferenceRequest.self, from: data),
              req.isValid(allowDebugModels: allowDebugModels) else {
            return nil
        }
        return req
    }
}

public struct GWInferenceFrame: Codable, Sendable, Equatable {
    public let version: Int
    public let id: Int64
    public let sequence: Int
    public let suffix: String
    public let confidence: Double
    public let isFinal: Bool

    public init(
        version: Int = GWProtocolLimits.protocolVersion,
        id: Int64,
        sequence: Int,
        suffix: String,
        confidence: Double = 1.0,
        isFinal: Bool = false
    ) {
        self.version = version
        self.id = id
        self.sequence = sequence
        self.suffix = suffix
        self.confidence = confidence
        self.isFinal = isFinal
    }

    public func encodeEnvelope() throws -> NSData {
        let data = try JSONEncoder().encode(self)
        guard data.count <= GWProtocolLimits.maxEnvelopeBytes else {
            throw NSError(domain: "Ghostwriter.XPC", code: GWReplyCode.invalid.rawValue)
        }
        return data as NSData
    }

    public static func decodeEnvelope(_ payload: NSData) -> GWInferenceFrame? {
        guard payload.length > 0 && payload.length <= GWProtocolLimits.maxEnvelopeBytes else {
            return nil
        }
        let data = payload as Data
        guard let frame = try? JSONDecoder().decode(GWInferenceFrame.self, from: data),
              frame.version == GWProtocolLimits.protocolVersion,
              frame.id > 0,
              frame.sequence >= 0 else {
            return nil
        }
        return frame
    }
}

public struct GWModelLock: Codable, Sendable, Equatable {
    public let id: String?
    public let file: String
    public let repo: String
    public let revision: String
    public let sha256: String

    public init(id: String? = nil, file: String, repo: String, revision: String, sha256: String) {
        self.id = id
        self.file = file
        self.repo = repo
        self.revision = revision
        self.sha256 = sha256
    }

    public static func computeSHA256(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

extension GWModelLock {
    static let modelIDs: Set<String> = ["qwen", "gemma", "smollm"]

    static func bundled(_ id: String, in bundle: Bundle = .main) throws -> GWModelLock {
        guard modelIDs.contains(id), let url = bundle.url(forResource: "\(id).lock", withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }

    private static let verified = OSAllocatedUnfairLock(initialState: Set<String>())

    /// Hashing 3 GB takes seconds, so an unchanged file is hashed once per process.
    func matches(_ url: URL) throws -> Bool {
        let info = try FileManager.default.attributesOfItem(atPath: url.path)
        let stamp = [url.path, sha256, "\(info[.size] ?? 0)", "\(info[.systemFileNumber] ?? 0)",
                     "\((info[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"].joined(separator: "|")
        if Self.verified.withLock({ $0.contains(stamp) }) { return true }
        guard try Self.computeSHA256(of: url) == sha256 else { return false }
        Self.verified.withLock { _ = $0.insert(stamp) }
        return true
    }

    func install(from source: URL, into directory: URL) throws {
        let fm = FileManager.default
        let properties = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink != true,
              let id, Self.modelIDs.contains(id) else { throw CocoaError(.fileReadCorruptFile) }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let dest = directory.appendingPathComponent(id + ".gguf")
        let staged = directory.appendingPathComponent(UUID().uuidString + ".part")
        defer { try? fm.removeItem(at: staged) }
        try fm.copyItem(at: source, to: staged)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
        guard try Self.computeSHA256(of: staged) == sha256 else { throw CocoaError(.fileReadCorruptFile) }
        // Same-volume rename atomically replaces the old inode only on success.
        guard rename(staged.path, dest.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
