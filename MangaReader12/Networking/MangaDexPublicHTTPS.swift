import Foundation
import Network
import Security

// Read-only transport for the public MangaDex API and its own image hosts.
// Both transports use hostname validation and the platform's trust store.
enum MangaDexPublicHTTPS {
    static let sourceID = "org.mangareader12.mangadex"
    static let pingURL = "https://api.mangadex.org/ping"

    private static let queue = DispatchQueue(label: "com.mangareader12.mangadex-https")

    static func isPublicRequest(_ request: HTTPRequest, policy: HTTPPolicy) -> Bool {
        guard request.method.uppercased() == "GET", request.body == nil,
              request.headers.keys.allSatisfy({ ["accept", "user-agent"].contains($0.lowercased()) }),
              let url = try? policy.validatedURL(request.url) else { return false }
        return permits(url)
    }

    private static func permits(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.port == nil || url.port == 443,
              url.user == nil, url.password == nil, url.fragment == nil,
              let host = url.host?.lowercased() else { return false }
        return host == "api.mangadex.org" || host == "uploads.mangadex.org" ||
            host == "mangadex.network" || host.hasSuffix(".mangadex.network")
    }

    static func send(
        _ request: HTTPRequest, policy: HTTPPolicy,
        completion: @escaping (Result<HTTPResponse, Error>) -> Void
    ) {
        guard isPublicRequest(request, policy: policy), let url = URL(string: request.url) else {
            completion(.failure(HTTPClientError.invalidURL))
            return
        }
        let deadline = DispatchTime.now() + min(policy.timeout, 12)
        fetch(url, headers: request.headers, policy: policy, deadline: deadline, redirects: 0, completion: completion)
    }

    private static func fetch(
        _ url: URL, headers: [String: String], policy: HTTPPolicy, deadline: DispatchTime,
        redirects: Int, completion: @escaping (Result<HTTPResponse, Error>) -> Void
    ) {
        guard permits(url), policy.isURLAllowed(url),
              let host = url.host, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let request = requestBytes(parts, host: host, headers: headers, userAgent: policy.userAgent) else {
            completion(.failure(HTTPClientError.invalidURL))
            return
        }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, host)
        // These Security APIs are available on the iOS 12 deployment target.
        sec_protocol_options_set_tls_min_version(tls.securityProtocolOptions, .tlsProtocol12)
        sec_protocol_options_add_tls_ciphersuite_group(tls.securityProtocolOptions, .ATS)
        sec_protocol_options_set_peer_authentication_required(tls.securityProtocolOptions, true)
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
        let connection = NWConnection(
            host: NWEndpoint.Host(host), port: .https,
            using: NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        )
        let exchange = Exchange(connection: connection, url: url, request: request, limit: policy.maxResponseBytes)
        exchange.start(on: queue, deadline: deadline) { result in
            guard case .success(let response) = result,
                  [301, 302, 303, 307, 308].contains(response.statusCode) else {
                completion(result)
                return
            }
            guard redirects < min(3, policy.maxRedirects) else {
                completion(.failure(HTTPClientError.tooManyRedirects))
                return
            }
            guard let location = response.headers["location"],
                  let next = URL(string: location, relativeTo: url)?.absoluteURL,
                  permits(next), policy.isURLAllowed(next) else {
                completion(.failure(HTTPClientError.invalidResponse))
                return
            }
            fetch(next, headers: headers, policy: policy, deadline: deadline,
                  redirects: redirects + 1, completion: completion)
        }
    }

    private static func requestBytes(
        _ url: URLComponents, host: String, headers: [String: String], userAgent: String
    ) -> Data? {
        let path = url.percentEncodedPath.isEmpty ? "/" : url.percentEncodedPath
        let target = path + (url.percentEncodedQuery.map { "?" + $0 } ?? "")
        let values = [host, target, userAgent] + Array(headers.values)
        guard values.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 8192 &&
            $0.utf8.allSatisfy { (32...126).contains($0) } }) else { return nil }
        let suppliedAgent = headers.first { $0.key.lowercased() == "user-agent" }?.value
        let accept = headers.first { $0.key.lowercased() == "accept" }?.value ?? "*/*"
        return Data(
            ("GET \(target) HTTP/1.1\r\nHost: \(host)\r\n" +
             "Accept: \(accept)\r\nAccept-Encoding: identity\r\n" +
             "User-Agent: \(suppliedAgent ?? userAgent)\r\nConnection: close\r\n\r\n").utf8
        )
    }

    private final class Exchange {
        let connection: NWConnection
        let url: URL
        let request: Data
        var decoder: MangaDexHTTPResponseDecoder
        var completion: ((Result<HTTPResponse, Error>) -> Void)?
        var started = false

        init(connection: NWConnection, url: URL, request: Data, limit: Int) {
            self.connection = connection
            self.url = url
            self.request = request
            self.decoder = MangaDexHTTPResponseDecoder(limit: limit)
        }

        func start(on queue: DispatchQueue, deadline: DispatchTime,
                   completion: @escaping (Result<HTTPResponse, Error>) -> Void) {
            self.completion = completion
            connection.stateUpdateHandler = { [self] state in
                switch state {
                case .ready where !started:
                    started = true
                    connection.send(content: request, completion: .contentProcessed { [self] error in
                        if let error = error { finish(.failure(error)) } else { receive() }
                    })
                case .failed(let error): finish(.failure(error))
                case .cancelled: finish(.failure(HTTPClientError.cancelled))
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: deadline) { [weak self] in
                self?.finish(.failure(HTTPClientError.timedOut))
            }
        }

        private func receive() {
            guard completion != nil else { return }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
                [self] data, _, complete, error in
                guard completion != nil else { return }
                do {
                    if let decoded = try decoder.take(data ?? Data(), eof: complete && error == nil) {
                        finish(.success(HTTPResponse(statusCode: decoded.code, headers: decoded.headers,
                                                     data: decoded.body, finalURL: url.absoluteString)))
                    } else if let error = error {
                        finish(.failure(error))
                    } else {
                        receive()
                    }
                } catch {
                    finish(.failure(error))
                }
            }
        }

        private func finish(_ result: Result<HTTPResponse, Error>) {
            guard let completion = completion else { return }
            self.completion = nil
            connection.stateUpdateHandler = nil
            connection.cancel()
            completion(result)
        }
    }
}

extension HTTPClient {
    // A usable HTTP response (including 403 and 429) always wins. Retry
    // only the same public MangaDex request after the observed SSL error.
    func sendReadingRequest(
        _ request: HTTPRequest, mangaDexCompatibility: Bool,
        completion: @escaping (Result<HTTPResponse, Error>) -> Void
    ) {
        send(request) { [policy] result in
            if mangaDexCompatibility,
               case .failure(let error) = result,
               let transport = error as? HTTPClientError,
               case .transport(let code, _) = transport, code == -1200,
               MangaDexPublicHTTPS.isPublicRequest(request, policy: policy) {
                MangaDexPublicHTTPS.send(request, policy: policy, completion: completion)
            } else {
                completion(result)
            }
        }
    }
}
