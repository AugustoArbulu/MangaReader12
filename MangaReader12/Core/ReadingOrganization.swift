import Foundation

struct ReadingWorkIdentity: Codable, Hashable {
    let sourceID: String
    let mangaID: String
}

struct LinkedReadingWork: Codable, Equatable {
    let identity: ReadingWorkIdentity
    let title: String
    let cover: String?
    let url: String?
}

struct ChapterGroupPreference: Codable, Equatable {
    let group: String
    let onlyPreferred: Bool

    private static func names(for chapter: Chapter) -> [String] {
        guard let value = chapter.scanlator?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return [] }
        let mangaDexPrefix = "MangaDex • "
        guard value.hasPrefix(mangaDexPrefix) else { return [value] }

        // The MangaDex pilot prefixes its display label and joins co-credited
        // groups with comma-space. Its fallback label carries no group.
        let credit = String(value.dropFirst(mangaDexPrefix.count))
        guard credit != "Grupo não informado" else { return [] }
        return credit.components(separatedBy: ", ")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    static func identity(for name: String) -> String {
        return name.lowercased()
    }

    static func availableGroups(in chapters: [Chapter]) -> [String] {
        var seen = Set<String>()
        return chapters.flatMap(names(for:)).filter {
            seen.insert(identity(for: $0)).inserted
        }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    func matches(_ chapter: Chapter) -> Bool {
        let groupID = Self.identity(for: group)
        return Self.names(for: chapter).contains { Self.identity(for: $0) == groupID }
    }

    func visibleChapters(from chapters: [Chapter]) -> [Chapter] {
        if onlyPreferred {
            return chapters.filter(matches)
        }

        // Editions of a numbered chapter exchange positions only within
        // their own number, volume and language.
        var ordered = chapters
        var positions: [ReadingChapterNumber: [Int]] = [:]
        for (index, chapter) in chapters.enumerated() {
            if let number = ReadingChapterNumber(chapter) {
                positions[number, default: []].append(index)
            }
        }
        for indices in positions.values where indices.count > 1 {
            let editions = indices.map { chapters[$0] }
            let preferred = editions.filter(matches)
            guard !preferred.isEmpty else { continue }
            let prioritized = preferred + editions.filter { !matches($0) }
            for (index, chapter) in zip(indices, prioritized) {
                ordered[index] = chapter
            }
        }
        return ordered
    }
}

private struct ReadingChapterNumber: Hashable {
    let number: Double
    let volume: Double?
    let language: String?

    init?(_ chapter: Chapter) {
        guard let number = chapter.number, number.isFinite else { return nil }
        if let volume = chapter.volume, !volume.isFinite { return nil }
        self.number = number
        self.volume = chapter.volume
        self.language = chapter.language?.lowercased()
    }
}

enum ChapterReadingOrder {
    static func ordered(_ chapters: [Chapter]) -> [Chapter] {
        // Numeric order matches the existing reader when every number is
        // available. Other sources normally return their newest entries first.
        guard chapters.allSatisfy({ $0.number?.isFinite == true }) else {
            return Array(chapters.reversed())
        }
        return chapters.enumerated().sorted {
            let left = $0.element.number ?? 0
            let right = $1.element.number ?? 0
            return left == right ? $0.offset > $1.offset : left < right
        }.map { $0.element }
    }

    static func nextUnread(
        after currentID: String,
        in chapters: [Chapter],
        readIDs: Set<String>,
        group: ChapterGroupPreference?
    ) -> Chapter? {
        // When every volume is identified, a later volume may restart at
        // chapter one. Keep editions in their existing order within a volume.
        let readingOrder: [Chapter]
        if chapters.allSatisfy({ $0.volume?.isFinite == true && $0.number?.isFinite == true }) {
            readingOrder = chapters.enumerated().sorted {
                let leftVolume = $0.element.volume ?? 0
                let rightVolume = $1.element.volume ?? 0
                return leftVolume == rightVolume ? $0.offset < $1.offset : leftVolume < rightVolume
            }.map { $0.element }
        } else {
            readingOrder = chapters
        }
        guard let index = readingOrder.firstIndex(where: { $0.id == currentID }) else { return nil }

        let currentNumber = ReadingChapterNumber(readingOrder[index])
        let readNumbers = Set(chapters.lazy.filter { readIDs.contains($0.id) }
            .compactMap(ReadingChapterNumber.init))
        let candidates = readingOrder.suffix(from: index + 1).filter { chapter in
            guard !readIDs.contains(chapter.id) else { return false }
            if let number = ReadingChapterNumber(chapter),
               number == currentNumber || readNumbers.contains(number) { return false }
            return true
        }
        return (group?.visibleChapters(from: candidates) ?? candidates).first
    }
}

final class ReadingOrganizationStore {
    static let shared = ReadingOrganizationStore()
    static let preferencesKey = "reader.readingOrganization.v1"

    private struct Link: Codable {
        let first: LinkedReadingWork
        let second: LinkedReadingWork

        func other(than identity: ReadingWorkIdentity) -> LinkedReadingWork? {
            if first.identity == identity { return second }
            if second.identity == identity { return first }
            return nil
        }
    }

    private struct Snapshot: Codable {
        var groups: [ReadingWorkIdentity: ChapterGroupPreference] = [:]
        var links: [Link] = []
    }

    private let defaults: UserDefaults
    private let lock = NSLock()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func group(for work: ReadingWorkIdentity) -> ChapterGroupPreference? {
        lock.lock()
        defer { lock.unlock() }
        return load().groups[work]
    }

    func setGroup(_ preference: ChapterGroupPreference?, for work: ReadingWorkIdentity) {
        update { $0.groups[work] = preference }
    }

    func linked(to work: ReadingWorkIdentity) -> [LinkedReadingWork] {
        lock.lock()
        defer { lock.unlock() }
        return load().links.compactMap { $0.other(than: work) }
    }

    func link(_ first: LinkedReadingWork, to second: LinkedReadingWork) {
        guard first.identity.sourceID != second.identity.sourceID else { return }
        update { snapshot in
            snapshot.links.removeAll { $0.other(than: first.identity)?.identity == second.identity }
            snapshot.links.append(Link(first: first, second: second))
        }
    }

    func unlink(_ first: ReadingWorkIdentity, from second: ReadingWorkIdentity) {
        update { snapshot in
            snapshot.links.removeAll { $0.other(than: first)?.identity == second }
        }
    }

    private func load() -> Snapshot {
        guard let data = defaults.data(forKey: Self.preferencesKey),
              let snapshot = try? PropertyListDecoder().decode(Snapshot.self, from: data) else {
            return Snapshot()
        }
        return snapshot
    }

    private func update(_ edit: (inout Snapshot) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        var snapshot = load()
        edit(&snapshot)
        if let data = try? PropertyListEncoder().encode(snapshot) {
            defaults.set(data, forKey: Self.preferencesKey)
        }
    }
}
