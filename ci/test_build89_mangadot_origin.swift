import Foundation

@main
struct MangaDotSourceTestChecks {
    typealias Probe = MangaDotSourceTest

    static func main() throws {
        let search = try Probe.searchRequest(" Sinais & histórias? ")
        let parts = URLComponents(string: search.url)
        precondition(search.method == "GET" && search.headers == ["Accept": "application/json"])
        precondition(parts?.host == "mangadot.net" && parts?.path == "/api/search")
        precondition(parts?.queryItems?.first?.value == "Sinais & histórias?")
        precondition(parts?.queryItems?.contains(URLQueryItem(name: "adult", value: "0")) == true)

        for key in ["manga_list", "mangaList", "results"] {
            let data = Data("""
            {"\(key)":[{"manga_id":101,"title":"Work A"},{"id":102,"title":"Work B"},{"id":101,"title":"Duplicate"}]}
            """.utf8)
            let works = try Probe.decodeWorks(data)
            precondition(works.map(\.id) == [101, 102] && works.map(\.title) == ["Work A", "Work B"])
            let request = try Probe.chaptersRequest(works[0])
            precondition(request.url == "https://mangadot.net/api/manga/101/chapters/list")
        }
        precondition((try? Probe.decodeWorks(Data("{\"status\":200}".utf8))) == nil)

        let chapterData = Data("""
        [
          {"id":12,"chapter_number":1.5,"groups":[{"name":"Team A"},{"name":"team a"},{"name":"Team B"}],
           "chapter_title":" an extra ","language":"en","source":"user"},
          {"id":13,"chapter_number":1.5,"group_name":" No Group ","scanlator_name":" Team C ","source":"catalogue"},
          {"id":14,"chapter_number":null,"chapter_title":" Extra ","groups":[]}
        ]
        """.utf8)
        let chapters = try Probe.decodeChapters(chapterData)
        precondition(chapters.count == 3 && chapters[0].groups == ["Team A", "Team B"])
        precondition(chapters[1].groups == ["Team C"] && chapters[2].groups.isEmpty)
        precondition(chapters[0].displayTitle == "Capítulo 1.5 · an extra")
        precondition(chapters[0].subtitle == "Team A, Team B · en")
        precondition(chapters[2].displayTitle == "Extra")
        let upload = try Probe.pagesRequest(chapters[0])
        let regular = try Probe.pagesRequest(chapters[1])
        let unmarked = try Probe.pagesRequest(chapters[2])
        precondition(upload.url.hasSuffix("/api/uploads/12/images"))
        precondition(regular.url.hasSuffix("/api/chapters/13/images"))
        precondition(unmarked.url.hasSuffix("/api/uploads/14/images"))

        let sameNumberedID = try Probe.decodeChapters(Data("""
        [
          {"id":12,"chapter_number":1,"source":"user"},
          {"id":12,"chapter_number":2,"source":"catalogue"},
          {"id":12,"chapter_number":3,"source":"user"}
        ]
        """.utf8))
        precondition(sameNumberedID.map(\.readingID) == ["uploads:12", "chapters:12"])
        precondition(sameNumberedID.map(\.number) == [1, 2])

        let fromUser = Probe.chapter(fromPublicLink: " https://mangadot.net/chapter/12?source=user&ignored=1 ")
        let fromCatalogue = Probe.chapter(fromPublicLink: "https://mangadot.to/chapter/13")
        precondition(fromUser?.id == 12 && fromUser?.publicLink == "https://mangadot.net/chapter/12?source=user")
        precondition(fromCatalogue?.id == 13 && fromCatalogue?.routeKind == "chapters")
        precondition(fromCatalogue?.publicLink == "https://mangadot.to/chapter/13")
        let fromExactOrigin = Probe.chapter(fromPublicLink: "https://mangadot.to/chapter/3591939?source=user")!
        let exactRequest = try Probe.pagesRequest(fromExactOrigin)
        precondition(fromExactOrigin.publicLink == "https://mangadot.to/chapter/3591939?source=user")
        precondition(exactRequest.url == "https://mangadot.to/api/uploads/3591939/images")
        precondition(Probe.chapter(fromPublicLink: "https://mangadot.net.example/chapter/12") == nil)
        precondition(Probe.chapter(fromPublicLink: "https://mangadot.net/manga/12") == nil)
        precondition((try? Probe.searchRequest("https://example.org/chapter/DS")) == nil)

        let imageData = Data("""
        {"images":[{"url":"/page/first.webp"},{"url":"https://mangadot.net/page/second.webp"}]}
        """.utf8)
        let image = try Probe.firstImageRequest(imageData)
        precondition(image.url == "https://mangadot.net/page/first.webp" && image.headers == ["Accept": "image/*"])
        let imageOnSelectedOrigin = try Probe.firstImageRequest(imageData, originHost: fromExactOrigin.originHost)
        precondition(imageOnSelectedOrigin.url == "https://mangadot.to/page/first.webp")
        for invalid in ["http://mangadot.net/a", "https://mangadot.net.example/a", "//example.org/a"] {
            let payload = Data("{\"images\":[{\"url\":\"\(invalid)\"}]}".utf8)
            precondition((try? Probe.firstImageRequest(payload)) == nil)
        }
        precondition((try? Probe.firstImageRequest(Data("{\"images\":[]}".utf8))) == nil)

        let fullChapter = Data("""
        {"images":[{"url":"/page/2.webp"},{"url":"https://cdn.mangadot.to/page/1.webp"},
                   {"url":"/page/2.webp"}]}
        """.utf8)
        let requests = try Probe.imageRequests(fullChapter, originHost: "mangadot.to")
        precondition(requests.map(\.url) == [
            "https://mangadot.to/page/2.webp", "https://cdn.mangadot.to/page/1.webp",
            "https://mangadot.to/page/2.webp"
        ])
        precondition(requests.allSatisfy { $0.method == "GET" && $0.headers == ["Accept": "image/*"] })

        let badPages = [
            #"{"images":[]}"#,
            #"{"images":[{"url":"/good.webp"},{"url":null}]}"#,
            #"{"images":[{"url":"/good.webp"},{"url":"  "}]}"#,
            #"{"images":[{"url":"/good.webp"},{"url":"https://mangadot.net.example/foreign.webp"}]}"#,
            #"{"images":[{"url":"/good.webp"},{"url":"https://mangadot.net:444/foreign.webp"}]}"#,
            #"{"images":[{"url":"/good.webp"},{"url":"https://user@mangadot.net/foreign.webp"}]}"#
        ]
        for payload in badPages {
            precondition((try? Probe.imageRequests(Data(payload.utf8))) == nil)
        }
        precondition((try? Probe.imageRequests(fullChapter, originHost: "example.org")) == nil)

        let forbidden = HTTPResponse(
            statusCode: 403, headers: ["Content-Type": "application/json"],
            data: Data("{\"code\":\"forbidden\",\"details\":\"irrelevant-body\"}".utf8), finalURL: search.url
        )
        precondition(Probe.responseSummary(forbidden) == "HTTP 403 · acesso recusado pelo site")
        let challenge = HTTPResponse(
            statusCode: 403, headers: ["Cf-Mitigated": "challenge"], data: Data(), finalURL: search.url
        )
        precondition(Probe.responseSummary(challenge) == "HTTP 403 · verificação do site")
        let limited = HTTPResponse(statusCode: 429, headers: [:], data: Data(), finalURL: search.url)
        precondition(Probe.responseSummary(limited) == "HTTP 429 · limite de consultas atingido")
        let problem = HTTPResponse(
            statusCode: 403, headers: ["Content-Type": "application/problem+json; charset=utf-8"],
            data: Data(#"{"code":"reading_not_allowed","detail":"ignored detail"}"#.utf8), finalURL: search.url
        )
        precondition(Probe.failureDetails(problem) == "application/problem+json · código reading_not_allowed")
        let rejected = HTTPResponse(
            statusCode: 403, headers: [:], data: Data(#"{"code":"https://example.org/opaque"}"#.utf8),
            finalURL: search.url
        )
        precondition(Probe.failureDetails(rejected) == nil)
        print("MangaDot source tests passed: chapter routes and complete ordered page lists")
    }
}
