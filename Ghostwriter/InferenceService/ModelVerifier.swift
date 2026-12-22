import Foundation

public enum ModelVerificationError: Error, Sendable {
    case missingModelFile(URL)
    case digestMismatch
}

/// Resolves a GGUF file and checks it against its bundled lock before loading. Never downloads weights.
public final class ModelVerifier: @unchecked Sendable {
    public static let modelsDirectory: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport
            .appendingPathComponent("Ghostwriter", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
    }()

    public init() {}

    public func resolveVerifiedModelURL(_ id: String) throws -> URL {
        let lock = try GWModelLock.bundled(id)
        let url = Self.modelsDirectory.appendingPathComponent("\(id).gguf")
        guard FileManager.default.fileExists(atPath: url.path) else { throw ModelVerificationError.missingModelFile(url) }
        guard try lock.matches(url) else { throw ModelVerificationError.digestMismatch }
        return url
    }
}
