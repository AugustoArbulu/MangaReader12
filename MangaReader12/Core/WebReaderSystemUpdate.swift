import Foundation

/// Configuration for the documented iOS over-the-air installation flow.
struct WebReaderSystemUpdateChannel {
    static let maximumManifestBytes = 64 * 1024

    let manifestURL: URL
    let bundleIdentifier: String

    init?(manifestURL: String, bundleIdentifier: String) {
        guard !bundleIdentifier.isEmpty,
              let url = Self.distributionURL(manifestURL, extension: "plist") else { return nil }
        self.manifestURL = url
        self.bundleIdentifier = bundleIdentifier
    }

    static func configured(for bundle: Bundle) -> WebReaderSystemUpdateChannel? {
        guard let identifier = bundle.bundleIdentifier,
              let address = bundle.object(forInfoDictionaryKey: "WebReaderSystemUpdateManifestURL") as? String,
              bundle.url(forResource: "embedded", withExtension: "mobileprovision") != nil else {
            return nil
        }
        return WebReaderSystemUpdateChannel(manifestURL: address, bundleIdentifier: identifier)
    }

    struct Candidate {
        let build: Int
        let installationURL: URL
    }

    enum ManifestError: Error, LocalizedError, Equatable {
        case invalid
        case noNewerBuild

        var errorDescription: String? {
            switch self {
            case .invalid: return "O manifesto de distribuição do iOS é inválido."
            case .noNewerBuild: return "O canal ainda não oferece uma build mais recente."
            }
        }
    }

    func inspect(_ data: Data, installedBuild: Int) throws -> Candidate {
        guard installedBuild > 0, !data.isEmpty, data.count <= Self.maximumManifestBytes,
              let propertyList = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let manifest = propertyList as? [String: Any],
              let items = manifest["items"] as? [[String: Any]], items.count == 1,
              let item = items.first,
              let metadata = item["metadata"] as? [String: Any],
              metadata["kind"] as? String == "software",
              metadata["bundle-identifier"] as? String == bundleIdentifier,
              let number = metadata["bundle-version"] as? String,
              number.range(of: "^[1-9][0-9]{0,9}$", options: .regularExpression) != nil,
              let build = Int(number), build <= Int(Int32.max),
              let assets = item["assets"] as? [[String: Any]],
              (1...3).contains(assets.count) else {
            throw ManifestError.invalid
        }

        var kinds = Set<String>()
        for asset in assets {
            guard let kind = asset["kind"] as? String,
                  ["software-package", "display-image", "full-size-image"].contains(kind),
                  kinds.insert(kind).inserted,
                  let address = asset["url"] as? String,
                  let url = Self.distributionURL(address, extension: kind == "software-package" ? "ipa" : nil),
                  url.host?.lowercased() == manifestURL.host?.lowercased() else {
                throw ManifestError.invalid
            }
        }
        guard kinds.contains("software-package") else { throw ManifestError.invalid }
        guard build > installedBuild else { throw ManifestError.noNewerBuild }

        var action = URLComponents()
        action.scheme = "itms-services"
        action.host = ""
        action.queryItems = [
            URLQueryItem(name: "action", value: "download-manifest"),
            URLQueryItem(name: "url", value: manifestURL.absoluteString)
        ]
        action.percentEncodedQuery = action.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = action.url else { throw ManifestError.invalid }
        return Candidate(build: build, installationURL: url)
    }

    private static func distributionURL(_ address: String, extension fileExtension: String?) -> URL? {
        guard let parts = URLComponents(string: address),
              parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty,
              parts.port == nil || parts.port == 443,
              parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil,
              let url = parts.url, !url.path.isEmpty,
              fileExtension == nil || url.pathExtension.lowercased() == fileExtension else {
            return nil
        }
        return url
    }
}
