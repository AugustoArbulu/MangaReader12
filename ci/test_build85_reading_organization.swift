import Foundation

@main
struct ReadingOrganizationTests {
    static func chapter(
        _ id: String, _ number: Double?, _ group: String? = nil,
        volume: Double? = nil, language: String? = "pt-br"
    ) -> Chapter {
        return Chapter(id: id, name: id, number: number, volume: volume,
                       date: nil, scanlator: group, language: language, url: nil)
    }

    static func main() {
        let preference = ChapterGroupPreference(group: "Grupo A", onlyPreferred: false)
        let onlyPreferred = ChapterGroupPreference(group: "Grupo A", onlyPreferred: true)
        let chapters = [
            chapter("one", 1, "Grupo A"),
            chapter("one-other", 1, "Grupo B"),
            chapter("two", 2, "Grupo B"),
            chapter("two-preferred", 2, " grupo a "),
            chapter("three", 3, "Grupo B"),
            chapter("four", 4.5, "Grupo A")
        ]
        precondition(ChapterGroupPreference.availableGroups(in: chapters) == ["Grupo A", "Grupo B"])
        precondition(preference.visibleChapters(from: chapters).map(\.id) ==
            ["one", "one-other", "two-preferred", "two", "three", "four"])
        precondition(onlyPreferred.visibleChapters(from: chapters).map(\.id) ==
            ["one", "two-preferred", "four"])
        precondition(ChapterReadingOrder.nextUnread(
            after: "one", in: chapters, readIDs: [], group: preference)?.id == "two-preferred")
        precondition(ChapterReadingOrder.nextUnread(
            after: "one", in: chapters, readIDs: ["two"], group: nil)?.id == "three")
        precondition(ChapterReadingOrder.nextUnread(
            after: "one", in: chapters, readIDs: ["two"], group: onlyPreferred)?.id == "four")
        precondition(ChapterReadingOrder.nextUnread(
            after: "three", in: chapters, readIDs: ["four"], group: nil) == nil)
        precondition(ChapterReadingOrder.nextUnread(
            after: "missing", in: chapters, readIDs: [], group: nil) == nil)

        let mangaDex = [
            chapter("team", 1, "MangaDex • Grupo A, Grupo B"),
            chapter("missing-group", 1, "MangaDex • Grupo não informado"),
            chapter("single", 2, "MangaDex • Grupo B")
        ]
        precondition(ChapterGroupPreference.availableGroups(in: mangaDex) == ["Grupo A", "Grupo B"])
        precondition(onlyPreferred.visibleChapters(from: mangaDex).map(\.id) == ["team"])

        let distinct = [
            chapter("start", 0),
            chapter("extras-A", nil, "Grupo B"),
            chapter("extras-B", nil, "Grupo A"),
            chapter("en-A", 1, "Grupo A", volume: 1, language: "en"),
            chapter("pt-A", 1, "Grupo A", volume: 1),
            chapter("vol2", 1, "Grupo A", volume: 2)
        ]
        precondition(preference.visibleChapters(from: distinct) == distinct)
        precondition(ChapterReadingOrder.nextUnread(
            after: "start", in: distinct, readIDs: ["extras-A"], group: preference)?.id == "extras-B")
        precondition(ChapterReadingOrder.nextUnread(
            after: "en-A", in: distinct, readIDs: ["en-A"], group: preference)?.id == "pt-A")
        precondition(ChapterReadingOrder.nextUnread(
            after: "pt-A", in: distinct, readIDs: ["en-A", "pt-A"], group: preference)?.id == "vol2")
        precondition(ChapterReadingOrder.ordered([chapters[5], chapters[2], chapters[0]]) ==
            [chapters[0], chapters[2], chapters[5]])
        precondition(ChapterReadingOrder.ordered([distinct[2], distinct[1], distinct[0]]) ==
            [distinct[0], distinct[1], distinct[2]])

        let volumes = [
            chapter("first-1", 1, volume: 1),
            chapter("second-1", 1, volume: 2),
            chapter("first-2", 2, volume: 1),
            chapter("second-2", 2, volume: 2)
        ]
        precondition(ChapterReadingOrder.nextUnread(
            after: "first-2", in: volumes, readIDs: ["first-1"], group: nil)?.id == "second-1")
        precondition(ChapterReadingOrder.nextUnread(
            after: "second-1", in: volumes, readIDs: [], group: nil)?.id == "second-2")

        let suite = "WebReader.build85." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ReadingOrganizationStore(defaults: defaults)
        let a = LinkedReadingWork(identity: .init(sourceID: "source-a", mangaID: "123"),
                                  title: "Original", cover: nil, url: nil)
        let b = LinkedReadingWork(identity: .init(sourceID: "source-b", mangaID: "123"),
                                  title: "Alternate", cover: nil, url: nil)
        let sameSource = LinkedReadingWork(identity: .init(sourceID: "source-a", mangaID: "different"),
                                           title: "Same source", cover: nil, url: nil)
        precondition(store.linked(to: a.identity).isEmpty)
        precondition(store.group(for: a.identity) == nil)
        store.link(a, to: sameSource)
        precondition(store.linked(to: a.identity).isEmpty)
        store.link(a, to: b)
        store.link(b, to: a)
        store.setGroup(onlyPreferred, for: a.identity)
        let reloaded = ReadingOrganizationStore(defaults: defaults)
        precondition(reloaded.linked(to: a.identity) == [b])
        precondition(reloaded.linked(to: b.identity) == [a])
        precondition(reloaded.group(for: a.identity) == onlyPreferred)
        precondition(reloaded.group(for: b.identity) == nil)
        reloaded.unlink(b.identity, from: a.identity)
        precondition(store.linked(to: a.identity).isEmpty && store.linked(to: b.identity).isEmpty)
        precondition(store.group(for: a.identity) == onlyPreferred)
        store.setGroup(nil, for: a.identity)
        precondition(reloaded.group(for: a.identity) == nil)
        print("Reading organization passed: group order and filtering, unread chapter selection, reciprocal links and persisted preferences")
    }
}
