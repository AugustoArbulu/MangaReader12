import UIKit
import ImageIO

// BEGIN IMAGE_RESPONSE_DIAGNOSTICS
// Safe, content-based diagnosis. Never include URL paths/queries, headers
// other than sanitized MIME, body content, credentials, cookies or tokens.
enum ImageResponseDiagnostics {
    static func format(_ data: Data) -> String {
        if data.count >= 12 {
            let b = [UInt8](data.prefix(12))
            if b[0...3].elementsEqual([82, 73, 70, 70]) &&
                b[8...11].elementsEqual([87, 69, 66, 80]) { return "WebP" }
            if b[4...7].elementsEqual([102, 116, 121, 112]) {
                if b[8...11].elementsEqual([97, 118, 105, 102]) ||
                    b[8...11].elementsEqual([97, 118, 105, 115]) { return "AVIF" }
                if b[8...11].elementsEqual([104, 101, 105, 99]) ||
                    b[8...11].elementsEqual([104, 101, 105, 120]) { return "HEIC" }
            }
        }
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
            return "PNG"
        }
        if data.starts(with: [0xFF, 0xD8, 0xFF]) { return "JPEG" }
        if data.starts(with: [71, 73, 70, 56]) { return "GIF" }
        if data.starts(with: [37, 80, 68, 70]) { return "PDF" }
        if data.isEmpty { return "empty" }
        // Examine only the first 64 bytes; never include the content.
        let prefix = String(data: data.prefix(64), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        if prefix.hasPrefix("<!doctype html") || prefix.hasPrefix("<html") ||
            prefix.hasPrefix("<head") || prefix.hasPrefix("<body") { return "HTML" }
        if prefix.hasPrefix("<?xml") { return "XML" }
        if prefix.hasPrefix("{") || prefix.hasPrefix("[") { return "JSON-like" }
        return "unrecognized"
    }

    static func mime(_ headers: [String: String]) -> String {
        guard let raw = headers.first(where: {
            $0.key.caseInsensitiveCompare("content-type") == .orderedSame
        })?.value else { return "(missing)" }
        let value = raw.components(separatedBy: ";").first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        // Permit only innocuous MIME syntax. Never reflect arbitrary header text.
        guard value.count > 0, value.count <= 64,
              value.range(of: "^[a-z0-9.+_-]+/[a-z0-9.+_-]+$",
                          options: .regularExpression) != nil else {
            return "(invalid)"
        }
        return value
    }

    static func host(_ url: String) -> String {
        guard let parsed = URLComponents(string: url),
              parsed.scheme?.lowercased() == "https",
              let host = parsed.host?.lowercased(),
              host.range(of: "^[a-z0-9.-]{1,253}$",
                         options: .regularExpression) != nil else {
            return "(invalid)"
        }
        return host
    }

    static func summary(data: Data, headers: [String: String], status: Int,
                        url: String) -> String {
        return "HTTP " + String(status) + ", formato=" + format(data) +
            ", MIME=" + mime(headers) + ", bytes=" + String(data.count) +
            ", host=" + host(url)
    }
}
// END IMAGE_RESPONSE_DIAGNOSTICS

// BEGIN WEBP_IMAGE_DECODER
// WebP is not decoded by iOS 12 UIImage/ImageIO. Use libwebp's C decoder,
// statically linked for iOS 12.0, with hard limits on compressed bytes and
// decoded pixels. No remote fetches, WAF/session state or URL manipulation.
enum WebPImageDecoder {
    private static let maxInputBytes = 20 * 1024 * 1024
    static let maximumReaderPixels = 24_000_000
    static let maximumCoverPixels = 4_000_000

    static func isWebP(_ data: Data) -> Bool {
        return ImageResponseDiagnostics.format(data) == "WebP"
    }

    // The cover loader never needs the original full-resolution pixels.
    // WebPGetInfo inspects only the header; no remote request or large buffer.
    static func dimensions(of data: Data) -> (Int, Int)? {
        guard isWebP(data), data.count >= 20, data.count <= maxInputBytes else {
            return nil
        }
        var width: Int32 = 0
        var height: Int32 = 0
        let ok = data.withUnsafeBytes { bytes -> Bool in
            guard let input = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self)
                else { return false }
            return WebPGetInfo(input, data.count, &width, &height) == 1
        }
        guard ok, width > 0, height > 0 else { return nil }
        return (Int(width), Int(height))
    }

    // A large source image (>4 MP) must not be expanded into RAM merely to
    // draw a 420-pixel cover. libwebp scales while decoding into a fixed,
    // caller-owned BGRA buffer; the full source dimensions remain bounded.
    static func thumbnail(from data: Data) -> UIImage? {
        guard let size = dimensions(of: data) else { return nil }
        let (w, h) = size
        guard w <= 64_000_000 / h, w <= 16_384, h <= 16_384 else {
            return nil
        }
        let factor = max(1.0, max(Double(w) / 420.0, Double(h) / 420.0))
        let scaledWidth = max(1, min(420, Int((Double(w) / factor).rounded())))
        let scaledHeight = max(1, min(420, Int((Double(h) / factor).rounded())))
        let bytesPerRow = scaledWidth * 4
        let byteCount = bytesPerRow * scaledHeight
        var pixels = Data(count: byteCount)

        let decoded = pixels.withUnsafeMutableBytes { destination -> Bool in
            guard let output = destination.baseAddress?
                .assumingMemoryBound(to: UInt8.self) else { return false }
            return data.withUnsafeBytes { source -> Bool in
                guard let input = source.baseAddress?
                    .assumingMemoryBound(to: UInt8.self) else { return false }
                return MR12WebPDecodeScaledBGRA(
                    input, data.count, output, byteCount,
                    Int32(scaledWidth), Int32(scaledHeight),
                    Int32(bytesPerRow)
                ) == 1
            }
        }
        guard decoded else { return nil }

        // MODE_BGRA has straight alpha; CoreGraphics requires premultiplied.
        pixels.withUnsafeMutableBytes { buffer in
            guard let bytes = buffer.baseAddress?
                .assumingMemoryBound(to: UInt8.self) else { return }
            for i in Swift.stride(from: 0, to: byteCount, by: 4) {
                let alpha = Int(bytes[i + 3])
                if alpha < 255 {
                    bytes[i] = UInt8((Int(bytes[i]) * alpha + 127) / 255)
                    bytes[i + 1] = UInt8((Int(bytes[i + 1]) * alpha + 127) / 255)
                    bytes[i + 2] = UInt8((Int(bytes[i + 2]) * alpha + 127) / 255)
                }
            }
        }
        guard let provider = CGDataProvider(data: pixels as CFData),
              let cgImage = CGImage(
                width: scaledWidth, height: scaledHeight,
                bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.union(
                    CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)
                ),
                provider: provider, decode: nil, shouldInterpolate: true,
                intent: .defaultIntent
              ) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    static func image(
        from data: Data, maxPixels: Int = maximumReaderPixels,
        limitTallStrips: Bool = false
    ) -> UIImage? {
        guard isWebP(data) else { return UIImage(data: data) }
        guard data.count >= 20, data.count <= maxInputBytes,
              maxPixels >= 1 else { return nil }
        var width: Int32 = 0
        var height: Int32 = 0
        let recognized: Bool = data.withUnsafeBytes { raw in
            guard let input = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return false
            }
            return WebPGetInfo(input, data.count, &width, &height) == 1
        }
        guard recognized, width > 0, height > 0,
              width <= 100_000, height <= 100_000 else { return nil }

        // Avoid integer overflow and unbounded allocations on older iPads.
        let w = Int(width), h = Int(height)
        // Decode oversized public pages at a bounded resolution rather than
        // rejecting the entire chapter. Never allocate source-size RGBA first.
        guard w <= 128_000_000 / h else { return nil }
        let limits = ImageCompatibilityGeometry.decodeLimits(
            width: w, height: h, maxPixels: maxPixels,
            maxDimension: 32_768, limitTallStrips: limitTallStrips
        )
        guard let scaled = ImageCompatibilityGeometry.scaled(
            width: w, height: h, maxPixels: limits.pixels, maxDimension: limits.dimension
        ) else { return nil }
        let scaledWidth = scaled.0, scaledHeight = scaled.1
        let stride = scaledWidth * 4
        let totalBytes = stride * scaledHeight
        guard totalBytes <= limits.pixels * 4 else { return nil }
        let needsScaling = scaledWidth != w || scaledHeight != h

        // Explicit BGRA output avoids libwebp's implicit large allocations.
        // The decoder writes into this Swift-owned bounded buffer.
        var pixels = Data(count: totalBytes)
        let decoded: Bool = pixels.withUnsafeMutableBytes { destination in
            guard let output = destination.baseAddress?
                .assumingMemoryBound(to: UInt8.self) else { return false }
            return data.withUnsafeBytes { source in
                guard let input = source.baseAddress?
                    .assumingMemoryBound(to: UInt8.self) else { return false }
                if needsScaling {
                    return MR12WebPDecodePageScaledBGRA(
                        input, data.count, output, totalBytes,
                        Int32(scaledWidth), Int32(scaledHeight),
                        Int32(stride)
                    ) == 1
                }
                return WebPDecodeBGRAInto(input, data.count, output,
                                         totalBytes, Int32(stride)) != nil
            }
        }
        guard decoded else { return nil }

        // CGImage/Quartz expects premultiplied BGRA on iOS 12. WebP's
        // BGRAInto writes straight-alpha samples; premultiply explicitly.
        pixels.withUnsafeMutableBytes { buffer in
            guard let bytes = buffer.baseAddress?.assumingMemoryBound(to: UInt8.self)
                else { return }
            for i in Swift.stride(from: 0, to: totalBytes, by: 4) {
                let alpha = Int(bytes[i + 3])
                if alpha < 255 {
                    bytes[i] = UInt8((Int(bytes[i]) * alpha + 127) / 255)
                    bytes[i + 1] = UInt8((Int(bytes[i + 1]) * alpha + 127) / 255)
                    bytes[i + 2] = UInt8((Int(bytes[i + 2]) * alpha + 127) / 255)
                }
            }
        }
        guard let provider = CGDataProvider(data: pixels as CFData),
              let cgImage = CGImage(
                width: scaledWidth, height: scaledHeight,
                bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.union(
                    CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)
                ), provider: provider, decode: nil,
                shouldInterpolate: true, intent: .defaultIntent
              ) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
// END WEBP_IMAGE_DECODER

// BEGIN IMAGE_COMPATIBILITY_GEOMETRY
// Pure math shared by WebP and ImageIO; independently compiled on host Swift.
// Reject impossible sizes before allocating any decoded pixel buffers.
enum ImageCompatibilityGeometry {
    static func decodeLimits(
        width: Int, height: Int, maxPixels: Int, maxDimension: Int,
        limitTallStrips: Bool
    ) -> (pixels: Int, dimension: Int) {
        // Multiple visible strips can coexist even when NSCache evicts them.
        guard limitTallStrips, width > 0, Double(height) / Double(width) >= 4
        else { return (maxPixels, maxDimension) }
        return (min(maxPixels, 8_000_000), min(maxDimension, 12_288))
    }

    static func scaled(
        width: Int, height: Int, maxPixels: Int, maxDimension: Int
    ) -> (Int, Int)? {
        guard width > 0, height > 0, maxPixels > 0, maxDimension > 0,
              width <= 100_000, height <= 100_000,
              width <= 128_000_000 / height else { return nil }
        let pixels = width * height
        let ratio = min(
            1.0, min(
                Double(maxDimension) / Double(max(width, height)),
                sqrt(Double(maxPixels) / Double(pixels))
            )
        )
        guard ratio.isFinite, ratio > 0 else { return nil }
        let targetWidth = max(1, Int((Double(width) * ratio).rounded(.down)))
        let targetHeight = max(1, Int((Double(height) * ratio).rounded(.down)))
        guard targetWidth <= maxDimension, targetHeight <= maxDimension,
              targetWidth <= maxPixels / targetHeight else { return nil }
        return (targetWidth, targetHeight)
    }
}
// END IMAGE_COMPATIBILITY_GEOMETRY

// BEGIN IMAGE_COMPATIBILITY_ENGINE
// Central image path for cover, online reader and offline reader on iOS 12.
// Magic bytes, not the server's Content-Type, choose the codec. AVIF is
// diagnosed but deliberately not advertised as decodable on iOS 12.
enum ImageCompatibilityDecoder {
    private static let maximumEncodedBytes = 20 * 1024 * 1024
    static let readerPixelBudget = 24_000_000
    static let coverMaxDimension = 420

    static func cover(_ data: Data) -> UIImage? {
        if WebPImageDecoder.isWebP(data) {
            return WebPImageDecoder.thumbnail(from: data)
        }
        return native(data, maxPixels: coverMaxDimension * coverMaxDimension,
                      maxDimension: coverMaxDimension)
    }

    static func page(_ data: Data) -> UIImage? {
        if WebPImageDecoder.isWebP(data) {
            return WebPImageDecoder.image(from: data, limitTallStrips: true)
        }
        return native(data, maxPixels: readerPixelBudget, maxDimension: 32_768,
                      limitTallStrips: true)
    }

    private static func native(
        _ data: Data, maxPixels: Int, maxDimension: Int, limitTallStrips: Bool = false
    ) -> UIImage? {
        guard !data.isEmpty, data.count <= maximumEncodedBytes else { return nil }
        // PDF, AVIF, challenges and arbitrary HTML never fall back to
        // UIImage(data:) or an unbounded full-image decode.
        let format = ImageResponseDiagnostics.format(data)
        guard ["PNG", "JPEG", "GIF", "HEIC"].contains(format),
              let source = CGImageSourceCreateWithData(
                data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary
              ), CGImageSourceGetCount(source) > 0,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                  as? [String: Any],
              let width = properties[kCGImagePropertyPixelWidth as String] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight as String] as? NSNumber
        else { return nil }
        let limits = ImageCompatibilityGeometry.decodeLimits(
            width: width.intValue, height: height.intValue, maxPixels: maxPixels,
            maxDimension: maxDimension, limitTallStrips: limitTallStrips
        )
        guard let size = ImageCompatibilityGeometry.scaled(
            width: width.intValue, height: height.intValue,
            maxPixels: limits.pixels, maxDimension: limits.dimension
        ) else { return nil }
        let needsScaling = size.0 != width.intValue || size.1 != height.intValue
        let bitmap: CGImage?
        if needsScaling {
            let maximumSide = max(size.0, size.1)
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maximumSide
            ]
            bitmap = CGImageSourceCreateThumbnailAtIndex(
                source, 0, options as CFDictionary
            )
        } else {
            bitmap = CGImageSourceCreateImageAtIndex(
                source, 0,
                [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
            )
        }
        guard let image = bitmap, image.width > 0, image.height > 0,
              image.width <= limits.pixels / image.height,
              max(image.width, image.height) <= limits.dimension else { return nil }
        return UIImage(cgImage: image)
    }
}
// END IMAGE_COMPATIBILITY_ENGINE

// A bounded thumbnail pipeline for older iOS devices. One HTTP client per
// active transfer is retained until completion; at most three are active.
// Identical URLs under identical host policies share a single fetch.
final class CoverImageLoader {
    static let shared = CoverImageLoader()

    private struct PendingCover {
        let key: String
        let request: HTTPRequest
        let policy: HTTPPolicy
        let generation: UInt64
    }

    private let memoryCache = NSCache<NSString, UIImage>()
    private let fileManager: FileManager
    private let cacheDirectory: URL?
    private let workQueue = DispatchQueue(label: "com.mangareader12.cover-cache", qos: .utility)
    private let maxConcurrentTransfers = 3

    // All mutable scheduling state belongs exclusively to workQueue.
    private var pending: [PendingCover] = []
    private var activeClients: [String: HTTPClient] = [:]
    private var waiting: [String: [(UIImage?) -> Void]] = [:]
    private var cacheGeneration: UInt64 = 0

    private init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
        memoryCache.countLimit = 120
        memoryCache.totalCostLimit = 24 * 1024 * 1024

        if let base = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let directory = base
                .appendingPathComponent("MangaReader12", isDirectory: true)
                .appendingPathComponent("CoverCache", isDirectory: true)

            try? fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: nil
            )
            cacheDirectory = directory
        } else {
            cacheDirectory = nil
        }
    }

    func load(
        urlString: String?,
        allowedDomains: [String],
        completion: @escaping (UIImage?) -> Void
    ) {
        guard let raw = urlString,
              let url = URL(string: raw),
              let host = url.host else {
            DispatchQueue.main.async { completion(nil) }
            return
        }

        // Validate every caller before looking up any cache or joining
        // an existing request. The policy scope is part of the cache key,
        // so permissive sources cannot populate stricter sources' caches.
        let domains = allowedDomains.isEmpty ? [host] : allowedDomains
        let policy = HTTPPolicy(
            allowedDomains: domains,
            timeout: 20,
            maxRedirects: 5,
            maxResponseBytes: 6 * 1024 * 1024
        )
        guard policy.isURLAllowed(url) else {
            DispatchQueue.main.async { completion(nil) }
            return
        }

        let key = cacheKey(for: raw, domains: domains)
        if let image = memoryCache.object(forKey: key as NSString) {
            DispatchQueue.main.async { completion(image) }
            return
        }

        // Avoid Data(contentsOf:), JPEG decode, and cache file operations on
        // the UIKit table-view path; these can stall scrolling on iOS 12.
        workQueue.async {
            if let image = self.memoryCache.object(forKey: key as NSString) {
                self.deliver(image, completions: [completion])
                return
            }

            if let diskURL = self.cacheURL(for: key),
               let data = try? Data(contentsOf: diskURL),
               let image = self.decodeCover(data) {
                self.remember(image, for: key)
                self.deliver(image, completions: [completion])
                return
            }

            if self.waiting[key] != nil {
                self.waiting[key]?.append(completion)
                return
            }

            self.waiting[key] = [completion]
            self.pending.append(PendingCover(
                key: key,
                request: Self.coverRequest(url: url, raw: raw, allowedDomains: domains),
                policy: policy,
                generation: self.cacheGeneration
            ))
            self.startPendingTransfers()
        }
    }

    private static func coverRequest(url: URL, raw: String, allowedDomains: [String]) -> HTTPRequest {
        // Hitomi requires its site origin when requesting its cover thumbnails.
        let thumbnailHost = "tn.gold-usergeneratedcontent.net"
        guard url.scheme?.lowercased() == "https",
              url.host?.lowercased() == thumbnailHost,
              url.path.hasPrefix("/webpbigtn/") || url.path.hasPrefix("/webpsmalltn/"),
              allowedDomains.contains(where: { $0.lowercased() == "hitomi.la" }) else {
            return HTTPRequest(url: raw)
        }

        return HTTPRequest(url: raw, headers: ["Referer": "https://hitomi.la/"])
    }

    // Called only on workQueue. No unbounded independent URLSession bursts.
    private func startPendingTransfers() {
        while activeClients.count < maxConcurrentTransfers && !pending.isEmpty {
            let next = pending.removeFirst()
            let client = HTTPClient(policy: next.policy)
            activeClients[next.key] = client

            let mangaDexCover = ImageResponseDiagnostics.host(next.request.url) == "uploads.mangadex.org"
            client.sendReadingRequest(next.request, mangaDexCompatibility: mangaDexCover) { [weak self] result in
                guard let self = self else { return }
                self.workQueue.async {
                    self.finish(next, result: result)
                }
            }
        }
    }

    // Called only on workQueue. Only successful image responses are cached.
    private func finish(
        _ request: PendingCover,
        result: Result<HTTPResponse, Error>
    ) {
        activeClients.removeValue(forKey: request.key)
        var image: UIImage?

        if case .success(let response) = result,
           (200..<300).contains(response.statusCode) {
            image = decodeCover(response.data)
            if let image = image, request.generation == cacheGeneration {
                remember(image, for: request.key)
                if let diskURL = cacheURL(for: request.key) {
                    try? response.data.write(to: diskURL, options: .atomic)
                }
            }
        }

        if let completions = waiting.removeValue(forKey: request.key) {
            deliver(image, completions: completions)
        }
        startPendingTransfers()
    }

    // Draw only a thumbnail. A single full-size cover image can otherwise
    // consume substantial RAM after decompression on older devices.
    private func decodeCover(_ data: Data) -> UIImage? {
        return ImageCompatibilityDecoder.cover(data)
    }

    private func remember(_ image: UIImage, for key: String) {
        let width = min(5000, max(1, Int(image.size.width * image.scale)))
        let height = min(5000, max(1, Int(image.size.height * image.scale)))
        memoryCache.setObject(
            image,
            forKey: key as NSString,
            cost: width * height * 4
        )
    }

    private func deliver(
        _ image: UIImage?,
        completions: [(UIImage?) -> Void]
    ) {
        DispatchQueue.main.async {
            for completion in completions {
                completion(image)
            }
        }
    }

    func clearDiskCache() {
        workQueue.async {
            // Prevent a request that predates cache clearing from repopulating
            // it after the user explicitly cleared all covers.
            self.cacheGeneration &+= 1
            self.memoryCache.removeAllObjects()
            guard let directory = self.cacheDirectory else { return }
            if let files = try? self.fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) {
                for file in files {
                    try? self.fileManager.removeItem(at: file)
                }
            }
        }
    }

    private func cacheURL(for value: String) -> URL? {
        guard let directory = cacheDirectory else { return nil }
        return directory.appendingPathComponent(stableKey(value) + ".bin")
    }

    private func cacheKey(for url: String, domains: [String]) -> String {
        let scope = domains.map { $0.lowercased() }.sorted().joined(separator: ",")
        return url + "\u{0}" + scope
    }

    private func stableKey(_ value: String) -> String {
        var hash: UInt64 = 1469598103934665603
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return String(format: "%016llx", hash)
    }
}

final class MangaCoverCell: UITableViewCell {
    static let reuseIdentifier = "MangaCoverCell"

    private let coverView = UIImageView()
    private let sourceIconView = UIImageView()
    private let titleView = UILabel()
    private let subtitleView = UILabel()
    private let badgeView = UILabel()
    private var representedURL: String?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)

        coverView.translatesAutoresizingMaskIntoConstraints = false
        coverView.contentMode = .scaleAspectFill
        coverView.clipsToBounds = true
        coverView.layer.cornerRadius = 5
        coverView.backgroundColor = UIColor(white: 0.25, alpha: 1)

        sourceIconView.translatesAutoresizingMaskIntoConstraints = false
        sourceIconView.contentMode = .scaleAspectFit
        sourceIconView.clipsToBounds = true
        sourceIconView.layer.cornerRadius = 4
        sourceIconView.isHidden = true

        titleView.translatesAutoresizingMaskIntoConstraints = false
        titleView.font = UIFont.systemFont(ofSize: 16, weight: .semibold)
        titleView.numberOfLines = 2

        subtitleView.translatesAutoresizingMaskIntoConstraints = false
        subtitleView.font = UIFont.systemFont(ofSize: 12.5)
        subtitleView.numberOfLines = 2

        badgeView.translatesAutoresizingMaskIntoConstraints = false
        badgeView.font = UIFont.systemFont(ofSize: 10, weight: .semibold)
        badgeView.textAlignment = .center
        badgeView.layer.cornerRadius = 5
        badgeView.clipsToBounds = true
        badgeView.isHidden = true

        contentView.addSubview(coverView)
        contentView.addSubview(sourceIconView)
        contentView.addSubview(titleView)
        contentView.addSubview(subtitleView)
        contentView.addSubview(badgeView)

        NSLayoutConstraint.activate([
            coverView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            coverView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 8),
            coverView.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor, constant: -8),
            coverView.widthAnchor.constraint(equalToConstant: 58),
            coverView.heightAnchor.constraint(equalToConstant: 84),
            sourceIconView.widthAnchor.constraint(equalToConstant: 22),
            sourceIconView.heightAnchor.constraint(equalToConstant: 22),
            sourceIconView.trailingAnchor.constraint(equalTo: coverView.trailingAnchor, constant: 2),
            sourceIconView.bottomAnchor.constraint(equalTo: coverView.bottomAnchor, constant: 2),

            titleView.leadingAnchor.constraint(equalTo: coverView.trailingAnchor, constant: 12),
            titleView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -34),
            titleView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 12),

            subtitleView.leadingAnchor.constraint(equalTo: titleView.leadingAnchor),
            subtitleView.trailingAnchor.constraint(equalTo: titleView.trailingAnchor),
            subtitleView.topAnchor.constraint(equalTo: titleView.bottomAnchor, constant: 6),
            subtitleView.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor, constant: -12),

            badgeView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
            badgeView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10),
            badgeView.heightAnchor.constraint(equalToConstant: 20),
            badgeView.widthAnchor.constraint(greaterThanOrEqualToConstant: 42)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        representedURL = nil
        coverView.image = nil
        sourceIconView.image = nil
        sourceIconView.isHidden = true
        badgeView.isHidden = true
        badgeView.text = nil
    }

    func configure(
        title: String,
        subtitle: String?,
        coverURL: String?,
        allowedDomains: [String],
        badge: String? = nil,
        sourceID: String? = nil
    ) {
        titleView.text = title
        subtitleView.text = subtitle
        representedURL = coverURL
        coverView.image = nil
        sourceIconView.image = sourceID.flatMap {
            KeiyoushiSourceIconAssets.image(for: $0)
        }
        sourceIconView.isHidden = sourceIconView.image == nil

        if let badge = badge, !badge.isEmpty {
            badgeView.text = "  \(badge)  "
            badgeView.isHidden = false
        } else {
            badgeView.isHidden = true
        }

        applyPalette()

        guard coverURL != nil else {
            coverView.image = nil
            return
        }

        CoverImageLoader.shared.load(
            urlString: coverURL,
            allowedDomains: allowedDomains
        ) { [weak self] image in
            guard let self = self,
                  self.representedURL == coverURL else {
                return
            }
            self.coverView.image = image
        }
    }

    func applyPalette() {
        let colors = ThemeManager.shared.palette
        backgroundColor = colors.cellBackground
        contentView.backgroundColor = colors.cellBackground
        titleView.textColor = colors.primaryText
        subtitleView.textColor = colors.secondaryText
        badgeView.backgroundColor = colors.accent
        badgeView.textColor = .white
        tintColor = colors.accent

        let selected = UIView()
        selected.backgroundColor = ThemeManager.shared.isDark
            ? UIColor(white: 0.20, alpha: 1)
            : UIColor(white: 0.90, alpha: 1)
        selectedBackgroundView = selected
    }
}

final class MangaDetailsHeaderCell: UITableViewCell {
    static let reuseIdentifier = "MangaDetailsHeaderCell"

    private let coverView = UIImageView()
    private let sourceIconView = UIImageView()
    private let titleView = UILabel()
    private let metaView = UILabel()
    private let genresView = UILabel()
    private let descriptionView = UILabel()
    private var representedURL: String?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)

        selectionStyle = .none

        coverView.translatesAutoresizingMaskIntoConstraints = false
        coverView.contentMode = .scaleAspectFill
        coverView.clipsToBounds = true
        coverView.layer.cornerRadius = 7

        sourceIconView.translatesAutoresizingMaskIntoConstraints = false
        sourceIconView.contentMode = .scaleAspectFit
        sourceIconView.clipsToBounds = true
        sourceIconView.layer.cornerRadius = 5
        sourceIconView.isHidden = true
        coverView.backgroundColor = UIColor(white: 0.25, alpha: 1)

        titleView.translatesAutoresizingMaskIntoConstraints = false
        titleView.font = UIFont.systemFont(ofSize: 20, weight: .bold)
        titleView.numberOfLines = 3

        metaView.translatesAutoresizingMaskIntoConstraints = false
        metaView.font = UIFont.systemFont(ofSize: 13)
        metaView.numberOfLines = 4

        genresView.translatesAutoresizingMaskIntoConstraints = false
        genresView.font = UIFont.systemFont(ofSize: 12, weight: .medium)
        genresView.numberOfLines = 3

        descriptionView.translatesAutoresizingMaskIntoConstraints = false
        descriptionView.font = UIFont.systemFont(ofSize: 13.5)
        descriptionView.numberOfLines = 0

        contentView.addSubview(coverView)
        contentView.addSubview(sourceIconView)
        contentView.addSubview(titleView)
        contentView.addSubview(metaView)
        contentView.addSubview(genresView)
        contentView.addSubview(descriptionView)

        NSLayoutConstraint.activate([
            coverView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 14),
            coverView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 14),
            coverView.widthAnchor.constraint(equalToConstant: 108),
            coverView.heightAnchor.constraint(equalToConstant: 158),
            sourceIconView.widthAnchor.constraint(equalToConstant: 28),
            sourceIconView.heightAnchor.constraint(equalToConstant: 28),
            sourceIconView.trailingAnchor.constraint(equalTo: coverView.trailingAnchor, constant: 3),
            sourceIconView.bottomAnchor.constraint(equalTo: coverView.bottomAnchor, constant: 3),

            titleView.leadingAnchor.constraint(equalTo: coverView.trailingAnchor, constant: 14),
            titleView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -14),
            titleView.topAnchor.constraint(equalTo: coverView.topAnchor),

            metaView.leadingAnchor.constraint(equalTo: titleView.leadingAnchor),
            metaView.trailingAnchor.constraint(equalTo: titleView.trailingAnchor),
            metaView.topAnchor.constraint(equalTo: titleView.bottomAnchor, constant: 8),

            genresView.leadingAnchor.constraint(equalTo: titleView.leadingAnchor),
            genresView.trailingAnchor.constraint(equalTo: titleView.trailingAnchor),
            genresView.topAnchor.constraint(equalTo: metaView.bottomAnchor, constant: 8),

            descriptionView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 14),
            descriptionView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -14),
            descriptionView.topAnchor.constraint(greaterThanOrEqualTo: coverView.bottomAnchor, constant: 14),
            descriptionView.topAnchor.constraint(greaterThanOrEqualTo: genresView.bottomAnchor, constant: 14),
            descriptionView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -16)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        manga: Manga?,
        fallback: SourceMangaSummary,
        allowedDomains: [String],
        sourceID: String? = nil,
        sourceName: String? = nil
    ) {
        let valueTitle = manga?.title ?? fallback.title
        let coverURL = manga?.cover ?? fallback.cover

        titleView.text = valueTitle
        representedURL = coverURL
        coverView.image = nil
        sourceIconView.image = sourceID.flatMap {
            KeiyoushiSourceIconAssets.image(for: $0)
        }
        sourceIconView.isHidden = sourceIconView.image == nil
        let sourceLine = sourceName.map { "Fonte: " + $0 }

        if let manga = manga {
            var meta: [String] = []
            if let sourceLine = sourceLine { meta.append(sourceLine) }
            if let author = manga.author, !author.isEmpty {
                meta.append("Autor: \(author)")
            }
            if let artist = manga.artist, !artist.isEmpty, artist != manga.author {
                meta.append("Artista: \(artist)")
            }
            meta.append("Status: \(manga.status.rawValue)")
            metaView.text = meta.joined(separator: "\n")
            genresView.text = manga.genres.isEmpty
                ? nil
                : manga.genres.joined(separator: " • ")
            descriptionView.text = manga.description
        } else {
            metaView.text = [sourceLine, "Carregando detalhes…"]
                .compactMap { $0 }.joined(separator: "\n")
            genresView.text = nil
            descriptionView.text = nil
        }

        applyPalette()

        CoverImageLoader.shared.load(
            urlString: coverURL,
            allowedDomains: allowedDomains
        ) { [weak self] image in
            guard let self = self,
                  self.representedURL == coverURL else {
                return
            }
            self.coverView.image = image
        }
    }

    func applyPalette() {
        let colors = ThemeManager.shared.palette
        backgroundColor = colors.cellBackground
        contentView.backgroundColor = colors.cellBackground
        titleView.textColor = colors.primaryText
        metaView.textColor = colors.secondaryText
        genresView.textColor = colors.accent
        descriptionView.textColor = colors.primaryText
    }
}


// Keiyoushi icons are bundled as original PNGs in Assets.xcassets.
// Match the adapter identity, never guess from the source display name.
enum KeiyoushiSourceIconAssets {
    private static let assetBySourceID: [String: String] = [
        "kei.asurascans.en": "KeiAsuraScans",
        "kei.weebcentral.en": "KeiWeebCentral",
        "kei.webtoons.en": "KeiWebtoons",
        "kei.hotcomics": "KeiHotComics",
        "kei.comix": "KeiComix",
        "kei.vortexscans": "KeiVortexScans",
        "kei.toongod": "KeiToonGod",
        "kei.madaradex": "KeiMadaraDex",
        "org.mangareader12.mangadex": "KeiMangaDex"
    ]

    static func image(for sourceID: String) -> UIImage? {
        guard let asset = assetBySourceID[sourceID] else { return nil }
        return UIImage(named: asset)
    }
}

final class SourceIconCell: UITableViewCell {
    static let reuseIdentifier = "SourceIconCell"

    private let iconView = UIImageView()
    private let fallbackLabel = UILabel()
    private let titleView = UILabel()
    private let subtitleView = UILabel()
    private var representedURL: String?
    private var representedSourceID: String?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.contentMode = .scaleAspectFill
        iconView.clipsToBounds = true
        iconView.layer.cornerRadius = 9
        iconView.backgroundColor = UIColor(white: 0.22, alpha: 1)

        fallbackLabel.translatesAutoresizingMaskIntoConstraints = false
        fallbackLabel.font = UIFont.systemFont(ofSize: 15, weight: .bold)
        fallbackLabel.textAlignment = .center
        fallbackLabel.adjustsFontSizeToFitWidth = true
        fallbackLabel.minimumScaleFactor = 0.7
        iconView.addSubview(fallbackLabel)

        titleView.translatesAutoresizingMaskIntoConstraints = false
        titleView.font = UIFont.systemFont(ofSize: 16, weight: .semibold)
        titleView.numberOfLines = 1

        subtitleView.translatesAutoresizingMaskIntoConstraints = false
        subtitleView.font = UIFont.systemFont(ofSize: 12.5)
        subtitleView.numberOfLines = 2

        contentView.addSubview(iconView)
        contentView.addSubview(titleView)
        contentView.addSubview(subtitleView)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            iconView.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 46),
            iconView.heightAnchor.constraint(equalToConstant: 46),

            fallbackLabel.leadingAnchor.constraint(equalTo: iconView.leadingAnchor, constant: 4),
            fallbackLabel.trailingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: -4),
            fallbackLabel.topAnchor.constraint(equalTo: iconView.topAnchor, constant: 4),
            fallbackLabel.bottomAnchor.constraint(equalTo: iconView.bottomAnchor, constant: -4),

            titleView.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 12),
            titleView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -34),
            titleView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 11),

            subtitleView.leadingAnchor.constraint(equalTo: titleView.leadingAnchor),
            subtitleView.trailingAnchor.constraint(equalTo: titleView.trailingAnchor),
            subtitleView.topAnchor.constraint(equalTo: titleView.bottomAnchor, constant: 4),
            subtitleView.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor, constant: -10)
        ])

        applyPalette()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        representedURL = nil
        representedSourceID = nil
        iconView.image = nil
        fallbackLabel.isHidden = false
    }

    func configure(
        title: String,
        subtitle: String?,
        iconURL: String?,
        sourceID: String
    ) {
        titleView.text = title
        subtitleView.text = subtitle
        representedURL = iconURL
        representedSourceID = sourceID
        iconView.image = nil
        iconView.contentMode = .scaleAspectFill
        fallbackLabel.text = initials(for: title)
        fallbackLabel.isHidden = false
        applyPalette()

        // Exact Keiyoushi source asset: available instantly, including offline.
        if let official = KeiyoushiSourceIconAssets.image(for: sourceID) {
            iconView.image = official
            iconView.backgroundColor = .clear
            iconView.contentMode = .scaleAspectFit
            fallbackLabel.isHidden = true
            return
        }

        // Preserve the existing HTTPS icon / initials fallback for other sources.
        CoverImageLoader.shared.load(
            urlString: iconURL,
            allowedDomains: []
        ) { [weak self] image in
            guard let self = self,
                  self.representedURL == iconURL,
                  self.representedSourceID == sourceID else {
                return
            }

            if let image = image {
                self.iconView.image = image
                self.iconView.backgroundColor = .clear
                self.iconView.contentMode = .scaleAspectFit
                self.fallbackLabel.isHidden = true
            }
        }
    }

    func applyPalette() {
        let colors = ThemeManager.shared.palette
        backgroundColor = colors.cellBackground
        contentView.backgroundColor = colors.cellBackground
        titleView.textColor = colors.primaryText
        subtitleView.textColor = colors.secondaryText
        fallbackLabel.textColor = .white
        iconView.backgroundColor = colors.accent
        tintColor = colors.accent

        let selected = UIView()
        selected.backgroundColor = ThemeManager.shared.isDark
            ? UIColor(white: 0.20, alpha: 1)
            : UIColor(white: 0.90, alpha: 1)
        selectedBackgroundView = selected
    }

    private func initials(for title: String) -> String {
        let parts = title
            .split(separator: " ")
            .prefix(2)

        let value = parts.compactMap { $0.first }.map { String($0) }.joined()
        return value.isEmpty ? "S" : value.uppercased()
    }
}
