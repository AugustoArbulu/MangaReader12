import Foundation

@main
struct MangaDexCatalogueFilterTests {
    private static let origin = "https://api.mangadex.org"

    static func main() throws {
        if CommandLine.arguments.contains("--live") {
            try verifyLiveCatalogue()
        } else {
            verifyComposition()
            verifyDefaultsAndScope()
            print("MangaDex catalogue filters: type, rating, status and sort compose with tags and language")
        }
    }

    private static func verifyComposition() {
        let id = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        let request = HTTPRequest(url: origin +
            "/manga?title=A%2BB&offset=20&contentRating%5B%5D=safe&order%5Btitle%5D=asc")
        let withLanguage = MangaDexChapterLanguage.brazilianPortuguese.apply(to: request)
        let withTags = MangaDexTagSelection(included: [id]).apply(to: withLanguage)
        let filters = MangaDexCatalogueFilters(
            types: [.manhwa, .manhua], statuses: [.ongoing],
            ratings: [.erotica, .pornographic], sort: .latestUploadedChapter, direction: .descending
        )
        let complete = filters.apply(to: withTags)
        precondition(values("originalLanguage[]", in: complete.url) == ["ko", "zh", "zh-hk"])
        precondition(values("contentRating[]", in: complete.url) == ["erotica", "pornographic"])
        precondition(values("status[]", in: complete.url) == ["ongoing"])
        precondition(values("order[latestUploadedChapter]", in: complete.url) == ["desc"])
        precondition(values("order[title]", in: complete.url).isEmpty)
        precondition(values("availableTranslatedLanguage[]", in: complete.url) == ["pt-br"])
        precondition(values("includedTags[]", in: complete.url) == [id])
        precondition(values("offset", in: complete.url) == ["20"] && complete.url.contains("title=A%2BB"))
    }

    private static func verifyDefaultsAndScope() {
        let catalogue = HTTPRequest(url: origin + "/manga?order%5BfollowedCount%5D=desc")
        let standard = MangaDexCatalogueFilters().apply(to: catalogue)
        precondition(values("contentRating[]", in: standard.url) == ["safe", "suggestive"])
        precondition(values("order[followedCount]", in: standard.url) == ["desc"])
        precondition(values("originalLanguage[]", in: standard.url).isEmpty)
        let empty = MangaDexCatalogueFilters(ratings: [], sort: .title).apply(to: catalogue)
        precondition(values("contentRating[]", in: empty.url) == ["safe", "suggestive"])
        precondition(values("order[title]", in: empty.url) == ["asc"])
        for request in [
            HTTPRequest(url: origin + "/manga/tag"),
            HTTPRequest(url: origin + "/manga/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa/feed"),
            HTTPRequest(url: origin + "/at-home/server/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"),
            HTTPRequest(method: "POST", url: origin + "/manga"),
            HTTPRequest(url: "https://example.org/manga")
        ] {
            precondition(MangaDexCatalogueFilters(types: [.manhwa]).apply(to: request).url == request.url)
        }
    }

    private static func values(_ key: String, in url: String) -> [String] {
        return URLComponents(string: url)?.queryItems?.filter { $0.name == key }.compactMap(\.value) ?? []
    }

    private static func verifyLiveCatalogue() throws {
        let request = HTTPRequest(url: origin + "/manga?limit=2&hasAvailableChapters=true")
        let kr = MangaDexCatalogueFilters(types: [.manhwa], ratings: [.safe])
            .apply(to: MangaDexChapterLanguage.brazilianPortuguese.apply(to: request))
        let adult = MangaDexCatalogueFilters(ratings: [.erotica, .pornographic]).apply(to: request)
        let krWorks = try get(kr)
        let adultWorks = try get(adult)
        guard !krWorks.isEmpty, krWorks.allSatisfy({
            $0.originalLanguage == "ko" && $0.contentRating == "safe" &&
                $0.availableTranslatedLanguages.contains("pt-br")
        }), !adultWorks.isEmpty, adultWorks.allSatisfy({
            ["erotica", "pornographic"].contains($0.contentRating)
        }) else { throw MangaDexTagCatalogue.CatalogueError.invalidCatalogue }
        print("MangaDex live macOS: manhwa PT-BR and adult rating both matched metadata filters")
    }

    private struct Attributes: Decodable {
        let originalLanguage: String
        let contentRating: String
        let availableTranslatedLanguages: [String]
    }

    private struct WorkList: Decodable {
        struct Work: Decodable { let attributes: Attributes }
        let data: [Work]
    }

    private static func get(_ request: HTTPRequest) throws -> [Attributes] {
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
        guard response.statusCode == 200 else { throw MangaDexTagCatalogue.CatalogueError.status(response.statusCode) }
        return try JSONDecoder().decode(WorkList.self, from: response.data).data.map(\.attributes)
    }
}
