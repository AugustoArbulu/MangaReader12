import Foundation
import zlib

struct MihonChapterProgress {
    let read: Bool
    let page: Int
    let lastReadAt: TimeInterval?
}

struct MihonLibraryState {
    let categories: Set<String>
    let chapters: [String: MihonChapterProgress]
}

struct MihonWork {
    struct SavedChapter {
        let url: String
        let name: String
        let number: Double?
        let read: Bool
        let page: Int
    }

    let title: String
    let url: String
    let source: String
    let categories: Set<String>
    let chapters: [SavedChapter]
    let history: [String: TimeInterval]

    func matching(_ target: [Chapter]) -> MihonLibraryState {
        let byURL = Dictionary(grouping: chapters, by: { Self.path($0.url) })
        let byNumber = Dictionary(grouping: chapters.filter { $0.number != nil }, by: { Self.numberKey($0.number) })
        let byName = Dictionary(grouping: chapters, by: { Self.nameKey($0.name) })
        let targetsByURL = Dictionary(grouping: target, by: { Self.path($0.url ?? "") })
        let targetsByNumber = Dictionary(grouping: target, by: { Self.numberKey($0.number) })
        let targetsByName = Dictionary(grouping: target, by: { Self.nameKey($0.name) })
        var state: [String: MihonChapterProgress] = [:]
        var pending: [(target: Chapter, saved: SavedChapter)] = []
        for chapter in target {
            let path = Self.path(chapter.url ?? "")
            let number = Self.numberKey(chapter.number)
            let name = Self.nameKey(chapter.name)
            let exact = !path.isEmpty && targetsByURL[path]?.count == 1 ? Self.unique(byURL[path]) : nil
            let sameNumber = !number.isEmpty && targetsByNumber[number]?.count == 1
                ? Self.unique(byNumber[number]) : nil
            let sameName = !name.isEmpty && targetsByName[name]?.count == 1 ? Self.unique(byName[name]) : nil
            if let saved = exact ?? sameNumber ?? sameName { pending.append((chapter, saved)) }
        }
        let counts = Dictionary(grouping: pending, by: { $0.saved.url })
        for (chapter, saved) in pending where counts[saved.url]?.count == 1 {
            let date = history[saved.url]
            if saved.read || saved.page > 0 || date != nil {
                state[chapter.id] = MihonChapterProgress(read: saved.read, page: saved.page, lastReadAt: date)
            }
        }
        return MihonLibraryState(categories: categories, chapters: state)
    }

    static func nameKey(_ value: String) -> String {
        return value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func path(_ url: String) -> String {
        return (URLComponents(string: url)?.path ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private static func numberKey(_ value: Double?) -> String {
        guard let value = value, value.isFinite, value >= 0 else { return "" }
        return String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private static func unique(_ values: [SavedChapter]?) -> SavedChapter? {
        return values?.count == 1 ? values?.first : nil
    }
}

enum MihonBackup {
    enum FormatError: LocalizedError {
        case invalid, tooLarge
        var errorDescription: String? {
            switch self {
            case .invalid: return "Arquivo de backup do Mihon inválido ou incompleto."
            case .tooLarge: return "O backup excede o tamanho que o leitor consegue importar."
            }
        }
    }

    static func read(_ url: URL) throws -> [MihonWork] {
        let inputLimit = 32 * 1024 * 1024
        let file = try FileHandle(forReadingFrom: url)
        defer { file.closeFile() }
        let data = file.readData(ofLength: inputLimit + 1)
        guard data.count <= inputLimit else { throw FormatError.tooLarge }
        return try decode(data)
    }

    static func decode(_ data: Data) throws -> [MihonWork] {
        let bytes = data.starts(with: [0x1f, 0x8b]) ? try decompress(data) : [UInt8](data)
        var root = ProtoReader(bytes[...])
        var categories: [UInt64: String] = [:]
        var sources: [UInt64: String] = [:]
        var entries: [ArraySlice<UInt8>] = []
        while let field = try root.next() {
            switch field.number {
            case 1:
                guard let value = field.bytes else { throw FormatError.invalid }
                guard entries.count < 10_000 else { throw FormatError.tooLarge }
                entries.append(value)
            case 2:
                if let value = field.bytes {
                    var record = ProtoReader(value)
                    var name = ""
                    var order: UInt64 = 0
                    while let item = try record.next() {
                        if item.number == 1 { name = item.text(limit: 120) }
                        if item.number == 2 { order = item.integer ?? 0 }
                    }
                    if !name.isEmpty { categories[order] = name }
                }
            case 101:
                if let value = field.bytes {
                    var record = ProtoReader(value)
                    var name = ""
                    var id: UInt64?
                    while let item = try record.next() {
                        if item.number == 1 { name = item.text(limit: 120) }
                        if item.number == 2 { id = item.integer }
                    }
                    if let id = id, !name.isEmpty { sources[id] = name }
                }
            default: break
            }
        }
        guard !entries.isEmpty || bytes.isEmpty || !categories.isEmpty else { throw FormatError.invalid }
        return try entries.compactMap { try manga($0, categories: categories, sources: sources) }
    }

    private static func manga(
        _ bytes: ArraySlice<UInt8>, categories: [UInt64: String], sources: [UInt64: String]
    ) throws -> MihonWork? {
        var record = ProtoReader(bytes)
        var title = ""
        var url = ""
        var source: UInt64?
        var favorite = true
        var tags: Set<String> = []
        var chapters: [MihonWork.SavedChapter] = []
        var history: [String: TimeInterval] = [:]
        while let field = try record.next() {
            switch field.number {
            case 1: source = field.integer
            case 2: url = field.text(limit: 2048)
            case 3: title = field.text(limit: 200)
            case 16:
                guard chapters.count < 10_000 else { throw FormatError.tooLarge }
                if let bytes = field.bytes, let chapter = try chapter(bytes) { chapters.append(chapter) }
            case 17:
                if let id = field.integer, let name = categories[id] { tags.insert(name) }
                if let bytes = field.bytes {
                    var ids = ProtoReader(bytes)
                    while !ids.atEnd {
                        if let name = categories[try ids.varint()] { tags.insert(name) }
                    }
                }
            case 100: favorite = field.integer != 0
            case 104:
                if let bytes = field.bytes {
                    var row = ProtoReader(bytes)
                    var key = ""
                    var date: UInt64 = 0
                    while let item = try row.next() {
                        if item.number == 1 { key = item.text(limit: 2048) }
                        if item.number == 2 { date = item.integer ?? 0 }
                    }
                    if !key.isEmpty, date > 0, date <= 4_102_444_800_000 {
                        history[key] = max(history[key] ?? 0, Double(date) / 1000)
                    }
                }
            default: break
            }
        }
        guard favorite, !title.isEmpty, !url.isEmpty, let id = source else { return nil }
        return MihonWork(title: title, url: url, source: sources[id] ?? "",
                         categories: tags, chapters: chapters, history: history)
    }

    private static func chapter(_ bytes: ArraySlice<UInt8>) throws -> MihonWork.SavedChapter? {
        var record = ProtoReader(bytes)
        var url = ""
        var name = ""
        var read = false
        var page = 0
        var number: Double?
        var numberText = ""
        while let field = try record.next() {
            switch field.number {
            case 1: url = field.text(limit: 2048)
            case 2: name = field.text(limit: 300)
            case 4: read = field.integer == 1
            case 6: page = Int(min(field.integer ?? 0, 10_000))
            case 9:
                if let raw = field.integer { number = Double(Float(bitPattern: UInt32(truncatingIfNeeded: raw))) }
            case 15: numberText = field.text(limit: 64)
            default: break
            }
        }
        guard !url.isEmpty else { return nil }
        return MihonWork.SavedChapter(url: url, name: name, number: Double(numberText) ?? number,
                                      read: read, page: page)
    }

    private static func decompress(_ data: Data) throws -> [UInt8] {
        var stream = z_stream()
        guard inflateInit2_(&stream, 31, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw FormatError.invalid
        }
        defer { inflateEnd(&stream) }
        var buffer = [UInt8](repeating: 0, count: 32 * 1024)
        let capacity = buffer.count
        let maximum = 64 * 1024 * 1024
        return try data.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
            guard let source = input.bindMemory(to: UInt8.self).baseAddress else { throw FormatError.invalid }
            stream.next_in = UnsafeMutablePointer(mutating: source)
            stream.avail_in = UInt32(input.count)
            var output: [UInt8] = []
            while true {
                let state = buffer.withUnsafeMutableBufferPointer { chunk -> Int32 in
                    stream.next_out = chunk.baseAddress
                    stream.avail_out = UInt32(capacity)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                let produced = capacity - Int(stream.avail_out)
                guard output.count <= maximum - produced else { throw FormatError.tooLarge }
                output.append(contentsOf: buffer.prefix(produced))
                if state == Z_STREAM_END {
                    guard stream.avail_in == 0 else { throw FormatError.invalid }
                    return output
                }
                guard state == Z_OK, produced > 0 || stream.avail_in > 0 else { throw FormatError.invalid }
            }
        }
    }

    private struct ProtoField {
        let number: UInt64
        var integer: UInt64?
        var bytes: ArraySlice<UInt8>?

        func text(limit: Int) -> String {
            guard let bytes = bytes, bytes.count <= limit * 4,
                  let string = String(bytes: bytes, encoding: .utf8) else { return "" }
            return String(string.prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private struct ProtoReader {
        private let bytes: ArraySlice<UInt8>
        private var offset: Int
        var atEnd: Bool { return offset == bytes.endIndex }

        init(_ bytes: ArraySlice<UInt8>) {
            self.bytes = bytes
            self.offset = bytes.startIndex
        }

        mutating func varint() throws -> UInt64 {
            var value: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard offset < bytes.endIndex else { throw FormatError.invalid }
                let byte = bytes[offset]
                offset += 1
                guard shift < 63 || byte <= 1 else { throw FormatError.invalid }
                value |= UInt64(byte & 0x7f) << shift
                if byte & 0x80 == 0 { return value }
            }
            throw FormatError.invalid
        }

        mutating func next() throws -> ProtoField? {
            if atEnd { return nil }
            let tag = try varint()
            guard tag >> 3 > 0 && tag >> 3 <= 0x1fff_ffff else { throw FormatError.invalid }
            var field = ProtoField(number: tag >> 3, integer: nil, bytes: nil)
            switch tag & 7 {
            case 0: field.integer = try varint()
            case 1: _ = try take(8)
            case 2:
                let length = try varint()
                guard length <= UInt64(bytes.endIndex - offset) else { throw FormatError.invalid }
                field.bytes = try take(Int(length))
            case 5:
                let part = try take(4)
                field.integer = part.enumerated().reduce(0) { $0 | (UInt64($1.element) << ($1.offset * 8)) }
            default: throw FormatError.invalid
            }
            return field
        }

        private mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
            guard bytes.endIndex - offset >= count else { throw FormatError.invalid }
            let start = offset
            offset += count
            return bytes[start..<offset]
        }
    }
}
