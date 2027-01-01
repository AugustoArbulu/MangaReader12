import Foundation

enum MangaDexChapterLanguage: String, CaseIterable {
    case english = "en"
    case brazilianPortuguese = "pt-br"

    private static let preferenceKey = "explore.mangadex.chapterLanguage"

    static var current: MangaDexChapterLanguage {
        get { return UserDefaults.standard.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? .english }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: preferenceKey) }
    }

    var title: String {
        switch self {
        case .english: return "Inglês"
        case .brazilianPortuguese: return "Português (Brasil)"
        }
    }

    // Keep chapter identity and the installed adapter intact. Only the
    // public MangaDex catalogue and per-title chapter feed use this setting.
    func apply(to request: HTTPRequest) -> HTTPRequest {
        guard request.method.uppercased() == "GET", request.body == nil,
              var url = URLComponents(string: request.url),
              url.scheme?.lowercased() == "https", url.host?.lowercased() == "api.mangadex.org",
              url.port == nil || url.port == 443, url.user == nil, url.password == nil,
              let parameter = Self.parameter(for: url.path) else { return request }

        // Preserve existing encodings, including the literal "+" in titles.
        var items = url.percentEncodedQueryItems ?? []
        items.removeAll { item in
            let name = item.name.removingPercentEncoding
            return name == parameter || name == parameter + "[]"
        }
        items.append(URLQueryItem(name: parameter + "%5B%5D", value: rawValue))
        url.percentEncodedQueryItems = items
        guard let address = url.url?.absoluteString else { return request }
        var filtered = request
        filtered.url = address
        return filtered
    }

    private static func parameter(for path: String) -> String? {
        if path == "/manga" { return "availableTranslatedLanguage" }
        let segments = path.split(separator: "/")
        guard segments.count == 3, segments[0] == "manga", segments[2] == "feed",
              UUID(uuidString: String(segments[1])) != nil else { return nil }
        return "translatedLanguage"
    }
}
