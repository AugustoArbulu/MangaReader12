import Foundation

// Same Foundation-only test boundary used by the reader preferences suite.
enum ReaderDisplayMode: Int {
    case pages = 0
    case webtoon = 1
}

@main
struct ReadingIntegrationTests {
    static func main() throws {
        checkSpreads()
        try checkOPDS()
        try checkMihon()
        print("Build 79 reader spreads, OPDS same-origin policy and Mihon import passed")
    }

    static func checkSpreads() {
        precondition(ReaderPageSpreads.make(count: 0, aspectRatios: [:]).isEmpty)
        precondition(ReaderPageSpreads.make(count: 6, aspectRatios: [:]) == [0..<1, 1..<3, 3..<5, 5..<6])
        precondition(ReaderPageSpreads.make(count: 6, aspectRatios: [2: 0.7]) == [0..<1, 1..<2, 2..<3, 3..<5, 5..<6])
    }

    static func checkOPDS() throws {
        let url = try OPDSCatalog.endpoint("http://192.168.0.12:25600")
        precondition(url.absoluteString == "http://192.168.0.12:25600/opds/v1.2/catalog")
        let policy = OPDSCatalog.policy(for: url, maxBytes: 1024)
        precondition(policy.isURLAllowed(url))
        precondition((try? policy.validatedURL("http://192.168.0.12:80/opds")) == nil)
        precondition((try? policy.validatedURL("http://192.168.0.13:25600/opds")) == nil)
        precondition((try? OPDSCatalog.endpoint("http://public.example:25600")) == nil)
        let xml = """
        <feed xmlns="http://www.w3.org/2005/Atom" xmlns:pse="http://vaemendis.net/opds-pse/ns">
          <title>Komga</title>
          <entry><id>one</id><title>Comic</title>
          <link rel="http://vaemendis.net/opds-pse/stream" href="/api/books/one/{pageNumber}?width={maxWidth}"
            pse:count="2" /></entry>
          <link rel="next" href="?page=1" />
        </feed>
        """
        let catalog = try OPDSCatalog.parse(Data(xml.utf8))
        precondition(catalog.entries.count == 1 && catalog.next?.href == "?page=1")
        guard let stream = catalog.entries.first?.stream else { preconditionFailure("Missing stream") }
        let pages = try OPDSCatalog.pages(for: stream, relativeTo: url, policy: policy, headers: [:])
        precondition(pages.map(\.imageUrl) == [
            "http://192.168.0.12:25600/api/books/one/0?width=1600",
            "http://192.168.0.12:25600/api/books/one/1?width=1600"
        ])
        precondition((try? OPDSCatalog.parse(Data("<!DOCTYPE feed><feed />".utf8))) == nil)
    }

    static func checkMihon() throws {
        let chapter = field(1, "/chapter/1") + field(2, "Chapter 1") +
            integer(4, 1) + integer(6, 5) + field(15, "1")
        let history = field(1, "/chapter/1") + integer(2, 1_700_000_000_000)
        let manga = integer(1, 42) + field(2, "/series/one") + field(3, "Sample") +
            field(16, chapter) + field(17, varint(3)) + field(104, history)
        let category = field(1, "Reading") + integer(2, 3)
        let source = field(1, "Sample Source") + integer(2, 42)
        let payload = Data(field(1, manga) + field(2, category) + field(101, source))
        let list = try MihonBackup.decode(payload)
        precondition(list.count == 1 && list[0].source == "Sample Source" && list[0].categories == ["Reading"])
        let target = Chapter(id: "one", name: "Capítulo 1", number: 1, volume: nil, date: nil,
                             scanlator: nil, language: nil, url: "https://example.com/chapter/1")
        let data = list[0].matching([target])
        precondition(data.chapters["one"]?.read == true && data.chapters["one"]?.page == 5)
        precondition(data.chapters["one"]?.lastReadAt == 1_700_000_000)
        let alternate = Chapter(id: "alternate", name: "Capítulo 1 alternativo", number: 1,
                                volume: nil, date: nil, scanlator: nil, language: nil, url: "/different")
        precondition(list[0].matching([target, alternate]).chapters.count == 1)
        precondition((try? MihonBackup.decode(Data(payload.dropLast()))) == nil)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let input = tmp.appendingPathComponent("sample.proto")
        let output = tmp.appendingPathComponent("sample.tachibk")
        try payload.write(to: input)
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let out = try FileHandle(forWritingTo: output)
        let gzip = Process()
        gzip.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        gzip.arguments = ["-c", input.path]
        gzip.standardOutput = out
        try gzip.run()
        gzip.waitUntilExit()
        out.closeFile()
        precondition(gzip.terminationStatus == 0)
        let gzipWorks = try MihonBackup.read(output)
        precondition(gzipWorks.first?.title == "Sample")
    }

    static func varint(_ input: UInt64) -> [UInt8] {
        var value = input
        var bytes: [UInt8] = []
        while value >= 128 {
            bytes.append(UInt8(value & 0x7f) | 0x80)
            value >>= 7
        }
        bytes.append(UInt8(value))
        return bytes
    }

    static func field(_ number: UInt64, _ value: String) -> [UInt8] {
        return field(number, Array(value.utf8))
    }

    static func field(_ number: UInt64, _ value: [UInt8]) -> [UInt8] {
        return varint((number << 3) | 2) + varint(UInt64(value.count)) + value
    }

    static func integer(_ number: UInt64, _ value: UInt64) -> [UInt8] {
        return varint(number << 3) + varint(value)
    }
}
