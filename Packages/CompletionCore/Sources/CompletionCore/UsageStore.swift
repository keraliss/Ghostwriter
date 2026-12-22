import Foundation

/// What was accepted on one day. Counts only, never text.
public struct UsageDay: Sendable, Equatable, Codable {
    public var completions = 0
    public var words = 0
    public var characters = 0

    public init(completions: Int = 0, words: Int = 0, characters: Int = 0) {
        self.completions = completions
        self.words = words
        self.characters = characters
    }

    public static func + (a: UsageDay, b: UsageDay) -> UsageDay {
        UsageDay(completions: a.completions + b.completions, words: a.words + b.words, characters: a.characters + b.characters)
    }
}

/// Daily counts, keyed by local date such as `2026-12-22`.
public actor UsageStore {
    private struct File: Codable {
        var days: [String: UsageDay] = [:]
    }

    private var file: File
    private let storageURL: URL?

    public init(storageURL: URL? = nil) {
        self.storageURL = storageURL
        file = storageURL.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(File.self, from: $0) } ?? File()
    }

    public static func key(for date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    public func record(_ text: String, on date: Date = Date()) {
        let day = UsageDay(completions: 1, words: Segmenter.wordCount(in: text), characters: text.count)
        file.days[Self.key(for: date), default: UsageDay()] = file.days[Self.key(for: date), default: UsageDay()] + day
        try? persist()
    }

    public func all() -> [String: UsageDay] { file.days }

    public func removeAll() throws {
        let before = file
        file = File()
        do { try persist() } catch { file = before; throw error }
    }

    private func persist() throws {
        guard let storageURL else { return }
        try FileManager.default.createDirectory(at: storageURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(file).write(to: storageURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storageURL.path)
    }
}
