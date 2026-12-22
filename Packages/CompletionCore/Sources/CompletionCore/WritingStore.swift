import Foundation

public struct WritingSample: Sendable, Equatable, Codable, Identifiable {
    public let id: UUID
    public var appBundleID: String
    public var text: String
    public var date: Date
    /// Set once spelling and grammar were corrected. The model copies what it reads, mistakes included.
    public var isProofread: Bool?

    public init(id: UUID = UUID(), appBundleID: String, text: String, date: Date = Date(), isProofread: Bool? = nil) {
        self.isProofread = isProofread
        self.id = id
        self.appBundleID = appBundleID
        self.text = text
        self.date = date
    }
}

/// Works out which part of a field the user typed. Text that was already there, or arrived
/// in one large jump such as a paste, is never part of a sample.
public struct DraftRecorder: Sendable {
    private static let pasteJump = 24
    private var field: UInt64?
    private var app = ""
    private var base = 0
    private var length = 0
    private var tail = ""

    public init() {}

    /// Returns a finished draft when this observation shows the previous one was sent, cleared or left.
    public mutating func observe(field: UInt64, app: String, prefix: String, length: Int, accepted: Bool = false) -> WritingSample? {
        // The same unfinished draft, after a visit to another app or because a web page replaced its text box.
        if field != self.field, app == self.app, continues(prefix, length: length) { self.field = field }
        guard field == self.field, app == self.app else {
            let done = finish()
            self.field = field
            self.app = app
            base = length <= 3 ? 0 : length
            self.length = length
            tail = prefix
            return done
        }
        var done: WritingSample?
        let change = length - self.length
        let typed = self.length - base
        if change > Self.pasteJump && !accepted {
            done = finish()
            base = length
        } else if length < base || (change < -15 && length - base < typed / 2) {
            done = finish()
            base = min(base, length)
        }
        self.length = length
        tail = prefix
        return done
    }

    private func continues(_ prefix: String, length: Int) -> Bool {
        let added = length - self.length
        guard self.length > 0, (0...Self.pasteJump).contains(added) else { return false }
        return Array(prefix.utf16.dropLast(added).suffix(60)) == Array(tail.utf16.suffix(60))
    }

    /// Changes away from the end of the text cannot be attributed, so they count as existing text.
    public mutating func editedElsewhere(field: UInt64, length: Int) {
        guard field == self.field else { return }
        base = max(0, min(length, base + max(0, length - self.length)))
        self.length = length
    }

    public mutating func finish() -> WritingSample? {
        let typed = length - base
        base = length
        guard typed > 0 else { return nil }
        let units = Array(tail.utf16.suffix(typed))
        var text = String(decoding: units, as: UTF16.self)
        // The window may start inside a word.
        if typed > tail.utf16.count { text = WritingStore.fromSentenceStart(text, limit: text.count - 1) }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return WritingStore.isUseful(text) ? WritingSample(appBundleID: app, text: text) : nil
    }
}

/// Recent writing, kept in an owner-only file on this Mac and used as background for the model.
public actor WritingStore {
    public static let maxSamples = 400
    public static let maxSampleLength = 400
    private var samples: [WritingSample]
    private let storageURL: URL?

    public init(storageURL: URL? = nil) {
        self.storageURL = storageURL
        samples = storageURL.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode([WritingSample].self, from: $0) } ?? []
    }

    public static func isUseful(_ text: String) -> Bool {
        text.count >= 20 && text.split(whereSeparator: \.isWhitespace).count >= 4 && SafetyFilter.isSafeForInference(text)
    }

    public func all() -> [WritingSample] { samples }

    @discardableResult
    public func add(_ sample: WritingSample) throws -> Bool {
        try add([sample]) == 1
    }

    @discardableResult
    public func add(_ new: [WritingSample]) throws -> Int {
        let before = samples
        var added = 0
        for var sample in new {
            sample.text = Self.fromSentenceStart(sample.text, limit: Self.maxSampleLength)
            guard Self.isUseful(sample.text), !samples.contains(where: { $0.text == sample.text }) else { continue }
            // Returning to a draft and adding to it replaces the shorter version.
            samples.removeAll { $0.appBundleID == sample.appBundleID && sample.text.contains($0.text.suffix(80)) }
            samples.append(sample)
            added += 1
        }
        guard added > 0 else { return 0 }
        if samples.count > Self.maxSamples { samples.removeFirst(samples.count - Self.maxSamples) }
        do { try persist() } catch { samples = before; throw error }
        return added
    }

    public func remove(id: UUID) throws {
        let before = samples
        samples.removeAll { $0.id == id }
        do { try persist() } catch { samples = before; throw error }
    }

    public func removeAll() throws {
        if let storageURL, FileManager.default.fileExists(atPath: storageURL.path) {
            try FileManager.default.removeItem(at: storageURL)
        }
        samples = []
    }

    /// Stores the corrected version of a sample.
    public func markProofread(id: UUID, text: String) throws {
        guard let index = samples.firstIndex(where: { $0.id == id }) else { return }
        let before = samples
        samples[index].text = text
        samples[index].isProofread = true
        if !Self.isUseful(text) { samples.remove(at: index) }
        do { try persist() } catch { samples = before; throw error }
    }

    /// The end of a text, cut where a sentence or at least a word starts.
    public static func fromSentenceStart(_ text: String, limit: Int) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count > limit else { return text }
        let tail = String(text.suffix(max(0, limit)))
        let sentence = tail.range(of: "[.!?][ \\n]+", options: .regularExpression)
        let start = sentence.map(\.upperBound).flatMap { tail.distance(from: $0, to: tail.endIndex) >= limit / 3 ? $0 : nil }
            ?? tail.firstIndex(where: \.isWhitespace) ?? tail.startIndex
        return tail[start...].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Swearing in the samples would come back as a suggestion in a work message.
    public static func withoutSwearing(_ text: String) -> String {
        text.replacingOccurrences(of: "\\b(the|a) (fuck|hell)\\b ?|\\b(fuck\\w*|shit(ty|s)?|bullshit|wtf)\\b ?", with: "",
                                  options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: " +([.,!?])", with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Splits a text file into paragraphs that look like prose.
    public static func paragraphs(in text: String, app: String) -> [WritingSample] {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter(isUseful)
            .suffix(maxSamples)
            .map { WritingSample(appBundleID: app, text: $0) }
    }

    /// Tells the model what kind of text this is. It only continues text, so this describes and does not command.
    static let opening = "Everyday writing by one person, in plain sentences with correct spelling and punctuation."
    /// Stand in until there are enough samples of the person's own writing.
    static let starters = [
        "Thanks for the quick reply. That makes sense, so let's go with the first option.",
        "Can you take another look at the last change? I think it broke something on my side.",
        "I'm not sure this is the right approach. Could you explain why it works this way?",
        "Sounds good. I'll be free after lunch, so we can talk about it then.",
        "Sorry for the late answer. I was travelling yesterday and only saw your message now.",
        "The new version looks much better. Please make the title a little shorter and try again."
    ]

    /// The opening, notes about the writer, then recent samples with the most relevant last, next to the draft.
    public func background(about: String, app: String, draft: String, limit: Int = 1900) -> String {
        let notes = [Self.opening, about.trimmingCharacters(in: .whitespacesAndNewlines)]
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
        var room = limit - notes.utf16.count - 2
        var chosen: [String] = []
        let newestFirst = samples.reversed()
        for sample in newestFirst.filter({ $0.appBundleID == app }) + newestFirst.filter({ $0.appBundleID != app }) {
            // Repeating the open draft would make the model quote it back.
            if !draft.isEmpty, draft.contains(sample.text.prefix(60)) || draft.contains(sample.text.suffix(60)) { continue }
            let cost = sample.text.utf16.count + 2
            guard cost <= room else { break }
            room -= cost
            chosen.append(sample.text)
        }
        var starters: [String] = []
        for starter in Self.starters.dropLast(min(chosen.count, Self.starters.count)) where starter.utf16.count + 2 <= room {
            room -= starter.utf16.count + 2
            starters.append(starter)
        }
        return ([notes] + starters + chosen.reversed()).joined(separator: "\n\n") + "\n\n"
    }

    private func persist() throws {
        guard let storageURL else { return }
        let fm = FileManager.default
        try fm.createDirectory(at: storageURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(samples).write(to: storageURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storageURL.path)
    }
}
