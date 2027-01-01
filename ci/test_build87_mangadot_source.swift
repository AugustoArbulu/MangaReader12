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

        let imageData = Data("""
        {"images":[{"url":"/page/first.webp"},{"url":"https://mangadot.net/page/second.webp"}]}
        """.utf8)
        let image = try Probe.firstImageRequest(imageData)
        precondition(image.url == "https://mangadot.net/page/first.webp" && image.headers == ["Accept": "image/*"])
        for invalid in ["http://mangadot.net/a", "https://mangadot.net.example/a", "//example.org/a"] {
            let payload = Data("{\"images\":[{\"url\":\"\(invalid)\"}]}".utf8)
            precondition((try? Probe.firstImageRequest(payload)) == nil)
        }
        precondition((try? Probe.firstImageRequest(Data("{\"images\":[]}".utf8))) == nil)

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
        print("MangaDot source test passed: public routes, catalogue aliases, scan credits, first image, and safe HTTP summaries")
    }
}
