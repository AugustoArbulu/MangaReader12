import Foundation

// ReaderPreferences also runs without UIKit for persistence checks.
enum ReaderDisplayMode: Int {
    case pages
    case webtoon
}

@main
struct ReaderWorkPreferencesCheck {
    static func main() {
        let suite = "WebReader.ReaderWorkPreferencesCheck"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let preferences = ReaderPreferences(defaults: defaults)
        precondition(!preferences.lightMode)
        precondition(preferences.imageCacheLimit == .standard)
        preferences.pageDirection = .leftToRight
        preferences.scaleMode = .fitWidth
        preferences.webtoonWidth = .full

        let work = ReaderWorkPreferences(pageDirection: 1, scaleMode: 3, webtoonWidth: 4)
        preferences.setWorkPreferences(work, sourceID: "source-a", mangaID: "shared-id")
        preferences.setDisplayMode(.webtoon, sourceID: "source-a", mangaID: "shared-id")
        preferences.lightMode = true
        preferences.imageCacheLimit = .disabled

        let reopened = ReaderPreferences(defaults: defaults)
        let saved = reopened.workPreferences(sourceID: "source-a", mangaID: "shared-id")
        precondition(saved?.pageDirection == 1 && saved?.scaleMode == 3 && saved?.webtoonWidth == 4)
        precondition(reopened.workPreferences(sourceID: "source-a", mangaID: "other-id") == nil)
        precondition(reopened.workPreferences(sourceID: "source-b", mangaID: "shared-id") == nil)
        precondition(reopened.pageDirection == .leftToRight)
        precondition(reopened.scaleMode == .fitWidth && reopened.webtoonWidth == .full)
        precondition(reopened.lightMode && reopened.imageCacheLimit == .disabled)
        precondition(reopened.preloadNextChapter)

        reopened.setWorkPreferences(nil, sourceID: "source-a", mangaID: "shared-id")
        precondition(reopened.workPreferences(sourceID: "source-a", mangaID: "shared-id") == nil)
        precondition(reopened.displayMode(sourceID: "source-a", mangaID: "shared-id") == .webtoon)
        print("Reader work preferences passed")
    }
}
