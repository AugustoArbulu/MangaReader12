import Foundation

@main
struct MangaDexHTTPSTests {
    static func main() throws {
        if CommandLine.arguments.contains("--live-ping") {
            try livePing()
        } else {
            try decodeFixtures()
            checkScope()
            print("MangaDex public HTTPS: response framing and host restrictions passed")
        }
    }

    static func decodeFixtures() throws {
        var fixed = MangaDexHTTPResponseDecoder(limit: 32)
        let first = try fixed.take(Data("HTTP/1.1 200 OK\r\nContent-Len".utf8), eof: false)
        precondition(first == nil)
        let fixedResponse = try fixed.take(Data("gth: 4\r\n\r\npong".utf8), eof: false)
        precondition(fixedResponse?.code == 200 && fixedResponse?.body == Data("pong".utf8))

        let chunks = "HTTP/1.1 103 Early Hints\r\n\r\nHTTP/1.1 200 OK\r\n" +
            "Transfer-Encoding: chunked\r\n\r\n2;fixture=1\r\npo\r\n2\r\nng\r\n0\r\nX-Test: yes\r\n\r\n"
        var chunked = MangaDexHTTPResponseDecoder(limit: 32)
        var decoded: MangaDexHTTPResponseDecoder.Response?
        for byte in chunks.utf8 {
            decoded = try chunked.take(Data([byte]), eof: false)
        }
        precondition(decoded?.body == Data("pong".utf8))

        var closeDelimited = MangaDexHTTPResponseDecoder(limit: 32)
        let eof = try closeDelimited.take(Data("HTTP/1.1 403 Forbidden\r\n\r\nblocked".utf8), eof: true)
        precondition(eof?.code == 403 && eof?.body == Data("blocked".utf8))

        let badResponses = [
            "HTTP/1.1 200 OK\r\nContent-Length: 30\r\n\r\n",
            "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\na",
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 0\r\n\r\n0\r\n\r\n",
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n",
            "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\n\r\nabc"
        ]
        for raw in badResponses {
            var invalid = MangaDexHTTPResponseDecoder(limit: 10)
            do {
                _ = try invalid.take(Data(raw.utf8), eof: true)
                preconditionFailure("Invalid message was accepted")
            } catch is HTTPClientError {}
        }
    }

    static func checkScope() {
        let policy = HTTPPolicy(allowedDomains: ["mangadex.org", "mangadex.network", "example.org"])
        let valid = HTTPRequest(url: "https://api.mangadex.org/ping")
        precondition(MangaDexPublicHTTPS.isPublicRequest(valid, policy: policy))
        for request in [
            HTTPRequest(url: "http://api.mangadex.org/ping"),
            HTTPRequest(url: "https://api.mangadex.org:444/ping"),
            HTTPRequest(url: "https://api.mangadex.org.example.org/ping"),
            HTTPRequest(url: "https://user@api.mangadex.org/ping"),
            HTTPRequest(url: valid.url, headers: ["Cookie": "test=1"]),
            HTTPRequest(method: "POST", url: valid.url)
        ] {
            precondition(!MangaDexPublicHTTPS.isPublicRequest(request, policy: policy))
        }
        let cdn = HTTPRequest(url: "https://fixture.mangadex.network/data-saver/fixture/page.png")
        precondition(MangaDexPublicHTTPS.isPublicRequest(cdn, policy: policy))
        precondition(!MangaDexPublicHTTPS.isPublicRequest(cdn, policy: HTTPPolicy(allowedDomains: ["api.mangadex.org"])))
    }

    static func livePing() throws {
        let done = DispatchSemaphore(value: 0)
        var outcome: Result<HTTPResponse, Error>?
        MangaDexPublicHTTPS.send(HTTPRequest(url: MangaDexPublicHTTPS.pingURL), policy: HTTPPolicy(
            allowedDomains: ["api.mangadex.org"], timeout: 10, maxRedirects: 0, maxResponseBytes: 64 * 1024
        )) { result in
            outcome = result
            done.signal()
        }
        guard done.wait(timeout: .now() + 15) == .success, let outcome = outcome else {
            throw HTTPClientError.timedOut
        }
        let response = try outcome.get()
        let text = String(data: response.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        print("MangaDex live macOS: HTTP \(response.statusCode), pong=\(text?.lowercased() == "pong")")
        guard response.statusCode == 200, text?.lowercased() == "pong" else {
            throw HTTPClientError.invalidResponse
        }
    }
}
