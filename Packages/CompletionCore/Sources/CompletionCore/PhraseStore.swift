import Foundation

public struct PersonalPhrase: Sendable, Equatable, Codable, Identifiable {
    public let id: UUID
    public var appBundleID: String
    public var phrase: String

    public init(id: UUID = UUID(), appBundleID: String, phrase: String) {
        self.id = id
        self.appBundleID = appBundleID
        self.phrase = phrase
    }
}

/// App-scoped, exact-case, manual personal vocabulary lookup.
/// - Requires at least 3 typed characters matching the phrase prefix.
/// - Requires an unambiguous single match within the current app scope (zero cross-app leakage).
/// - Persists atomically to an owner-only (0600) JSON file when configured with a storage URL.
public actor PhraseStore {
    private var entries: [PersonalPhrase]
    private let storageURL: URL?

    public init(storageURL: URL? = nil, initialEntries: [PersonalPhrase] = []) {
        self.storageURL = storageURL
        self.entries = initialEntries
        if let storageURL, initialEntries.isEmpty {
            self.entries = Self.loadFromDisk(url: storageURL)
        }
    }

    public func allEntries() -> [PersonalPhrase] {
        entries
    }

    public func entries(forApp appBundleID: String) -> [PersonalPhrase] {
        entries.filter { $0.appBundleID == appBundleID }
    }

    public func add(phrase: String, appBundleID: String) throws -> PersonalPhrase {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !appBundleID.isEmpty, !Segmenter.containsForbiddenControl(trimmed) else {
            throw NSError(domain: "Ghostwriter.PhraseStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid phrase or app bundle ID"])
        }
        if let existing = entries.first(where: { $0.appBundleID == appBundleID && $0.phrase == trimmed }) {
            return existing
        }
        let item = PersonalPhrase(appBundleID: appBundleID, phrase: trimmed)
        entries.append(item)
        do { try persist() }
        catch { entries.removeLast(); throw error }
        return item
    }

    public func remove(id: UUID) throws {
        let original = entries
        entries.removeAll { $0.id == id }
        do { try persist() }
        catch { entries = original; throw error }
    }

    public func forgetAll() throws {
        if let storageURL, FileManager.default.fileExists(atPath: storageURL.path) {
            try FileManager.default.removeItem(at: storageURL)
        }
        entries.removeAll()
    }

    /// Looks up a unique app-scoped completion suffix for the end of `prefix`.
    /// Matches at least 3 typed characters with exact case at a word boundary.
    public func lookupSuffix(forPrefix prefix: String, appBundleID: String, maxWords: Int = 7) -> String? {
        guard !appBundleID.isEmpty, prefix.count >= 3 else { return nil }
        let scoped = entries.filter { $0.appBundleID == appBundleID }
        guard !scoped.isEmpty else { return nil }

        // Find longest suffix of `prefix` (starting at a word boundary or start of string) of length >= 3
        // that is a strict prefix of a scoped phrase.
        var matches: [String] = []
        for entry in scoped {
            let phrase = entry.phrase
            guard phrase.count > 3 else { continue }
            if let overlap = longestBoundaryOverlap(prefix: prefix, phrase: phrase), overlap >= 3, overlap < phrase.count {
                let suffix = String(phrase.dropFirst(overlap))
                if Segmenter.hasVisibleWord(suffix) {
                    matches.append(suffix)
                }
            }
        }

        // Require an unambiguous unique match.
        let uniqueMatches = Set(matches)
        guard uniqueMatches.count == 1, let match = uniqueMatches.first else {
            return nil
        }
        return Segmenter.clampToMaxWords(match, maxWords: maxWords, allowTrailingPunctuation: true)
    }

    private func longestBoundaryOverlap(prefix: String, phrase: String) -> Int? {
        let maxLen = min(prefix.count, phrase.count - 1)
        guard maxLen >= 3 else { return nil }

        for len in stride(from: maxLen, through: 3, by: -1) {
            let startIdx = prefix.index(prefix.endIndex, offsetBy: -len)
            // Require the match to start at the beginning of prefix or after a separator/whitespace.
            if startIdx > prefix.startIndex {
                let before = prefix[prefix.index(before: startIdx)]
                if Segmenter.isWordCharacter(before) {
                    continue
                }
            }
            let tail = prefix[startIdx...]
            if phrase.hasPrefix(tail) {
                return len
            }
        }
        return nil
    }

    private func persist() throws {
        guard let storageURL else { return }
        let fm = FileManager.default
        let dir = storageURL.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(entries)
        try data.write(to: storageURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storageURL.path)
    }

    private static func loadFromDisk(url: URL) -> [PersonalPhrase] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([PersonalPhrase].self, from: data) else {
            return []
        }
        return decoded
    }
}
