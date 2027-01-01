import Foundation

@main
struct MangaDexLanguageTests {
    private static let origin = "https://api.mangadex.org"
    private static let id = "e32125df-1060-4fc6-9ebf-1f666a9e3cda"

    static func main() throws {
        if CommandLine.arguments.contains("--live") {
            try verifyLiveCatalogueAndFeed()
        } else {
            verifyQueryChanges()
            verifyScope()
            print("MangaDex chapter language: search, chapter feed, encoding and request scope passed")
        }
    }

    private static func verifyQueryChanges() {
        let raw = origin + "/manga?title=C%2B%2B%20%26%20caf%C3%A9&offset=20&includes%5B%5D=cover_art"
        let search = MangaDexChapterLanguage.brazilianPortuguese.apply(
            to: HTTPRequest(url: raw, headers: ["Accept": "application/json"])
        )
        precondition(search.url == raw + "&availableTranslatedLanguage%5B%5D=pt-br")
        precondition(search.headers["Accept"] == "application/json")

        let path = origin + "/manga/" + id + "/feed"
        let unfiltered = HTTPRequest(url: path + "?limit=100&translatedLanguage%5B%5D=en&order%5Bchapter%5D=desc")
        let filtered = MangaDexChapterLanguage.brazilianPortuguese.apply(to: unfiltered)
        let backToEnglish = MangaDexChapterLanguage.english.apply(to: filtered)
        precondition(values("translatedLanguage[]", in: filtered.url) == ["pt-br"])
        precondition(values("translatedLanguage[]", in: backToEnglish.url) == ["en"])
        precondition(values("limit", in: filtered.url) == ["100"] &&
                     values("order[chapter]", in: filtered.url) == ["desc"])

        let duplicates = HTTPRequest(
            url: origin + "/manga/?availableTranslatedLanguage%5B%5D=en&availableTranslatedLanguage=pt-br"
        )
        let plainCatalogue = HTTPRequest(url: origin + "/manga")
        precondition(values("availableTranslatedLanguage[]", in:
            MangaDexChapterLanguage.english.apply(to: plainCatalogue).url) == ["en"])
        precondition(MangaDexChapterLanguage.english.apply(to: duplicates).url == duplicates.url)
    }

    private static func verifyScope() {
        for request in [
            HTTPRequest(url: origin + "/manga/" + id),
            HTTPRequest(url: origin + "/at-home/server/" + id),
            HTTPRequest(url: origin + "/manga/not-an-id/feed?foo=bar"),
            HTTPRequest(method: "POST", url: origin + "/manga"),
            HTTPRequest(url: "https://api.mangadex.org.example.com/manga"),
            HTTPRequest(url: "http://api.mangadex.org/manga")
        ] {
            precondition(MangaDexChapterLanguage.brazilianPortuguese.apply(to: request).url == request.url)
        }
    }

    private static func values(_ key: String, in url: String) -> [String] {
        return URLComponents(string: url)?.queryItems?.filter { $0.name == key }.compactMap(\.value) ?? []
    }

    private static func verifyLiveCatalogueAndFeed() throws {
        struct Record: Decodable {
            let id: String
            let attributes: Attributes
        }
        struct Attributes: Decodable {
            let availableTranslatedLanguages: [String]?
            let translatedLanguage: String?
        }
        struct Response: Decodable { let data: [Record] }

        let language = MangaDexChapterLanguage.brazilianPortuguese
        let catalogue = origin + "/manga?limit=3&hasAvailableChapters=true&contentRating%5B%5D=safe"
        let response = try get(language.apply(to: HTTPRequest(url: catalogue)))
        let titles = try JSONDecoder().decode(Response.self, from: response.data).data
        guard !titles.isEmpty, titles.allSatisfy({
            $0.attributes.availableTranslatedLanguages?.contains(language.rawValue) == true
        }) else { throw HTTPClientError.invalidResponse }

        for title in titles {
            let feed = language.apply(to: HTTPRequest(url: origin + "/manga/" + title.id + "/feed?limit=2"))
            let chapters = try JSONDecoder().decode(Response.self, from: get(feed).data).data
            guard chapters.allSatisfy({ $0.attributes.translatedLanguage == language.rawValue }) else {
                throw HTTPClientError.invalidResponse
            }
            if !chapters.isEmpty {
                print("MangaDex live macOS: public catalogue and chapter feed both matched pt-br")
                return
            }
        }
        throw HTTPClientError.invalidResponse
    }

    private static func get(_ request: HTTPRequest) throws -> HTTPResponse {
        let done = DispatchSemaphore(value: 0)
        var outcome: Result<HTTPResponse, Error>?
        MangaDexPublicHTTPS.send(request, policy: HTTPPolicy(
            allowedDomains: ["api.mangadex.org"], timeout: 10, maxRedirects: 0, maxResponseBytes: 512 * 1024
        )) { result in
            outcome = result
            done.signal()
        }
        guard done.wait(timeout: .now() + 15) == .success, let outcome = outcome else {
            throw HTTPClientError.timedOut
        }
        let response = try outcome.get()
        guard response.statusCode == 200 else { throw HTTPClientError.invalidResponse }
        return response
    }
}
