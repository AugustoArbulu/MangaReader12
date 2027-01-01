import Foundation

enum ReaderPageDirection: Int {
    case leftToRight = 0
    case rightToLeft = 1

    var title: String {
        switch self {
        case .leftToRight:
            return "Esquerda → Direita"
        case .rightToLeft:
            return "Direita → Esquerda"
        }
    }
}

enum ReaderBackgroundStyle: Int {
    case black = 0
    case gray = 1
    case white = 2

    var title: String {
        switch self {
        case .black:
            return "Preto"
        case .gray:
            return "Cinza"
        case .white:
            return "Branco"
        }
    }
}

enum ReaderScaleMode: Int {
    case fitScreen = 0
    case fitWidth = 1
    case fitHeight = 2
    case original = 3

    var title: String {
        switch self {
        case .fitScreen: return "Ajustar à tela"
        case .fitWidth: return "Ajustar à largura"
        case .fitHeight: return "Ajustar à altura"
        case .original: return "Tamanho original"
        }
    }
}

// Width of the continuous Webtoon strip, independent of paged-reader zoom.
// Fraction is based on the actual reader viewport, not the full device screen.
enum ReaderWebtoonWidth: Int {
    case adaptive = 0
    case full = 1
    case wide = 2
    case comfortable = 3
    case narrow = 4

    var title: String {
        switch self {
        case .adaptive: return "Adaptável (100% em pé, 75% deitado)"
        case .full: return "100% (largura total)"
        case .wide: return "85%"
        case .comfortable: return "75%"
        case .narrow: return "60%"
        }
    }

    var shortTitle: String {
        switch self {
        case .adaptive: return "Adaptável"
        case .full: return "100%"
        case .wide: return "85%"
        case .comfortable: return "75%"
        case .narrow: return "60%"
        }
    }

    func fraction(for viewport: CGSize) -> CGFloat {
        switch self {
        case .adaptive:
            // Portrait retains the exact Build69 rendering width. Landscape
            // narrows the tall-strip art instead of stretching it to the iPad.
            return viewport.width > viewport.height ? 0.75 : 1.0
        case .full: return 1.0
        case .wide: return 0.85
        case .comfortable: return 0.75
        case .narrow: return 0.60
        }
    }
}

enum ReaderImageCacheLimit: Int, CaseIterable {
    case disabled = 0
    case small = 32
    case medium = 96
    case standard = 192

    var title: String {
        return self == .disabled ? "Desativado" : "\(rawValue) MB"
    }

    var bytes: Int { return rawValue * 1024 * 1024 }
}

enum ReaderPageSpreads {
    static func make(count: Int, aspectRatios: [Int: CGFloat]) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var page = 0
        while page < count {
            let next = page + 1
            let pair = page > 0 && next < count &&
                (aspectRatios[page] ?? 1) >= 0.90 && (aspectRatios[next] ?? 1) >= 0.90
            let end = page + (pair ? 2 : 1)
            result.append(page..<end)
            page = end
        }
        return result
    }
}

struct ReaderWorkPreferences: Codable {
    var twoPageLandscape: Int? = nil
    var pageDirection: Int? = nil
    var scaleMode: Int? = nil
    var webtoonWidth: Int? = nil
}

final class ReaderPreferences {
    static let shared = ReaderPreferences()

    private let defaults: UserDefaults
    private let modeKey = "reader.mode"
    private let directionKey = "reader.pageDirection"
    private let backgroundKey = "reader.background"
    private let showPageNumberKey = "reader.showPageNumber"
    private let keepScreenOnKey = "reader.keepScreenOn"
    private let tapZonesKey = "reader.tapZones"
    private let webtoonGapKey = "reader.webtoonGap"
    private let webtoonWidthKey = "reader.webtoon.widthMode"
    private let doubleTapZoomKey = "reader.doubleTapZoom"
    private let scaleModeKey = "reader.scaleMode"
    private let trimMarginsKey = "reader.trimMargins"
    private let preloadNextChapterKey = "reader.preloadNextChapter"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    static let workPreferencesKey = "reader.workPreferences.v1"
    static let lightModeKey = "reader.lightMode"
    static let imageCacheLimitKey = "reader.imageCacheLimitMB"

    static let mangaModesKey = "reader.mangaModes.v1"
    static let webtoonPositionsKey = "reader.webtoonPositions.v1"

    private func entryKey(_ identifiers: [String]) -> String {
        return identifiers.map { "\($0.utf8.count):\($0)" }.joined()
    }

    func displayMode(sourceID: String, mangaID: String) -> ReaderDisplayMode {
        let key = entryKey([sourceID, mangaID])
        return mangaModes()[key].flatMap { ReaderDisplayMode(rawValue: $0) } ?? displayMode
    }

    func setDisplayMode(_ mode: ReaderDisplayMode, sourceID: String, mangaID: String) {
        var modes = mangaModes()
        modes[entryKey([sourceID, mangaID])] = mode.rawValue
        if let data = try? JSONEncoder().encode(modes) {
            defaults.set(data, forKey: Self.mangaModesKey)
        }
    }

    private func mangaModes() -> [String: Int] {
        guard let data = defaults.data(forKey: Self.mangaModesKey) else { return [:] }
        return (try? JSONDecoder().decode([String: Int].self, from: data)) ?? [:]
    }

    func workPreferences(sourceID: String, mangaID: String) -> ReaderWorkPreferences? {
        return workPreferences()[entryKey([sourceID, mangaID])]
    }

    func setWorkPreferences(_ settings: ReaderWorkPreferences?, sourceID: String, mangaID: String) {
        var values = workPreferences()
        values[entryKey([sourceID, mangaID])] = settings
        if let data = try? JSONEncoder().encode(values) {
            defaults.set(data, forKey: Self.workPreferencesKey)
        }
    }

    private func workPreferences() -> [String: ReaderWorkPreferences] {
        guard let data = defaults.data(forKey: Self.workPreferencesKey) else { return [:] }
        return (try? JSONDecoder().decode([String: ReaderWorkPreferences].self, from: data)) ?? [:]
    }

    var lightMode: Bool {
        get { return defaults.bool(forKey: Self.lightModeKey) }
        set { defaults.set(newValue, forKey: Self.lightModeKey) }
    }

    var imageCacheLimit: ReaderImageCacheLimit {
        get {
            guard defaults.object(forKey: Self.imageCacheLimitKey) != nil else { return .standard }
            return ReaderImageCacheLimit(rawValue: defaults.integer(forKey: Self.imageCacheLimitKey))
                ?? .standard
        }
        set { defaults.set(newValue.rawValue, forKey: Self.imageCacheLimitKey) }
    }

    private struct WebtoonPosition: Codable {
        let page: Int
        let fraction: Double
        let updatedAt: TimeInterval
    }

    private func webtoonPositions() -> [String: WebtoonPosition] {
        guard let data = defaults.data(forKey: Self.webtoonPositionsKey) else { return [:] }
        return (try? JSONDecoder().decode([String: WebtoonPosition].self, from: data)) ?? [:]
    }

    func webtoonFraction(sourceID: String, mangaID: String, chapterID: String, page: Int) -> Double {
        let position = webtoonPositions()[entryKey([sourceID, mangaID, chapterID])]
        guard let position = position, position.page == page,
              (0...1).contains(position.fraction) else { return 0 }
        return position.fraction
    }

    func setWebtoonFraction(_ fraction: Double?, sourceID: String, mangaID: String,
                            chapterID: String, page: Int) {
        var positions = webtoonPositions()
        let key = entryKey([sourceID, mangaID, chapterID])
        if let fraction = fraction, (0...1).contains(fraction) {
            positions[key] = WebtoonPosition(page: page, fraction: fraction,
                                             updatedAt: Date().timeIntervalSince1970)
        } else {
            positions.removeValue(forKey: key)
        }
        if positions.count > 256 {
            for key in positions.keys.sorted(by: {
                (positions[$0]?.updatedAt ?? 0) < (positions[$1]?.updatedAt ?? 0)
            }).prefix(positions.count - 256) {
                positions.removeValue(forKey: key)
            }
        }
        if let data = try? JSONEncoder().encode(positions) {
            defaults.set(data, forKey: Self.webtoonPositionsKey)
        }
    }

    var displayMode: ReaderDisplayMode {
        get {
            return ReaderDisplayMode(
                rawValue: defaults.integer(forKey: modeKey)
            ) ?? .pages
        }
        set {
            defaults.set(newValue.rawValue, forKey: modeKey)
        }
    }

    var pageDirection: ReaderPageDirection {
        get {
            return ReaderPageDirection(
                rawValue: defaults.integer(forKey: directionKey)
            ) ?? .leftToRight
        }
        set {
            defaults.set(newValue.rawValue, forKey: directionKey)
        }
    }

    var backgroundStyle: ReaderBackgroundStyle {
        get {
            return ReaderBackgroundStyle(
                rawValue: defaults.integer(forKey: backgroundKey)
            ) ?? .black
        }
        set {
            defaults.set(newValue.rawValue, forKey: backgroundKey)
        }
    }

    var showPageNumber: Bool {
        get { return bool(forKey: showPageNumberKey, defaultValue: true) }
        set { defaults.set(newValue, forKey: showPageNumberKey) }
    }

    var keepScreenOn: Bool {
        get { return bool(forKey: keepScreenOnKey, defaultValue: true) }
        set { defaults.set(newValue, forKey: keepScreenOnKey) }
    }

    var tapZonesEnabled: Bool {
        get { return bool(forKey: tapZonesKey, defaultValue: true) }
        set { defaults.set(newValue, forKey: tapZonesKey) }
    }

    var webtoonGapEnabled: Bool {
        get { return bool(forKey: webtoonGapKey, defaultValue: false) }
        set { defaults.set(newValue, forKey: webtoonGapKey) }
    }

    var webtoonWidth: ReaderWebtoonWidth {
        get {
            return ReaderWebtoonWidth(rawValue: defaults.integer(forKey: webtoonWidthKey))
                ?? .adaptive
        }
        set { defaults.set(newValue.rawValue, forKey: webtoonWidthKey) }
    }

    var doubleTapZoomEnabled: Bool {
        get { return bool(forKey: doubleTapZoomKey, defaultValue: true) }
        set { defaults.set(newValue, forKey: doubleTapZoomKey) }
    }

    var scaleMode: ReaderScaleMode {
        get {
            return ReaderScaleMode(rawValue: defaults.integer(forKey: scaleModeKey))
                ?? .fitScreen
        }
        set { defaults.set(newValue.rawValue, forKey: scaleModeKey) }
    }

    // Opt-in 3% border trim; original image files remain untouched.
    var trimMargins: Bool {
        get { return bool(forKey: trimMarginsKey, defaultValue: false) }
        set { defaults.set(newValue, forKey: trimMarginsKey) }
    }

    var preloadNextChapter: Bool {
        get { return bool(forKey: preloadNextChapterKey, defaultValue: true) }
        set { defaults.set(newValue, forKey: preloadNextChapterKey) }
    }

    private func bool(forKey key: String, defaultValue: Bool) -> Bool {
        guard defaults.object(forKey: key) != nil else {
            return defaultValue
        }
        return defaults.bool(forKey: key)
    }
}
