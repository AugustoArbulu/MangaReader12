import Foundation

enum MangaDotSourceTest {
    static let host = "mangadot.net"
    static let sampleTitle = "The Count's Secret Maid"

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

        var displayTitle: String {
            let prefix = number.map { "Capítulo " + String(format: "%g", $0) }
            return [prefix, title].compactMap { $0 }.joined(separator: " · ").mangaDotTestText
                ?? "Capítulo"
        }

        var subtitle: String {
            let credit = groups.isEmpty ? "Grupo não informado" : groups.joined(separator: ", ")
            return [credit, language].compactMap { $0 }.joined(separator: " · ")
        }
    }

    enum Failure: Error, LocalizedError {
        case emptySearch
        case invalidURL
        case unexpectedCatalogue
        case unexpectedChapters
        case missingPage
        case imageOutsideSource

        var errorDescription: String? {
            switch self {
            case .emptySearch: return "Digite o título de uma obra."
            case .invalidURL: return "O endereço da consulta é inválido."
            case .unexpectedCatalogue: return "A resposta veio em um formato diferente do catálogo esperado."
            case .unexpectedChapters: return "A resposta veio em um formato diferente da lista de capítulos esperada."
            case .missingPage: return "A resposta não informou o endereço da primeira página."
            case .imageOutsideSource: return "A primeira página aponta para outro domínio."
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

    static func searchRequest(_ query: String) throws -> HTTPRequest {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !search.isEmpty else { throw Failure.emptySearch }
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
        let collection = chapter.isUserUpload ? "uploads" : "chapters"
        return try jsonRequest("/api/\(collection)/\(chapter.id)/images")
    }

    private static func jsonRequest(_ path: String, query: [URLQueryItem] = []) throws -> HTTPRequest {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = host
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
        var seen = Set<Int>()
        return entries.compactMap { entry in
            guard entry.id > 0, seen.insert(entry.id).inserted else { return nil }
            let credits = (entry.groups ?? []).compactMap { $0.name?.mangaDotTestText }
            let fallback = [entry.mainGroup, entry.scanlator].compactMap { $0?.mangaDotTestText }
            var seenCredits = Set<String>()
            let names = (credits.isEmpty ? fallback : credits).filter {
                let key = $0.lowercased()
                return key != "no group" && seenCredits.insert(key).inserted
            }
            return Chapter(
                id: entry.id, number: entry.number, title: entry.title?.mangaDotTestText,
                language: entry.language?.mangaDotTestText, groups: names,
                isUserUpload: entry.source == nil || entry.source == "user"
            )
        }
    }

    static func firstImageRequest(_ data: Data) throws -> HTTPRequest {
        guard let payload = try? JSONDecoder().decode(ImagePayload.self, from: data),
              let first = payload.images.first?.url?.mangaDotTestText,
              let origin = URL(string: "https://\(host)/"),
              let url = URL(string: first, relativeTo: origin)?.absoluteURL else {
            throw Failure.missingPage
        }
        let mediaHost = url.host?.lowercased() ?? ""
        guard url.scheme?.lowercased() == "https",
              mediaHost == host || mediaHost.hasSuffix("." + host),
              url.user == nil, url.password == nil else {
            throw Failure.imageOutsideSource
        }
        return HTTPRequest(url: url.absoluteString, headers: ["Accept": "image/*"])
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
