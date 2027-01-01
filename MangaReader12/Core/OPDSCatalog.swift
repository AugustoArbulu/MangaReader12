import Foundation

struct OPDSCatalog {
    struct Link {
        let href: String
        let relation: String
        let pageCount: Int?
    }

    struct Entry {
        var id = ""
        var title = ""
        var links: [Link] = []

        var stream: Link? {
            return links.first {
                $0.relation == "http://vaemendis.net/opds-pse/stream" &&
                    $0.href.contains("{pageNumber}") && (1...1200).contains($0.pageCount ?? 0)
            }
        }

        var navigation: Link? {
            return links.first { $0.relation == "subsection" || $0.relation == "http://opds-spec.org/sort/new" }
        }
    }

    var title = ""
    var entries: [Entry] = []
    var next: Link?

    enum CatalogError: LocalizedError {
        case invalidAddress, invalidFeed, signIn, status(Int), unsupportedBook

        var errorDescription: String? {
            switch self {
            case .invalidAddress: return "Informe um endereço HTTPS ou um endereço HTTP da sua rede local."
            case .invalidFeed: return "O servidor não retornou um catálogo OPDS 1.2 válido."
            case .signIn: return "O servidor recusou o acesso. Confira o usuário e a senha do Komga."
            case .status(let code): return "O catálogo respondeu com HTTP \(code)."
            case .unsupportedBook: return "Este item não oferece leitura de páginas pelo OPDS."
            }
        }
    }

    static func endpoint(_ address: String) throws -> URL {
        guard var parts = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.fragment == nil,
              parts.scheme?.lowercased() == "https" ||
                  (parts.scheme?.lowercased() == "http" && isLocalHost(host)) else {
            throw CatalogError.invalidAddress
        }
        if !parts.path.contains("/opds/") {
            if parts.path.hasSuffix("/") { parts.path.removeLast() }
            parts.path += "/opds/v1.2/catalog"
        }
        guard let url = parts.url else { throw CatalogError.invalidAddress }
        return url
    }

    private static func isLocalHost(_ host: String) -> Bool {
        if host.lowercased().hasSuffix(".local") { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        guard parts.count == 4, host.split(separator: ".").count == 4 else { return false }
        return parts[0] == 10 || (parts[0] == 172 && (16...31).contains(parts[1])) ||
            (parts[0] == 192 && parts[1] == 168)
    }

    static func policy(for url: URL, maxBytes: Int) -> HTTPPolicy {
        return HTTPPolicy(allowedDomains: [url.host ?? ""], maxRedirects: 0,
                          maxResponseBytes: maxBytes, allowsInsecureHTTP: url.scheme?.lowercased() == "http",
                          exactOrigin: url)
    }

    static func parse(_ data: Data) throws -> OPDSCatalog {
        guard let xml = String(data: data, encoding: .utf8),
              !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY") else { throw CatalogError.invalidFeed }
        let parser = XMLParser(data: Data(xml.utf8))
        let delegate = OPDSAtomReader()
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), delegate.rootIsFeed else { throw CatalogError.invalidFeed }
        return delegate.catalog
    }

    static func pages(
        for link: Link, relativeTo base: URL, policy: HTTPPolicy, headers: [String: String]
    ) throws -> [Page] {
        guard let count = link.pageCount, (1...1200).contains(count),
              link.href.contains("{pageNumber}") else { throw CatalogError.unsupportedBook }
        return try (0..<count).map { index in
            let path = link.href.replacingOccurrences(of: "{pageNumber}", with: String(index))
                .replacingOccurrences(of: "{maxWidth}", with: "1600")
            guard let url = URL(string: path, relativeTo: base)?.absoluteURL else {
                throw CatalogError.unsupportedBook
            }
            _ = try policy.validatedURL(url.absoluteString)
            return Page(index: index, imageUrl: url.absoluteString, headers: headers)
        }
    }
}

private final class OPDSAtomReader: NSObject, XMLParserDelegate {
    var catalog = OPDSCatalog()
    var rootIsFeed = false
    private var entry: OPDSCatalog.Entry?
    private var path: [String] = []

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        let element = Self.localName(name)
        path.append(element)
        if path.count == 1 { rootIsFeed = element == "feed" }
        guard rootIsFeed, path.count <= 32 else { parser.abortParsing(); return }
        if path == ["feed", "entry"] { entry = OPDSCatalog.Entry() }
        guard element == "link", let href = attributes["href"], href.count <= 4096 else { return }
        let link = OPDSCatalog.Link(
            href: href, relation: attributes["rel"] ?? "alternate",
            pageCount: attributes.first(where: { Self.localName($0.key) == "count" }).flatMap { Int($0.value) }
        )
        if path == ["feed", "entry", "link"] { entry?.links.append(link) }
        if path == ["feed", "link"], link.relation == "next" { catalog.next = link }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        switch path {
        case ["feed", "title"]: catalog.title += String(string.prefix(max(0, 200 - catalog.title.count)))
        case ["feed", "entry", "title"]:
            if let title = entry?.title { entry?.title += String(string.prefix(max(0, 200 - title.count))) }
        case ["feed", "entry", "id"]:
            if let id = entry?.id { entry?.id += String(string.prefix(max(0, 1000 - id.count))) }
        default: break
        }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if path == ["feed", "entry"], var item = entry {
            item.title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !item.title.isEmpty, catalog.entries.count < 600 { catalog.entries.append(item) }
            entry = nil
        }
        _ = path.popLast()
    }

    private static func localName(_ value: String) -> String {
        return value.split(separator: ":").last.map(String.init) ?? value
    }
}
