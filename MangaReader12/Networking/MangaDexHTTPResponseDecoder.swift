import Foundation

// A bounded HTTP/1.x response decoder for one GET on a closing connection.
struct MangaDexHTTPResponseDecoder {
    struct Response {
        let code: Int
        let headers: [String: String]
        let body: Data
    }

    private enum Phase {
        case headers, length(Int), closeDelimited, chunkSize, chunk(Int), chunkEnd, trailers, done
    }

    private static let lineEnd = Data([13, 10])
    private static let headerEnd = Data([13, 10, 13, 10])
    private static let maxHeaders = 32 * 1024
    private let limit: Int
    private var phase = Phase.headers
    private var buffer = Data()
    private var body = Data()
    private var code = 0
    private var headers: [String: String] = [:]
    private var interimCount = 0
    private var trailerBytes = 0

    init(limit: Int) { self.limit = limit }

    mutating func take(_ input: Data, eof: Bool) throws -> Response? {
        buffer.append(input)
        decode: while true {
            switch phase {
            case .headers:
                guard let end = buffer.range(of: Self.headerEnd) else {
                    guard buffer.count <= Self.maxHeaders else { throw HTTPClientError.invalidResponse }
                    break decode
                }
                let count = buffer.distance(from: buffer.startIndex, to: end.lowerBound)
                guard count <= Self.maxHeaders else { throw HTTPClientError.invalidResponse }
                let block = Data(buffer.prefix(count))
                buffer.removeFirst(count + Self.headerEnd.count)
                try beginResponse(block)
            case .length(let remaining):
                let read = min(remaining, buffer.count)
                try appendBody(read)
                if read == remaining { phase = .done } else { phase = .length(remaining - read); break decode }
            case .closeDelimited:
                try appendBody(buffer.count)
                if eof { phase = .done } else { break decode }
            case .chunkSize:
                guard let line = try nextLine(max: 1024) else { break decode }
                let size = line.prefix { $0 != ";" }
                guard !size.isEmpty, size.utf8.allSatisfy(Self.isHex),
                      let bytes = Int(size, radix: 16) else { throw HTTPClientError.invalidResponse }
                guard bytes <= limit - body.count else { throw HTTPClientError.responseTooLarge(limit) }
                phase = bytes == 0 ? .trailers : .chunk(bytes)
            case .chunk(let remaining):
                let read = min(remaining, buffer.count)
                try appendBody(read)
                if read == remaining { phase = .chunkEnd } else { phase = .chunk(remaining - read); break decode }
            case .chunkEnd:
                guard buffer.count >= 2 else { break decode }
                guard buffer.starts(with: Self.lineEnd) else { throw HTTPClientError.invalidResponse }
                buffer.removeFirst(2)
                phase = .chunkSize
            case .trailers:
                guard let trailer = try nextLine(max: Self.maxHeaders - trailerBytes) else { break decode }
                trailerBytes += trailer.utf8.count + 2
                guard trailerBytes <= Self.maxHeaders else { throw HTTPClientError.invalidResponse }
                if trailer.isEmpty { phase = .done }
            case .done:
                return Response(code: code, headers: headers, body: body)
            }
        }
        if eof { throw HTTPClientError.invalidResponse }
        return nil
    }

    private mutating func beginResponse(_ block: Data) throws {
        guard let text = String(data: block, encoding: .isoLatin1) else { throw HTTPClientError.invalidResponse }
        let lines = text.components(separatedBy: "\r\n")
        let status = lines.first?.split(separator: " ", maxSplits: 2) ?? []
        guard status.count >= 2, ["HTTP/1.0", "HTTP/1.1"].contains(String(status[0])),
              status[1].utf8.count == 3, let numeric = Int(status[1]), (100...599).contains(numeric) else {
            throw HTTPClientError.invalidResponse
        }
        var fields: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw HTTPClientError.invalidResponse }
            let name = line[..<colon].lowercased()
            guard !name.isEmpty, name.utf8.allSatisfy(Self.isHeaderName) else {
                throw HTTPClientError.invalidResponse
            }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if fields[name] != nil, ["content-length", "transfer-encoding", "location", "content-encoding"].contains(name) {
                throw HTTPClientError.invalidResponse
            }
            fields[name] = value
        }
        if numeric < 200 {
            interimCount += 1
            guard numeric != 101, interimCount <= 8 else { throw HTTPClientError.invalidResponse }
            return
        }
        code = numeric
        headers = fields
        if numeric == 204 || numeric == 304 {
            phase = .done
        } else if let coding = fields["content-encoding"], coding.lowercased() != "identity" {
            throw HTTPClientError.invalidResponse
        } else if let encoding = fields["transfer-encoding"] {
            guard encoding.lowercased() == "chunked", fields["content-length"] == nil else {
                throw HTTPClientError.invalidResponse
            }
            phase = .chunkSize
        } else if let length = fields["content-length"] {
            guard !length.isEmpty, length.utf8.allSatisfy({ (48...57).contains($0) }),
                  let count = Int(length) else { throw HTTPClientError.invalidResponse }
            guard count <= limit else { throw HTTPClientError.responseTooLarge(limit) }
            phase = .length(count)
        } else {
            phase = .closeDelimited
        }
    }

    private mutating func nextLine(max: Int) throws -> String? {
        guard let end = buffer.range(of: Self.lineEnd) else {
            guard buffer.count <= max else { throw HTTPClientError.invalidResponse }
            return nil
        }
        let count = buffer.distance(from: buffer.startIndex, to: end.lowerBound)
        guard count <= max, let line = String(data: buffer.prefix(count), encoding: .isoLatin1) else {
            throw HTTPClientError.invalidResponse
        }
        buffer.removeFirst(count + 2)
        return line
    }

    private mutating func appendBody(_ count: Int) throws {
        guard count <= limit - body.count else { throw HTTPClientError.responseTooLarge(limit) }
        body.append(contentsOf: buffer.prefix(count))
        buffer.removeFirst(count)
    }

    private static func isHeaderName(_ byte: UInt8) -> Bool {
        return (97...122).contains(byte) || (48...57).contains(byte) ||
            "!#$%&'*+-.^_`|~".utf8.contains(byte)
    }

    private static func isHex(_ byte: UInt8) -> Bool {
        return (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
    }
}
