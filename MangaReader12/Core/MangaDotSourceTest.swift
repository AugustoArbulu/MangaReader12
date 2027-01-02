import Foundation

enum MangaDotSourceTest {
    static let host = "mangadot.net"
    static let sourceID = "org.mangareader12.mangadot"
    private static let publicHosts: Set<String> = [host, "mangadot.to"]

    struct Work: Equatable {
        let id: Int
        let title: String
    }

    struct Chapter: Equatable {
        let id: Int
        let number: Double?
        let title: String?
        let language: String?
        let groups: [String]
        let isUserUpload: Bool
        let originHost: String

        var displayTitle: String {
            let prefix = number.map { "Capítulo " + String(format: "%g", $0) }
            return [prefix, title].compactMap { $0 }.joined(separator: " · ").mangaDotTestText
                ?? "Capítulo"
        }

        var publicLink: String {
            let base = "https://\(originHost)/chapter/\(id)"
            return isUserUpload ? base + "?source=user" : base
        }

        var routeKind: String { return isUserUpload ? "uploads" : "chapters" }
        var readingID: String { return "\(routeKind):\(id)" }

        var subtitle: String {
            let credit = groups.isEmpty ? "Grupo não informado" : groups.joined(separator: ", ")
            return [credit, language].compactMap { $0 }.joined(separator: " · ")
        }
    }

    enum Failure: Error, LocalizedError {
        case emptySearch
        case unsupportedLink
        case invalidURL
        case unexpectedCatalogue
        case unexpectedChapters
        case missingPage
        case imageOutsideSource

        var errorDescription: String? {
            switch self {
            case .emptySearch: return "Digite o título de uma obra."
            case .unsupportedLink: return "Use um título ou um link público de capítulo do MangaDot."
            case .invalidURL: return "O endereço da consulta é inválido."
            case .unexpectedCatalogue: return "A resposta veio em um formato diferente do catálogo esperado."
            case .unexpectedChapters: return "A resposta veio em um formato diferente da lista de capítulos esperada."
            case .missingPage: return "A resposta não informou todos os endereços de página."
            case .imageOutsideSource: return "A resposta aponta para um endereço de imagem fora do MangaDot."
            }
        }
    }

    private struct CataloguePayload: Decodable {
        let entries: [WorkPayload]
        private enum Key: String, CodingKey {
            case snake = "manga_list"
            case camel = "mangaList"
            case results
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: Key.self)
            if let list = try values.decodeIfPresent([WorkPayload].self, forKey: .snake) {
                entries = list
            } else if let list = try values.decodeIfPresent([WorkPayload].self, forKey: .camel) {
                entries = list
            } else {
                entries = try values.decode([WorkPayload].self, forKey: .results)
            }
        }
    }

    private struct WorkPayload: Decodable {
        let id: Int
        let title: String
        private enum Key: String, CodingKey { case id, mangaID = "manga_id", title }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: Key.self)
            id = try values.decodeIfPresent(Int.self, forKey: .mangaID) ?? values.decode(Int.self, forKey: .id)
            title = try values.decode(String.self, forKey: .title)
        }
    }

    private struct ChapterPayload: Decodable {
        struct Group: Decodable { let name: String? }

        let id: Int
        let number: Double?
        let title: String?
        let language: String?
        let groups: [Group]?
        let mainGroup: String?
        let scanlator: String?
        let source: String?

        private enum CodingKeys: String, CodingKey {
            case id, language, groups, source
            case number = "chapter_number"
            case title = "chapter_title"
            case mainGroup = "group_name"
            case scanlator = "scanlator_name"
        }
    }

    private struct ImagePayload: Decodable {
        struct Image: Decodable { let url: String? }
        let images: [Image]
    }

    private struct Problem: Decodable { let code: String? }

    static func chapter(fromPublicLink text: String) -> Chapter? {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let link = URLComponents(string: input), link.scheme?.lowercased() == "https",
              let domain = link.host?.lowercased(),
              publicHosts.contains(domain),
              link.port == nil, link.user == nil, link.password == nil else { return nil }

        let segments = link.path.split(separator: "/")
        guard segments.count == 2, segments[0] == "chapter",
              let id = Int(segments[1]), id > 0, String(id) == segments[1] else { return nil }
        let source = link.queryItems?.first(where: { $0.name == "source" })?.value
        return Chapter(
            id: id, number: nil, title: nil, language: nil, groups: [],
            isUserUpload: source == "user", originHost: domain
        )
    }

    static func searchRequest(_ query: String) throws -> HTTPRequest {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !search.isEmpty else { throw Failure.emptySearch }
        guard URLComponents(string: search)?.scheme == nil else { throw Failure.unsupportedLink }
        return try jsonRequest("/api/search", query: [
            URLQueryItem(name: "search", value: search),
            URLQueryItem(name: "page", value: "1"),
            URLQueryItem(name: "adult", value: "0")
        ])
    }

    static func chaptersRequest(_ work: Work) throws -> HTTPRequest {
        return try jsonRequest("/api/manga/\(work.id)/chapters/list")
    }

    static func pagesRequest(_ chapter: Chapter) throws -> HTTPRequest {
        return try jsonRequest("/api/\(chapter.routeKind)/\(chapter.id)/images", originHost: chapter.originHost)
    }

    private static func jsonRequest(
        _ path: String, query: [URLQueryItem] = [], originHost: String = host
    ) throws -> HTTPRequest {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = originHost
        parts.path = path
        if !query.isEmpty { parts.queryItems = query }
        guard let url = parts.url else { throw Failure.invalidURL }
        return HTTPRequest(url: url.absoluteString, headers: ["Accept": "application/json"])
    }

    static func decodeWorks(_ data: Data) throws -> [Work] {
        guard let response = try? JSONDecoder().decode(CataloguePayload.self, from: data) else {
            throw Failure.unexpectedCatalogue
        }
        var seen = Set<Int>()
        return response.entries.compactMap { entry in
            guard entry.id > 0, let title = entry.title.mangaDotTestText, seen.insert(entry.id).inserted else { return nil }
            return Work(id: entry.id, title: title)
        }
    }

    static func decodeChapters(_ data: Data) throws -> [Chapter] {
        guard let entries = try? JSONDecoder().decode([ChapterPayload].self, from: data) else {
            throw Failure.unexpectedChapters
        }
        var seen = Set<String>()
        return entries.compactMap { entry in
            guard entry.id > 0 else { return nil }
            let credits = (entry.groups ?? []).compactMap { $0.name?.mangaDotTestText }
            let fallback = [entry.mainGroup, entry.scanlator].compactMap { $0?.mangaDotTestText }
            var seenCredits = Set<String>()
            let names = (credits.isEmpty ? fallback : credits).filter {
                let key = $0.lowercased()
                return key != "no group" && seenCredits.insert(key).inserted
            }
            let chapter = Chapter(
                id: entry.id, number: entry.number, title: entry.title?.mangaDotTestText,
                language: entry.language?.mangaDotTestText, groups: names,
                isUserUpload: entry.source == nil || entry.source == "user", originHost: host
            )
            return seen.insert(chapter.readingID).inserted ? chapter : nil
        }
    }

    static func firstImageRequest(_ data: Data, originHost: String = host) throws -> HTTPRequest {
        let images = try imageEntries(data)
        guard let first = images.first else { throw Failure.missingPage }
        return try imageRequest(first, originHost: originHost)
    }

    static func imageRequests(_ data: Data, originHost: String = host) throws -> [HTTPRequest] {
        return try imageEntries(data).map { try imageRequest($0, originHost: originHost) }
    }

    private static func imageEntries(_ data: Data) throws -> [ImagePayload.Image] {
        guard let payload = try? JSONDecoder().decode(ImagePayload.self, from: data),
              !payload.images.isEmpty else { throw Failure.missingPage }
        return payload.images
    }

    private static func imageRequest(_ image: ImagePayload.Image, originHost: String) throws -> HTTPRequest {
        guard publicHosts.contains(originHost) else { throw Failure.imageOutsideSource }
        guard let address = image.url?.mangaDotTestText,
              let origin = URL(string: "https://\(originHost)/"),
              let url = URL(string: address, relativeTo: origin)?.absoluteURL else {
            throw Failure.missingPage
        }
        let mediaHost = url.host?.lowercased() ?? ""
        guard url.scheme?.lowercased() == "https",
              mediaHost == originHost || mediaHost.hasSuffix("." + originHost),
              url.port == nil || url.port == 443,
              url.user == nil, url.password == nil else {
            throw Failure.imageOutsideSource
        }
        return HTTPRequest(url: url.absoluteString, headers: ["Accept": "image/*"])
    }

    static func failureDetails(_ response: HTTPResponse) -> String? {
        guard !(200..<300).contains(response.statusCode) else { return nil }

        var details: [String] = []
        let contentType = response.headers.first {
            $0.key.caseInsensitiveCompare("content-type") == .orderedSame
        }?.value.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased()
        if let contentType = contentType,
           contentType.range(of: "^[a-z0-9.+-]{1,24}/[a-z0-9.+-]{1,32}$", options: .regularExpression) != nil {
            details.append(contentType)
        }

        if let problem = try? JSONDecoder().decode(Problem.self, from: response.data),
           let code = problem.code?.lowercased(),
           code.range(of: "^[a-z]{2,16}(_[a-z]{2,16}){1,3}$", options: .regularExpression) != nil {
            details.append("código " + code)
        }
        return details.joined(separator: " · ").mangaDotTestText
    }

    static func responseSummary(_ response: HTTPResponse) -> String {
        let status = "HTTP \(response.statusCode)"
        let challenge = response.headers.first { $0.key.caseInsensitiveCompare("cf-mitigated") == .orderedSame }
        if challenge?.value.lowercased() == "challenge" {
            return status + " · verificação do site"
        }

        let explanations = [
            "auth_required": "autenticação exigida",
            "unauthorized": "autenticação exigida",
            "forbidden": "acesso recusado pelo site",
            "access_denied": "acesso recusado pelo site",
            "rate_limited": "limite de consultas atingido"
        ]
        if !(200..<300).contains(response.statusCode),
           let problem = try? JSONDecoder().decode(Problem.self, from: response.data),
           let code = problem.code?.lowercased(), let label = explanations[code] {
            return status + " · " + label
        }
        switch response.statusCode {
        case 401: return status + " · autenticação exigida"
        case 403: return status + " · acesso recusado pelo site"
        case 429: return status + " · limite de consultas atingido"
        default: return status
        }
    }
}

private extension String {
    var mangaDotTestText: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
