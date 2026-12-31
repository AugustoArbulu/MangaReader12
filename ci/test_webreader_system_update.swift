import Foundation

@main
struct WebReaderSystemUpdateTests {
    static let bundleIdentifier = "com.example.MangaReader12"
    static let manifestURL = "https://updates.example/WebReader+QA/manifest.plist"

    static func makeManifest(
        build: String = "77",
        identifier: String = WebReaderSystemUpdateTests.bundleIdentifier,
        kind: String = "software",
        packageURL: String = "https://updates.example/WebReader-77.ipa",
        extraAssets: [[String: String]] = []
    ) throws -> Data {
        let assets = [["kind": "software-package", "url": packageURL]] + extraAssets
        return try PropertyListSerialization.data(
            fromPropertyList: ["items": [[
                "metadata": ["bundle-version": build, "bundle-identifier": identifier,
                             "kind": kind, "title": "WebReader"],
                "assets": assets
            ]]],
            format: .xml,
            options: 0
        )
    }

    static func expectError(
        _ expected: WebReaderSystemUpdateChannel.ManifestError,
        from channel: WebReaderSystemUpdateChannel,
        manifest: Data,
        installedBuild: Int = 76
    ) throws {
        do {
            _ = try channel.inspect(manifest, installedBuild: installedBuild)
            preconditionFailure("Manifest unexpectedly accepted")
        } catch let actual as WebReaderSystemUpdateChannel.ManifestError {
            precondition(actual == expected)
        }
    }

    static func main() throws {
        guard let channel = WebReaderSystemUpdateChannel(manifestURL: manifestURL,
                                                         bundleIdentifier: bundleIdentifier) else {
            preconditionFailure("Valid distribution URL rejected")
        }
        let manifest = try makeManifest(extraAssets: [
            ["kind": "display-image", "url": "https://updates.example/icon.png"]
        ])
        let candidate = try channel.inspect(manifest, installedBuild: 76)
        let installer = candidate.installationURL
        let query = URLComponents(url: installer, resolvingAgainstBaseURL: false)?.queryItems
        precondition(candidate.build == 77)
        precondition(installer.absoluteString.hasPrefix("itms-services://?"))
        precondition(installer.absoluteString.contains("%2B"))
        precondition(query == [
            URLQueryItem(name: "action", value: "download-manifest"),
            URLQueryItem(name: "url", value: manifestURL)
        ])

        try expectError(.noNewerBuild, from: channel, manifest: manifest, installedBuild: 77)
        try expectError(.noNewerBuild, from: channel, manifest: manifest, installedBuild: 78)
        try expectError(.invalid, from: channel, manifest: manifest, installedBuild: 0)
        try expectError(.invalid, from: channel, manifest: makeManifest(identifier: "other.app"))
        try expectError(.invalid, from: channel, manifest: makeManifest(build: "77.1"))
        try expectError(.invalid, from: channel, manifest: makeManifest(build: "2147483648"))
        try expectError(.invalid, from: channel, manifest: makeManifest(kind: "software-update"))
        try expectError(.invalid, from: channel, manifest: makeManifest(packageURL: "http://updates.example/a.ipa"))
        try expectError(.invalid, from: channel, manifest: makeManifest(packageURL: "https://other.example/a.ipa"))
        try expectError(.invalid, from: channel, manifest: makeManifest(packageURL: "https://updates.example/a.zip"))
        try expectError(.invalid, from: channel, manifest: makeManifest(extraAssets: [
            ["kind": "software-package", "url": "https://updates.example/second.ipa"]
        ]))
        try expectError(.invalid, from: channel, manifest: Data("invalid plist".utf8))
        try expectError(
            .invalid, from: channel,
            manifest: Data(count: WebReaderSystemUpdateChannel.maximumManifestBytes + 1)
        )

        for address in [
            "", "http://updates.example/manifest.plist", "https://updates.example/manifest.json",
            "https://user@updates.example/manifest.plist", "https://updates.example:8443/manifest.plist",
            "https://updates.example/manifest.plist?token=123", "https://updates.example/manifest.plist#anchor"
        ] {
            precondition(WebReaderSystemUpdateChannel(manifestURL: address,
                                                      bundleIdentifier: bundleIdentifier) == nil)
        }
        precondition(WebReaderSystemUpdateChannel.configured(for: .main) == nil)
        print("WebReader system update manifest tests passed")
    }
}
