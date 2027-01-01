import Foundation

@main
struct MangaDexTagTests {
    private static let api = "https://api.mangadex.org"
    private static let romance = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"

    static func main() throws {
        if CommandLine.arguments.contains("--live") {
            try verifyLiveTagsAndCatalogue()
        } else {
            try verifyFixtures()
            print("MangaDex tags: catalogue decoding, selection, language composition and request scope passed")
        }
    }

    private static func verifyFixtures() throws {
        let actionID = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        let json = """
        {"result":"ok","data":[
          {"id":"\(actionID)","type":"tag","attributes":{"name":{"en":"Action","pt-br":"Ação"},"group":"genre"}},
          {"id":"\(romance)","type":"tag","attributes":{"name":{"en":"Romance"},"group":"genre"}},
          {"id":"invalid","type":"tag","attributes":{"name":{"en":"Invalid"},"group":"theme"}}
        ]}
        """
        let catalog = try MangaDexTagCatalogue.decode(Data(json.utf8))
        precondition(catalog.tags.count == 2)
        precondition(catalog.matching("acao").first?.term == "tag:" + actionID)
        precondition(catalog.matching("action").first?.name == "Ação")
        precondition(catalog.label(for: "tag:" + romance) == "Romance")
        let tags = MangaDexTagSelection(included: ["tag:" + actionID, actionID, romance, "unknown"],
                                        excluded: [romance.uppercased()])
        precondition(tags.included == [actionID] && tags.excluded == [romance] && tags.count == 2)
        let full = MangaDexTagSelection(included: (0..<16).map {
            String(format: "00000000-0000-0000-0000-%012d", $0)
        })
        precondition(full.count == MangaDexTagSelection.maximumCount)
        let origin = api + "/manga?title=A%2BB&offset=20&includedTags%5B%5D=" + romance +
            "&includes%5B%5D=cover_art&includedTagsMode=OR"
        let request = tags.apply(to: MangaDexChapterLanguage.brazilianPortuguese.apply(
            to: HTTPRequest(url: origin, headers: ["Accept":"application/json"])
        ))
        let query = URLComponents(string: request.url)?.queryItems ?? []
        func values(_ key: String) -> [String] { return query.filter { $0.name == key }.compactMap(\.value) }
        precondition(values("availableTranslatedLanguage[]") == ["pt-br"])
        precondition(values("includedTags[]") == [actionID] && values("excludedTags[]") == [romance])
        precondition(values("includedTagsMode") == ["AND"] && values("excludedTagsMode") == ["OR"])
        precondition(values("offset") == ["20"] && request.url.contains("title=A%2BB"))
        precondition(request.headers["Accept"] == "application/json")
        for raw in [api + "/manga/tag", api + "/manga/" + actionID + "/feed",
                    api + "/at-home/server/" + actionID, "https://example.org/manga"] {
            precondition(tags.apply(to: HTTPRequest(url: raw)).url == raw)
        }
        precondition(tags.apply(to: HTTPRequest(method: "POST", url: origin)).url == origin)
    }

    private static func verifyLiveTagsAndCatalogue() throws {
        let catalog = try MangaDexTagCatalogue.decode(get(HTTPRequest(url: api + "/manga/tag")).data)
        guard let wanted = catalog.tags.first(where: { $0.englishName == "Action" }),
              let unwanted = catalog.tags.first(where: { $0.englishName == "Romance" }) else {
            throw MangaDexTagCatalogue.CatalogueError.invalidCatalogue
        }
        let selection = MangaDexTagSelection(included: [wanted.id], excluded: [unwanted.id])
        let request = selection.apply(to: MangaDexChapterLanguage.brazilianPortuguese.apply(to: HTTPRequest(
            url: api + "/manga?limit=3&hasAvailableChapters=true&contentRating%5B%5D=safe"
        )))
        struct ResultList: Decodable {
            struct Work: Decodable {
                struct Attributes: Decodable {
                    struct Tag: Decodable { let id: String }
                    let tags: [Tag]
                    let availableTranslatedLanguages: [String]
                }
                let attributes: Attributes
            }
            let data: [Work]
        }
        let works = try JSONDecoder().decode(ResultList.self, from: get(request).data).data
        guard !works.isEmpty, works.allSatisfy({
            let tags = Set($0.attributes.tags.map { $0.id.lowercased() })
            return tags.contains(wanted.id) && !tags.contains(unwanted.id) &&
                $0.attributes.availableTranslatedLanguages.contains("pt-br")
        }) else { throw MangaDexTagCatalogue.CatalogueError.invalidCatalogue }
        print("MangaDex live macOS: official tags and PT-BR catalogue matched inclusion and exclusion")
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
        guard response.statusCode == 200 else { throw MangaDexTagCatalogue.CatalogueError.status(response.statusCode) }
        return response
    }
}
