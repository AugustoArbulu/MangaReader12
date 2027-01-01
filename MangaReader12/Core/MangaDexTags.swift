import Foundation

struct MangaDexTagSelection: Codable, Equatable {
    static let maximumCount = 12
    private static let preferenceKey = "explore.mangadex.tagSelection"

    let included: [String]
    let excluded: [String]

    init(included: [String] = [], excluded: [String] = []) {
        var seen = Set<String>()
        self.excluded = Array(excluded.compactMap(Self.tagID).filter { seen.insert($0).inserted }
            .prefix(Self.maximumCount))
        self.included = Array(included.compactMap(Self.tagID).filter { seen.insert($0).inserted }
            .prefix(Self.maximumCount - self.excluded.count))
    }

    static var current: MangaDexTagSelection {
        get {
            guard let data = UserDefaults.standard.data(forKey: preferenceKey),
                  let selection = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
            return Self(included: selection.included, excluded: selection.excluded)
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: preferenceKey)
            }
        }
    }

    var count: Int { return included.count + excluded.count }

    func apply(to request: HTTPRequest) -> HTTPRequest {
        guard count > 0, request.method.uppercased() == "GET", request.body == nil,
              var url = URLComponents(string: request.url),
              url.scheme?.lowercased() == "https", url.host?.lowercased() == "api.mangadex.org",
              url.port == nil || url.port == 443, url.user == nil, url.password == nil,
              url.path == "/manga" else { return request }

        var items = url.percentEncodedQueryItems ?? []
        let tagKeys = ["includedTags[]", "excludedTags[]", "includedTagsMode", "excludedTagsMode"]
        items.removeAll { tagKeys.contains($0.name.removingPercentEncoding ?? $0.name) }
        for id in included { items.append(URLQueryItem(name: "includedTags%5B%5D", value: id)) }
        for id in excluded { items.append(URLQueryItem(name: "excludedTags%5B%5D", value: id)) }
        if !included.isEmpty { items.append(URLQueryItem(name: "includedTagsMode", value: "AND")) }
        if !excluded.isEmpty { items.append(URLQueryItem(name: "excludedTagsMode", value: "OR")) }
        url.percentEncodedQueryItems = items
        guard let address = url.url?.absoluteString else { return request }
        var filtered = request
        filtered.url = address
        return filtered
    }

    static func tagID(_ value: String) -> String? {
        let id = value.hasPrefix("tag:") ? String(value.dropFirst(4)) : value
        return UUID(uuidString: id)?.uuidString.lowercased()
    }
}

struct MangaDexTagCatalogue {
    struct Tag {
        let id: String
        let name: String
        let englishName: String?
        let group: String

        var term: String { return "tag:" + id }
    }

    let tags: [Tag]

    enum CatalogueError: LocalizedError {
        case status(Int)
        case invalidCatalogue

        var errorDescription: String? {
            switch self {
            case .status(let status): return "O catálogo de tags retornou HTTP \(status)."
            case .invalidCatalogue: return "O MangaDex retornou um catálogo de tags inválido."
            }
        }
    }

    private struct Payload: Decodable {
        struct Entry: Decodable {
            struct Attributes: Decodable {
                let name: [String: String]
                let group: String
            }
            let id: String
            let type: String
            let attributes: Attributes
        }
        let result: String
        let data: [Entry]
    }

    static func decode(_ data: Data) throws -> MangaDexTagCatalogue {
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        guard payload.result == "ok", (1...256).contains(payload.data.count) else {
            throw CatalogueError.invalidCatalogue
        }
        var seen = Set<String>()
        let tags = payload.data.compactMap { item -> Tag? in
            guard item.type == "tag", let id = MangaDexTagSelection.tagID(item.id),
                  seen.insert(id).inserted else { return nil }
            let english = item.attributes.name["en"].flatMap(Self.validName)
            let portuguese = item.attributes.name["pt-br"].flatMap(Self.validName)
            guard let label = portuguese ?? english else { return nil }
            let group: String
            switch item.attributes.group {
            case "genre": group = "Gênero"
            case "theme": group = "Tema"
            case "format": group = "Formato"
            case "content": group = "Conteúdo"
            default: group = "Tag"
            }
            return Tag(id: id, name: label, englishName: english, group: group)
        }.sorted {
            let order = $0.name.localizedCaseInsensitiveCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        guard !tags.isEmpty else { throw CatalogueError.invalidCatalogue }
        return MangaDexTagCatalogue(tags: tags)
    }

    func matching(_ query: String) -> [Tag] {
        guard !query.isEmpty else { return tags }
        return tags.filter {
            $0.name.localizedStandardContains(query) || $0.englishName?.localizedStandardContains(query) == true
        }
    }

    func label(for term: String) -> String? {
        guard let id = MangaDexTagSelection.tagID(term) else { return nil }
        return tags.first { $0.id == id }?.name
    }

    private static func validName(_ value: String) -> String? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 128,
              !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return text
    }
}

struct MangaDexCatalogueFilters: Codable, Equatable {
    enum WorkType: String, CaseIterable, Codable {
        case manga = "Mangá"
        case manhwa = "Manhwa"
        case manhua = "Manhua"

        var originalLanguages: [String] {
            switch self {
            case .manga: return ["ja"]
            case .manhwa: return ["ko"]
            case .manhua: return ["zh", "zh-hk"]
            }
        }
    }

    enum Status: String, CaseIterable, Codable {
        case ongoing, completed, hiatus, cancelled

        var title: String {
            switch self {
            case .ongoing: return "Em andamento"
            case .completed: return "Completo"
            case .hiatus: return "Em pausa"
            case .cancelled: return "Cancelado"
            }
        }
    }

    enum Sort: String, CaseIterable, Codable {
        case followedCount, latestUploadedChapter, title, rating

        var label: String {
            switch self {
            case .followedCount: return "Popularidade"
            case .latestUploadedChapter: return "Últimas atualizações"
            case .title: return "Título"
            case .rating: return "Avaliação"
            }
        }
    }

    enum Direction: String, Codable {
        case ascending = "Ascending"
        case descending = "Descending"

        var queryValue: String { return self == .ascending ? "asc" : "desc" }
    }

    enum Rating: String, CaseIterable, Codable {
        case safe, suggestive, erotica, pornographic

        var title: String {
            switch self {
            case .safe: return "Livre"
            case .suggestive: return "Sugestivo"
            case .erotica: return "Erótico (18+)"
            case .pornographic: return "Pornográfico (18+)"
            }
        }
    }

    static let defaultRatings: [Rating] = [.safe, .suggestive]
    private static let preferenceKey = "explore.mangadex.catalogueFilters"

    var types: [WorkType] = []
    var statuses: [Status] = []
    var ratings: [Rating] = MangaDexCatalogueFilters.defaultRatings
    var sort: Sort?
    var direction: Direction?

    static var current: Self {
        get {
            guard let data = UserDefaults.standard.data(forKey: preferenceKey),
                  let filters = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
            return filters
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: preferenceKey)
            }
        }
    }

    func apply(to request: HTTPRequest) -> HTTPRequest {
        guard request.method.uppercased() == "GET", request.body == nil,
              var url = URLComponents(string: request.url),
              url.scheme?.lowercased() == "https", url.host?.lowercased() == "api.mangadex.org",
              url.port == nil || url.port == 443, url.user == nil, url.password == nil,
              url.path == "/manga" else { return request }

        var items = url.percentEncodedQueryItems ?? []
        let keys = ["originalLanguage[]", "status[]", "contentRating[]"]
        items.removeAll { keys.contains($0.name.removingPercentEncoding ?? $0.name) }

        let languages = Array(Set(types.flatMap(\.originalLanguages))).sorted()
        items.append(contentsOf: languages.map { URLQueryItem(name: "originalLanguage%5B%5D", value: $0) })
        items.append(contentsOf: Set(statuses.map(\.rawValue)).sorted().map {
            URLQueryItem(name: "status%5B%5D", value: $0)
        })
        let content = ratings.isEmpty ? Self.defaultRatings : ratings
        items.append(contentsOf: Set(content.map(\.rawValue)).sorted().map {
            URLQueryItem(name: "contentRating%5B%5D", value: $0)
        })

        if sort != nil || direction != nil {
            let existing = items.first { ($0.name.removingPercentEncoding ?? $0.name).hasPrefix("order[") }
            items.removeAll { ($0.name.removingPercentEncoding ?? $0.name).hasPrefix("order[") }
            let defaultKey = items.contains { $0.name == "title" && $0.value?.isEmpty == false }
                ? "relevance" : Sort.followedCount.rawValue
            let name = sort.map { "order%5B" + $0.rawValue + "%5D" }
                ?? existing?.name ?? "order%5B" + defaultKey + "%5D"
            let order = direction?.queryValue ?? (sort == .title ? "asc" : "desc")
            items.append(URLQueryItem(name: name, value: order))
        }

        url.percentEncodedQueryItems = items
        guard let address = url.url?.absoluteString else { return request }
        var filtered = request
        filtered.url = address
        return filtered
    }
}
