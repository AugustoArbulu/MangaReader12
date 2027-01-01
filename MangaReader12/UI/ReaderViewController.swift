import UIKit

enum ReaderDisplayMode: Int {
    case pages = 0
    case webtoon = 1
}

enum ReaderError: Error, LocalizedError {
    case invalidImage
    case invalidImageResponse(String)
    case httpStatus(Int)
    case noPages
    case readingProgressUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidImage:
            return "The downloaded page is not a valid image."
        case .invalidImageResponse(let safeDescription):
            return "The downloaded page is not a valid image. " + safeDescription
        case .httpStatus(let status):
            return "Image server returned HTTP \(status)."
        case .noPages:
            return "This chapter returned no pages."
        case .readingProgressUnavailable:
            return "O progresso de leitura está indisponível."
        }
    }
}

// iOS 12 reader image pipeline. File IO, image construction, and the
// scheduling state live on one utility queue; completion always arrives on
// the main queue. Identical requests share one bounded network transfer.
final class ReaderImageLoader {
    private struct PendingPage {
        let key: String
        let page: Page
        let cacheGeneration: UInt64
    }

    private typealias ImageCompletion = (Result<UIImage, Error>) -> Void
    private let client: HTTPClient
    private let mangaDexCompatibility: Bool
    private let memoryCache = NSCache<NSString, UIImage>()
    private let fileManager: FileManager
    private let diskCacheDirectory: URL?
    private static let workQueue = DispatchQueue(
        label: "com.mangareader12.reader-image-cache", qos: .userInitiated
    )
    private static var diskCacheGeneration: UInt64 = 0
    private var memoryCacheGeneration: UInt64?
    private let maxConcurrentTransfers: Int
    private var activeTransfers = 0
    private var pending: [PendingPage] = []
    private var waiting: [String: [ImageCompletion]] = [:]
    private var memoryWarningObserver: NSObjectProtocol?

    init(
        manifest: SourceManifest,
        fileManager: FileManager = .default,
        lightMode: Bool = ReaderPreferences.shared.lightMode,
        originPolicy: HTTPPolicy? = nil
    ) {
        self.fileManager = fileManager
        self.mangaDexCompatibility = manifest.id == MangaDexPublicHTTPS.sourceID
        self.maxConcurrentTransfers = lightMode ? 1 : 3
        self.client = HTTPClient(
            policy: originPolicy ?? HTTPPolicy(
                allowedDomains: manifest.domains,
                timeout: 25,
                maxRedirects: 5,
                maxResponseBytes: 20 * 1024 * 1024
            ), cookieStorage: originPolicy == nil ? .shared : nil
        )

        // Count-only caching allows 18 tall webtoon strips to exhaust RAM.
        // NSCache uses the estimated decoded pixel footprint (not JPEG bytes).
        memoryCache.countLimit = lightMode ? 3 : 8
        memoryCache.totalCostLimit = (lightMode ? 24 : 48) * 1024 * 1024
        diskCacheDirectory = Self.diskCacheDirectory(fileManager: fileManager)

        Self.workQueue.async { [weak self] in
            guard let self = self, let directory = self.diskCacheDirectory else { return }
            try? self.fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            _ = Self.trimDiskCache(
                at: directory, fileManager: self.fileManager, maxFiles: 160,
                maxBytes: ReaderPreferences.shared.imageCacheLimit.bytes
            )
        }
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Self.workQueue.async { [weak self] in
                self?.memoryCache.removeAllObjects()
            }
        }
    }

    deinit {
        if let token = memoryWarningObserver {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func load(
        page: Page,
        completion: @escaping (Result<UIImage, Error>) -> Void
    ) {
        Self.workQueue.async { [weak self] in
            self?.loadOnWorker(page: page, completion: completion)
        }
    }

    func prefetch(page: Page) {
        load(page: page) { _ in }
    }

    // Only called on workQueue. The existing HTTPS/domain policy is applied
    // even for disk hits. Local downloaded pages remain usable offline.
    private func loadOnWorker(page: Page, completion: @escaping ImageCompletion) {
        let fileURL = URL(string: page.imageUrl)
        let isLocalFile = fileURL?.isFileURL == true
        if !isLocalFile {
            do {
                _ = try client.policy.validatedURL(page.imageUrl)
            } catch {
                deliver(.failure(error), to: [completion])
                return
            }
        }

        // Source domain scope and request headers are part of this digest:
        // another source/Referer cannot reuse cached content for the same URL.
        // Raw auth headers and URLs are never stored as cache filenames.
        let key = cacheKey(for: page)
        if memoryCacheGeneration != Self.diskCacheGeneration {
            memoryCache.removeAllObjects()
            memoryCacheGeneration = Self.diskCacheGeneration
        }
        if let image = memoryCache.object(forKey: key as NSString) {
            deliver(.success(image), to: [completion])
            return
        }

        if waiting[key] != nil {
            waiting[key]?.append(completion)
            return
        }

        if isLocalFile, let url = fileURL {
            do {
                let data = try Data(contentsOf: url)
                guard let image = ImageCompatibilityDecoder.page(data) else {
                    deliver(.failure(ReaderError.invalidImage), to: [completion])
                    return
                }
                remember(image, for: key)
                deliver(.success(image), to: [completion])
            } catch {
                deliver(.failure(error), to: [completion])
            }
            return
        }

        if ReaderPreferences.shared.imageCacheLimit != .disabled,
           let diskURL = cacheFileURL(for: key),
           let data = try? Data(contentsOf: diskURL) {
            if let image = ImageCompatibilityDecoder.page(data) {
                remember(image, for: key)
                deliver(.success(image), to: [completion])
                return
            }
            // Corrupt cached files must not repeatedly block a valid fetch.
            try? fileManager.removeItem(at: diskURL)
        }

        waiting[key] = [completion]
        pending.append(PendingPage(
            key: key, page: page, cacheGeneration: Self.diskCacheGeneration
        ))
        startPendingTransfers()
    }

    // Coalesce identical requests and cap concurrent transfers per reader.
    private func startPendingTransfers() {
        while activeTransfers < maxConcurrentTransfers && !pending.isEmpty {
            let request = pending.removeFirst()
            activeTransfers += 1
            client.sendReadingRequest(
                HTTPRequest(
                    method: "GET",
                    url: request.page.imageUrl,
                    headers: request.page.headers
                ),
                mangaDexCompatibility: mangaDexCompatibility
            ) { [weak self] result in
                Self.workQueue.async { [weak self] in
                    self?.finish(request, result: result)
                }
            }
        }
    }

    private func finish(
        _ request: PendingPage,
        result: Result<HTTPResponse, Error>
    ) {
        activeTransfers = max(0, activeTransfers - 1)
        let output: Result<UIImage, Error>
        switch result {
        case .success(let response):
            if !(200..<300).contains(response.statusCode) {
                output = .failure(ReaderError.httpStatus(response.statusCode))
            } else if let image = ImageCompatibilityDecoder.page(response.data) {
                if request.cacheGeneration == Self.diskCacheGeneration {
                    remember(image, for: request.key)
                    cacheOnDisk(response.data, key: request.key)
                }
                output = .success(image)
            } else {
                output = .failure(ReaderError.invalidImageResponse(
                    ImageResponseDiagnostics.summary(
                        data: response.data,
                        headers: response.headers,
                        status: response.statusCode,
                        url: request.page.imageUrl
                    )
                ))
            }
        case .failure(let error):
            output = .failure(error)
        }

        if let completions = waiting.removeValue(forKey: request.key) {
            deliver(output, to: completions)
        }
        startPendingTransfers()
    }

    private func remember(_ image: UIImage, for key: String) {
        // Even a small compressed JPEG may expand to tens of MB of pixels.
        let pixelWidth = image.size.width * image.scale
        let pixelHeight = image.size.height * image.scale
        guard pixelWidth.isFinite, pixelHeight.isFinite else { return }
        let width = Int(max(1, min(32_000, pixelWidth)))
        let height = Int(max(1, min(32_000, pixelHeight)))
        memoryCache.setObject(
            image, forKey: key as NSString, cost: width * height * 4
        )
    }

    private func deliver(
        _ result: Result<UIImage, Error>,
        to completions: [ImageCompletion]
    ) {
        DispatchQueue.main.async {
            completions.forEach { $0(result) }
        }
    }

    private func cacheKey(for page: Page) -> String {
        let scope = client.policy.allowedDomains.sorted().joined(separator: ",")
        let headers = page.headers.keys.sorted().map {
            $0.lowercased() + ":" + (page.headers[$0] ?? "")
        }.joined(separator: "\u{0}")
        let input = page.imageUrl + "\u{0}" + scope + "\u{0}" + headers
        return SHA256Digest.hex(Data(input.utf8))
    }

    private func cacheFileURL(for key: String) -> URL? {
        guard let directory = diskCacheDirectory else { return nil }
        return directory.appendingPathComponent(key + ".bin")
    }

    private static func diskCacheDirectory(fileManager: FileManager) -> URL? {
        return fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("MangaReader12", isDirectory: true)
            .appendingPathComponent("ReaderImageCache", isDirectory: true)
    }

    static func applyDiskCacheLimit() {
        workQueue.async {
            let fileManager = FileManager.default
            guard let directory = diskCacheDirectory(fileManager: fileManager),
                  fileManager.fileExists(atPath: directory.path) else { return }
            _ = trimDiskCache(
                at: directory, fileManager: fileManager, maxFiles: 160,
                maxBytes: ReaderPreferences.shared.imageCacheLimit.bytes
            )
        }
    }

    static func clearDiskCache(at directory: URL, fileManager: FileManager) throws {
        try workQueue.sync {
            diskCacheGeneration &+= 1
            if fileManager.fileExists(atPath: directory.path) {
                try fileManager.removeItem(at: directory)
            }
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    private func cacheOnDisk(_ data: Data, key: String) {
        let budget = ReaderPreferences.shared.imageCacheLimit.bytes
        guard data.count <= budget, budget > 0,
              let directory = diskCacheDirectory,
              let url = cacheFileURL(for: key),
              Self.trimDiskCache(at: directory, fileManager: fileManager,
                                 maxFiles: 159, maxBytes: budget - data.count) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private static func trimDiskCache(
        at directory: URL, fileManager: FileManager, maxFiles: Int, maxBytes: Int
    ) -> Bool {
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return false }

        let entries: [(url: URL, size: Int, date: Date)] = files.compactMap { url in
            guard let values = try? url.resourceValues(
                forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
            ), values.isRegularFile == true else { return nil }
            return (url, max(0, values.fileSize ?? 0),
                values.contentModificationDate ?? .distantPast)
        }
        var totalBytes = entries.reduce(0) { $0 + $1.size }
        var totalFiles = entries.count
        for entry in entries.sorted(by: { $0.date < $1.date }) {
            guard totalFiles > maxFiles || totalBytes > maxBytes else { break }
            do {
                try fileManager.removeItem(at: entry.url)
                totalFiles -= 1
                totalBytes -= entry.size
            } catch {
                // Failure to trim disk cache must not block the reader.
            }
        }
        return totalFiles <= maxFiles && totalBytes <= maxBytes
    }
}

final class ReaderPageCell: UICollectionViewCell, UIScrollViewDelegate {
    static let reuseIdentifier = "ReaderPageCell"

    private let zoomScrollView = UIScrollView()
    private let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .whiteLarge)
    private let errorLabel = UILabel()
    private let retryButton = UIButton(type: .system)
    private var retry: (() -> Void)?
    private var loadToken: UUID?
    private var scaleMode: ReaderScaleMode = .fitScreen
    private var isWebtoon = false
    private var webtoonWidthFraction: CGFloat = 1
    private var trimMargins = false
    private var originalImage: UIImage?
    private var lastViewportSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)

        backgroundColor = .black
        contentView.backgroundColor = .black

        zoomScrollView.delegate = self
        zoomScrollView.minimumZoomScale = 1
        zoomScrollView.maximumZoomScale = 4
        zoomScrollView.showsHorizontalScrollIndicator = false
        zoomScrollView.showsVerticalScrollIndicator = false
        contentView.addSubview(zoomScrollView)

        imageView.contentMode = .scaleAspectFit
        imageView.backgroundColor = .black
        zoomScrollView.addSubview(imageView)

        spinner.hidesWhenStopped = true
        contentView.addSubview(spinner)

        errorLabel.textColor = .white
        errorLabel.font = UIFont.systemFont(ofSize: 13)
        errorLabel.textAlignment = .center
        errorLabel.numberOfLines = 0
        errorLabel.isHidden = true
        contentView.addSubview(errorLabel)
        retryButton.setTitle("Tentar novamente", for: .normal)
        retryButton.isHidden = true
        retryButton.addTarget(self, action: #selector(retryTapped), for: .touchUpInside)
        contentView.addSubview(retryButton)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        loadToken = nil
        retry = nil
        retryButton.isHidden = true
        spinner.stopAnimating()
        imageView.image = nil
        originalImage = nil
        isWebtoon = false
        webtoonWidthFraction = 1
        zoomScrollView.isScrollEnabled = true
        errorLabel.isHidden = true
        errorLabel.text = nil
        zoomScrollView.zoomScale = 1
        zoomScrollView.contentInset = .zero
        zoomScrollView.contentSize = .zero
        lastViewportSize = .zero
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        zoomScrollView.frame = contentView.bounds
        if lastViewportSize != contentView.bounds.size {
            lastViewportSize = contentView.bounds.size
            layoutImage(resetZoom: true)
        }
        spinner.center = CGPoint(
            x: contentView.bounds.midX,
            y: contentView.bounds.midY
        )
        errorLabel.frame = contentView.bounds.insetBy(dx: 12, dy: 0)
            .offsetBy(dx: 0, dy: -22)
        retryButton.frame = CGRect(
            x: 0, y: contentView.bounds.midY + 8,
            width: contentView.bounds.width, height: 44
        )
    }

    func configure(
        page: Page,
        loader: ReaderImageLoader,
        zoomEnabled: Bool,
        scaleMode: ReaderScaleMode,
        webtoonMode: Bool,
        webtoonWidthFraction: CGFloat,
        trimMargins: Bool,
        backgroundColor: UIColor,
        foregroundColor: UIColor,
        imageLoaded: @escaping (UIImage) -> Void
    ) {
        let token = UUID()
        loadToken = token
        self.scaleMode = scaleMode
        self.isWebtoon = webtoonMode
        self.webtoonWidthFraction = min(1, max(0.60, webtoonWidthFraction))
        self.trimMargins = trimMargins
        originalImage = nil
        imageView.image = nil
        errorLabel.isHidden = true
        zoomScrollView.zoomScale = 1
        zoomScrollView.maximumZoomScale = zoomEnabled ? 4 : 1
        // In continuous-strip mode only the outer collection scrolls vertically.
        zoomScrollView.isScrollEnabled = !webtoonMode
        self.backgroundColor = backgroundColor
        contentView.backgroundColor = backgroundColor
        zoomScrollView.backgroundColor = backgroundColor
        imageView.backgroundColor = backgroundColor
        errorLabel.textColor = foregroundColor
        spinner.color = foregroundColor
        retryButton.tintColor = foregroundColor
        retry = { [weak self, weak loader] in
            guard let self = self, let loader = loader, self.loadToken == token else { return }
            self.requestImage(page, using: loader, token: token, imageLoaded: imageLoaded)
        }
        retryTapped()
    }

    @objc private func retryTapped() {
        retry?()
    }

    private func requestImage(
        _ page: Page,
        using loader: ReaderImageLoader,
        token: UUID,
        imageLoaded: @escaping (UIImage) -> Void
    ) {
        retryButton.isHidden = true
        errorLabel.isHidden = true
        spinner.startAnimating()
        loader.load(page: page) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self,
                      self.loadToken == token else {
                    return
                }

                self.spinner.stopAnimating()

                switch result {
                case .success(let image):
                    self.originalImage = image
                    self.imageView.image = self.transformedImage()
                    self.layoutImage(resetZoom: true)
                    imageLoaded(image)

                case .failure(let error):
                    self.errorLabel.text = error.localizedDescription
                    self.errorLabel.isHidden = false
                    self.retryButton.isHidden = false
                }
            }
        }
    }

    // CGImage cropping is a view-only operation; original local/remote
    // images and the page cache are never rewritten. Disable for Webtoon,
    // where a crop could remove meaningful art at strip boundaries.
    private func transformedImage() -> UIImage? {
        guard let image = originalImage else { return nil }
        guard trimMargins, let cg = image.cgImage,
              cg.width >= 80, cg.height >= 80 else { return image }
        let x = max(1, Int(Double(cg.width) * 0.03))
        let y = max(1, Int(Double(cg.height) * 0.03))
        let rect = CGRect(
            x: CGFloat(x), y: CGFloat(y),
            width: CGFloat(cg.width - 2 * x),
            height: CGFloat(cg.height - 2 * y)
        )
        guard let cropped = cg.cropping(to: rect) else { return image }
        return UIImage(cgImage: cropped, scale: image.scale,
                       orientation: image.imageOrientation)
    }

    private func layoutImage(resetZoom: Bool) {
        guard let image = imageView.image, image.size.width > 0, image.size.height > 0 else {
            imageView.frame = zoomScrollView.bounds
            zoomScrollView.contentSize = zoomScrollView.bounds.size
            return
        }

        let viewport = zoomScrollView.bounds.size
        let width = max(1, viewport.width)
        let height = max(1, viewport.height)
        let horizontal = width / image.size.width
        let vertical = height / image.size.height
        let factor: CGFloat
        switch scaleMode {
        case .fitScreen: factor = min(horizontal, vertical)
        case .fitWidth:
            factor = horizontal * (isWebtoon ? webtoonWidthFraction : 1)
        case .fitHeight: factor = vertical
        case .original: factor = 1
        }

        if resetZoom {
            zoomScrollView.setZoomScale(1, animated: false)
        }

        let scaledSize = CGSize(
            width: max(1, image.size.width * factor),
            height: max(1, image.size.height * factor)
        )
        // The image is centered horizontally within the full-width cell.
        // Its collection height is adjusted by the very same width fraction.
        let imageX = isWebtoon ? max(0, (viewport.width - scaledSize.width) / 2) : 0
        imageView.frame = CGRect(
            origin: CGPoint(x: imageX, y: 0), size: scaledSize
        )
        zoomScrollView.contentSize = isWebtoon
            ? CGSize(width: viewport.width,
                     height: max(viewport.height, scaledSize.height))
            : scaledSize
        centerImage()
    }

    private func centerImage() {
        if isWebtoon {
            // Horizontal centering lives in imageView.frame, not a scroll inset:
            // insets would double-shift narrow Webtoon strips in landscape.
            zoomScrollView.contentInset = .zero
            return
        }
        let viewSize = zoomScrollView.bounds.size
        let imageSize = imageView.frame.size
        let vertical = max(0, (viewSize.height - imageSize.height) / 2)
        let horizontal = max(0, (viewSize.width - imageSize.width) / 2)
        zoomScrollView.contentInset = UIEdgeInsets(
            top: vertical, left: horizontal,
            bottom: vertical, right: horizontal
        )
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerImage()
    }

    func setScaleMode(_ mode: ReaderScaleMode) {
        scaleMode = mode
        // Update the image already displayed without reloading the chapter,
        // moving the collection, or triggering image downloads.
        layoutImage(resetZoom: true)
    }

    func setWebtoonWidthFraction(_ fraction: CGFloat) {
        guard isWebtoon else { return }
        let adjusted = min(1, max(0.60, fraction))
        guard abs(adjusted - webtoonWidthFraction) > 0.001 else { return }
        webtoonWidthFraction = adjusted
        // Only layout changes: no image decode, download or persistence writes.
        layoutImage(resetZoom: true)
    }

    func toggleZoom(at point: CGPoint) {
        guard zoomScrollView.maximumZoomScale > 1 else { return }
        if zoomScrollView.zoomScale > 1.05 {
            zoomScrollView.setZoomScale(1, animated: true)
            return
        }
        // Focus on the actual double-tap location, not always image center.
        // No new full-resolution image is decoded for this zoom operation.
        let target: CGFloat = 2.5
        let focus = zoomScrollView.convert(point, from: contentView)
        let targetSize = CGSize(
            width: zoomScrollView.bounds.width / target,
            height: zoomScrollView.bounds.height / target
        )
        let rect = CGRect(
            x: focus.x - targetSize.width / 2,
            y: focus.y - targetSize.height / 2,
            width: targetSize.width, height: targetSize.height
        )
        zoomScrollView.zoom(to: rect, animated: true)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        return imageView
    }
}

private final class ReaderSpreadCell: UICollectionViewCell {
    static let reuseIdentifier = "ReaderSpreadCell"
    let first = ReaderPageCell(frame: .zero)
    let second = ReaderPageCell(frame: .zero)
    var rightToLeft = false
    var paired = false {
        didSet { second.isHidden = !paired }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.addSubview(first)
        contentView.addSubview(second)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        first.prepareForReuse()
        second.prepareForReuse()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        let width = paired ? bounds.width / 2 : bounds.width
        first.frame = CGRect(x: paired && rightToLeft ? width : 0, y: 0,
                             width: width, height: bounds.height)
        second.frame = CGRect(x: rightToLeft ? 0 : width, y: 0,
                              width: width, height: bounds.height)
    }
}

final class ReaderViewController: UIViewController,
    UICollectionViewDataSource,
    UICollectionViewDelegateFlowLayout,
    UICollectionViewDataSourcePrefetching,
    UIScrollViewDelegate,
    UIGestureRecognizerDelegate {

    private let sourceID: String
    private let manga: Manga
    private var chapter: Chapter
    private var pages: [Page]
    private let imageLoader: ReaderImageLoader
    private let progressRepository: ReadingProgressRepository?
    private let originalBrightness: CGFloat
    private let originalIdleTimerDisabled: Bool
    private let preferences = ReaderPreferences.shared
    private let chaptersInReadingOrder: [Chapter]
    private let chapterGroup: ChapterGroupPreference?
    private var findingNextUnread = false
    private let pageResolver: ((Chapter, @escaping (Result<[Page], Error>) -> Void) -> Void)?

    private let layout = UICollectionViewFlowLayout()
    private lazy var collectionView = UICollectionView(
        frame: .zero,
        collectionViewLayout: layout
    )
    private let modeControl = UISegmentedControl(items: ["Páginas", "Webtoon"])
    private let controlsView = UIView()
    private let pageNavigationView = UIView()
    private let pageNavigationSlider = UISlider()
    private let pageNavigationLabel = UILabel()
    private let previousChapterButton = UIButton(type: .system)
    private let nextChapterButton = UIButton(type: .system)
    private var isScrubbingPage = false
    private let brightnessSlider = UISlider()
    private let brightnessLabel = UILabel()
    private let directionButton = UIButton(type: .system)
    private let scaleComparisonView = UIView()
    private let scaleComparisonLabel = UILabel()
    private let scaleComparisonControl = UISegmentedControl(
        items: ["Tela", "Largura", "Altura", "Original"]
    )
    private let scaleComparisonCloseButton = UIButton(type: .system)

    private var displayMode: ReaderDisplayMode = ReaderPreferences.shared.displayMode
    private var pageDirection: ReaderPageDirection
    private var aspectRatios: [Int: CGFloat] = [:]
    private var spreadRows: [Range<Int>]?
    private var spreadRefreshScheduled = false
    private var lastPersistedIndex = -1
    private var lastPersistedFraction: CGFloat?
    private var lastPersistedEnd: Bool?
    private var pendingWebtoonAnchor: (index: Int, progress: CGFloat)?
    private static let progressQueue = DispatchQueue(label: "com.mangareader12.reading-progress", qos: .utility)
    private var initialPageIndex = 0
    private var didRestoreInitialPage = false
    private var controlsHidden = false
    private var scaleMode: ReaderScaleMode
    private var webtoonWidth: ReaderWebtoonWidth
    private var workSettings: ReaderWorkPreferences?
    private let lightMode: Bool
    private var lastAppliedWebtoonFraction: CGFloat = -1
    private var isChangingChapter = false
    private var prefetchingChapterID: String?
    private var attemptedPreloadChapterID: String?
    private var prefetchedChapterID: String?
    private var prefetchedChapterPages: [Page] = []

    init(
        sourceID: String,
        manga: Manga,
        chapter: Chapter,
        pages: [Page],
        manifest: SourceManifest,
        chapters: [Chapter] = [],
        originPolicy: HTTPPolicy? = nil,
        resolvePages: ((Chapter, @escaping (Result<[Page], Error>) -> Void) -> Void)? = nil
    ) {
        self.sourceID = sourceID
        self.manga = manga
        let settings = ReaderPreferences.shared
        let workSettings = settings.workPreferences(sourceID: sourceID, mangaID: manga.id)
        self.workSettings = workSettings
        self.displayMode = settings.displayMode(sourceID: sourceID, mangaID: manga.id)
        self.pageDirection = workSettings?.pageDirection.flatMap(ReaderPageDirection.init(rawValue:))
            ?? settings.pageDirection
        self.scaleMode = workSettings?.scaleMode.flatMap(ReaderScaleMode.init(rawValue:))
            ?? settings.scaleMode
        self.webtoonWidth = workSettings?.webtoonWidth.flatMap(ReaderWebtoonWidth.init(rawValue:))
            ?? settings.webtoonWidth
        self.lightMode = settings.lightMode
        self.chapter = chapter
        self.pages = pages
        self.chaptersInReadingOrder = ChapterReadingOrder.ordered(chapters)
        self.chapterGroup = ReadingOrganizationStore.shared.group(
            for: ReadingWorkIdentity(sourceID: sourceID, mangaID: manga.id)
        )
        self.pageResolver = resolvePages
        self.imageLoader = ReaderImageLoader(
            manifest: manifest, lightMode: settings.lightMode, originPolicy: originPolicy
        )
        self.progressRepository = try? ReadingProgressRepository.defaultRepository()
        self.originalBrightness = UIScreen.main.brightness
        self.originalIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        NotificationCenter.default.addObserver(
            self, selector: #selector(saveVisibleProgress),
            name: UIApplication.willResignActiveNotification, object: nil
        )

        title = chapter.name
        let background = readerBackgroundColor()
        view.backgroundColor = background

        layout.minimumLineSpacing = displayMode == .webtoon && preferences.webtoonGapEnabled ? 8 : 0
        layout.minimumInteritemSpacing = 0
        layout.scrollDirection = displayMode == .pages ? .horizontal : .vertical

        collectionView.translatesAutoresizingMaskIntoConstraints = false
        collectionView.backgroundColor = background
        collectionView.dataSource = self
        collectionView.isPrefetchingEnabled = !lightMode
        collectionView.prefetchDataSource = lightMode ? nil : self
        collectionView.delegate = self
        collectionView.isPagingEnabled = displayMode == .pages
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.showsVerticalScrollIndicator = false
        collectionView.register(
            ReaderPageCell.self,
            forCellWithReuseIdentifier: ReaderPageCell.reuseIdentifier
        )
        collectionView.register(
            ReaderSpreadCell.self, forCellWithReuseIdentifier: ReaderSpreadCell.reuseIdentifier
        )
        view.addSubview(collectionView)

        configureControls()
        configurePageNavigation()
        configureScaleComparison()
        configureGestures()

        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            controlsView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            controlsView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            controlsView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            controlsView.heightAnchor.constraint(equalToConstant: 48),

            pageNavigationView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pageNavigationView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pageNavigationView.bottomAnchor.constraint(equalTo: controlsView.topAnchor),
            pageNavigationView.heightAnchor.constraint(equalToConstant: 50),

            previousChapterButton.leadingAnchor.constraint(
                equalTo: pageNavigationView.leadingAnchor, constant: 8
            ),
            previousChapterButton.centerYAnchor.constraint(
                equalTo: pageNavigationView.centerYAnchor
            ),
            previousChapterButton.widthAnchor.constraint(equalToConstant: 54),
            nextChapterButton.trailingAnchor.constraint(
                equalTo: pageNavigationView.trailingAnchor, constant: -8
            ),
            nextChapterButton.centerYAnchor.constraint(
                equalTo: pageNavigationView.centerYAnchor
            ),
            nextChapterButton.widthAnchor.constraint(equalToConstant: 54),
            pageNavigationLabel.trailingAnchor.constraint(
                equalTo: nextChapterButton.leadingAnchor, constant: -6
            ),
            pageNavigationLabel.centerYAnchor.constraint(
                equalTo: pageNavigationView.centerYAnchor
            ),
            pageNavigationLabel.widthAnchor.constraint(equalToConstant: 56),
            pageNavigationSlider.leadingAnchor.constraint(
                equalTo: previousChapterButton.trailingAnchor, constant: 9
            ),
            pageNavigationSlider.trailingAnchor.constraint(
                equalTo: pageNavigationLabel.leadingAnchor, constant: -8
            ),
            pageNavigationSlider.centerYAnchor.constraint(
                equalTo: pageNavigationView.centerYAnchor
            ),

            scaleComparisonView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scaleComparisonView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scaleComparisonView.bottomAnchor.constraint(equalTo: pageNavigationView.topAnchor),
            scaleComparisonView.heightAnchor.constraint(equalToConstant: 84),

            scaleComparisonLabel.leadingAnchor.constraint(
                equalTo: scaleComparisonView.leadingAnchor, constant: 14
            ),
            scaleComparisonLabel.topAnchor.constraint(
                equalTo: scaleComparisonView.topAnchor, constant: 7
            ),

            scaleComparisonCloseButton.trailingAnchor.constraint(
                equalTo: scaleComparisonView.trailingAnchor, constant: -14
            ),
            scaleComparisonCloseButton.centerYAnchor.constraint(
                equalTo: scaleComparisonLabel.centerYAnchor
            ),

            scaleComparisonControl.leadingAnchor.constraint(
                equalTo: scaleComparisonView.leadingAnchor, constant: 12
            ),
            scaleComparisonControl.trailingAnchor.constraint(
                equalTo: scaleComparisonView.trailingAnchor, constant: -12
            ),
            scaleComparisonControl.bottomAnchor.constraint(
                equalTo: scaleComparisonView.bottomAnchor, constant: -8
            ),
            scaleComparisonControl.heightAnchor.constraint(equalToConstant: 32),

            brightnessLabel.leadingAnchor.constraint(equalTo: controlsView.leadingAnchor, constant: 14),
            brightnessLabel.centerYAnchor.constraint(equalTo: controlsView.centerYAnchor),
            brightnessLabel.widthAnchor.constraint(equalToConstant: 58),

            brightnessSlider.leadingAnchor.constraint(equalTo: brightnessLabel.trailingAnchor, constant: 8),
            brightnessSlider.trailingAnchor.constraint(equalTo: directionButton.leadingAnchor, constant: -10),
            brightnessSlider.centerYAnchor.constraint(equalTo: controlsView.centerYAnchor),

            directionButton.trailingAnchor.constraint(equalTo: controlsView.trailingAnchor, constant: -12),
            directionButton.centerYAnchor.constraint(equalTo: controlsView.centerYAnchor),
            directionButton.widthAnchor.constraint(equalToConstant: 66)
        ])

        modeControl.selectedSegmentIndex = displayMode.rawValue
        modeControl.addTarget(
            self,
            action: #selector(modeChanged),
            for: .valueChanged
        )
        navigationItem.titleView = modeControl
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "Opções",
            style: .plain,
            target: self,
            action: #selector(optionsTapped)
        )

        applyPageDirection()
        loadInitialProgress()
        updatePagePrompt()
        UIApplication.shared.isIdleTimerDisabled = preferences.keepScreenOn
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if !didRestoreInitialPage, rebuildSpreads(for: view.bounds.size) {
            collectionView.reloadData()
        }
        if displayMode == .webtoon {
            let fraction = effectiveWebtoonWidthFraction()
            if abs(fraction - lastAppliedWebtoonFraction) > 0.001 {
                lastAppliedWebtoonFraction = fraction
                for case let cell as ReaderPageCell in collectionView.visibleCells {
                    cell.setWebtoonWidthFraction(fraction)
                }
            }
        }
        layout.invalidateLayout()
    }

    override func viewWillTransition(
        to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator
    ) {
        let page = currentPageIndex()
        let anchor = captureWebtoonPosition()
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            guard let self = self else { return }
            if self.rebuildSpreads(for: size) {
                self.collectionView.reloadData()
            }
            self.layout.invalidateLayout()
            if let anchor = anchor {
                self.collectionView.layoutIfNeeded()
                self.restoreWebtoonPosition(anchor)
            } else {
                self.scrollToPage(page)
            }
            self.updatePagePrompt()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)

        guard !didRestoreInitialPage,
              !pages.isEmpty else {
            return
        }

        didRestoreInitialPage = true
        let index = min(max(0, initialPageIndex), pages.count - 1)

        collectionView.layoutIfNeeded()
        collectionView.scrollToItem(
            at: IndexPath(item: item(forPage: index), section: 0),
            at: displayMode == .pages ? .centeredHorizontally : .top,
            animated: false
        )
        updatePagePrompt()
        persistProgress(index: index)
        prefetchUpcomingChapterIfNeeded()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        saveVisibleProgress()

        if isMovingFromParent || navigationController?.isBeingDismissed == true {
            scaleComparisonView.isHidden = true
            UIScreen.main.brightness = originalBrightness
            UIApplication.shared.isIdleTimerDisabled = originalIdleTimerDisabled
            navigationController?.setNavigationBarHidden(false, animated: false)
        }
    }

    @objc private func saveVisibleProgress() {
        guard didRestoreInitialPage, viewIfLoaded?.window != nil else { return }
        persistProgress(index: currentPageIndex())
    }

    private func configureGestures() {
        let singleTap = UITapGestureRecognizer(
            target: self,
            action: #selector(handleReaderTap(_:))
        )
        singleTap.numberOfTapsRequired = 1
        singleTap.cancelsTouchesInView = false
        singleTap.delegate = self

        let doubleTap = UITapGestureRecognizer(
            target: self,
            action: #selector(handleReaderDoubleTap(_:))
        )
        doubleTap.numberOfTapsRequired = 2
        doubleTap.cancelsTouchesInView = false
        doubleTap.delegate = self

        singleTap.require(toFail: doubleTap)
        view.addGestureRecognizer(singleTap)
        view.addGestureRecognizer(doubleTap)
    }

    // The reader owns root-level tap recognizers for its left/center/right
    // navigation zones. Those recognizers must never react to controls
    // placed over the image (especially the central scale selector).
    // Delegate filtering runs before recognizing either single or double taps.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldReceive touch: UITouch
    ) -> Bool {
        let location = touch.location(in: view)
        if (!scaleComparisonView.isHidden &&
            scaleComparisonView.frame.contains(location)) ||
           (!pageNavigationView.isHidden &&
            pageNavigationView.frame.contains(location)) ||
           (!controlsView.isHidden &&
            controlsView.frame.contains(location)) {
            return false
        }

        // Also respect controls added by future in-reader overlays.
        var candidate = touch.view
        while let current = candidate {
            if current is UIControl {
                return false
            }
            candidate = current.superview
        }

        return true
    }

    @objc private func handleReaderDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard preferences.doubleTapZoomEnabled,
              displayMode == .pages else {
            return
        }

        let index = currentPageIndex()
        let item = collectionView.cellForItem(at: IndexPath(item: item(forPage: index), section: 0))
        let cell: ReaderPageCell?
        if let spread = item as? ReaderSpreadCell {
            let point = gesture.location(in: spread.contentView)
            cell = spread.paired && spread.second.frame.contains(point) ? spread.second : spread.first
        } else {
            cell = item as? ReaderPageCell
        }
        if let cell = cell { cell.toggleZoom(at: gesture.location(in: cell.contentView)) }
    }

    @objc private func handleReaderTap(_ gesture: UITapGestureRecognizer) {
        guard preferences.tapZonesEnabled else {
            return
        }

        let point = gesture.location(in: view)
        let width = max(1, view.bounds.width)

        if displayMode == .webtoon || point.x >= width / 3 && point.x <= width * 2 / 3 {
            toggleControls()
            return
        }

        let leftSide = point.x < width / 3
        let shouldAdvance: Bool

        if pageDirection == .rightToLeft {
            shouldAdvance = leftSide
        } else {
            shouldAdvance = !leftSide
        }

        movePage(forward: shouldAdvance)
    }

    private func movePage(forward: Bool) {
        guard displayMode == .pages, !pages.isEmpty else { return }

        let current = currentPageIndex()
        let targetItem = item(forPage: current) + (forward ? 1 : -1)
        guard (0..<(spreadRows?.count ?? pages.count)).contains(targetItem) else { return }
        let target = pageRange(forItem: targetItem).lowerBound

        collectionView.scrollToItem(
            at: IndexPath(item: targetItem, section: 0),
            at: .centeredHorizontally,
            animated: true
        )
        persistProgress(index: target)
        if target >= pages.count - 2 { prefetchUpcomingChapterIfNeeded(for: target) }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.updatePagePrompt()
        }
    }

    private func adjacentChapter(forward: Bool) -> Chapter? {
        guard let index = chaptersInReadingOrder.firstIndex(where: { $0.id == chapter.id }) else {
            return nil
        }
        let target = index + (forward ? 1 : -1)
        guard chaptersInReadingOrder.indices.contains(target) else { return nil }
        return chaptersInReadingOrder[target]
    }

    @objc private func optionsTapped() {
        let sheet = UIAlertController(
            title: "Leitor", message: nil,
            preferredStyle: .actionSheet
        )
        if let previous = adjacentChapter(forward: false) {
            sheet.addAction(UIAlertAction(
                title: "Anterior: \(previous.name)",
                style: .default
            ) { [weak self] _ in self?.changeChapter(to: previous) })
        }
        if let next = adjacentChapter(forward: true) {
            sheet.addAction(UIAlertAction(
                title: "Próximo: \(next.name)",
                style: .default
            ) { [weak self] _ in self?.changeChapter(to: next) })
        }
        if pageResolver != nil && adjacentChapter(forward: true) != nil {
            sheet.addAction(UIAlertAction(title: "Próximo não lido", style: .default) { [weak self] _ in
                self?.openNextUnreadChapter()
            })
        }
        if displayMode == .pages {
            if traitCollection.userInterfaceIdiom == .pad {
                let enabled = workSettings?.twoPageLandscape == 1
                sheet.addAction(UIAlertAction(
                    title: enabled ? "Usar uma página" : "Duas páginas na horizontal",
                    style: .default
                ) { [weak self] _ in
                    guard let self = self else { return }
                    self.saveWorkSetting(\.twoPageLandscape, value: enabled ? 0 : 1)
                    self.refreshSpreads()
                })
            }
            sheet.addAction(UIAlertAction(
                title: "Comparar escalas: \(scaleMode.title)",
                style: .default
            ) { [weak self] _ in self?.showScaleComparison() })
        } else {
            sheet.addAction(UIAlertAction(
                title: "Largura Webtoon: \(webtoonWidth.shortTitle)",
                style: .default
            ) { [weak self] _ in self?.showWebtoonWidthPicker() })
        }
        if workSettings != nil {
            sheet.addAction(UIAlertAction(title: "Usar padrões do leitor nesta obra", style: .default) {
                [weak self] _ in self?.resetWorkSettings()
            })
        }
        sheet.addAction(UIAlertAction(title: "Cancelar", style: .cancel))
        if let popover = sheet.popoverPresentationController {
            popover.barButtonItem = navigationItem.rightBarButtonItem
        }
        present(sheet, animated: true)
    }

    private func effectiveWebtoonWidthFraction() -> CGFloat {
        return webtoonWidth.fraction(for: collectionView.bounds.size)
    }

    // Store the viewport's position *within* the visible strip so changing
    // width/rotating does not restart a chapter or jump to another image.
    private func captureWebtoonPosition() -> (index: Int, progress: CGFloat)? {
        guard displayMode == .webtoon, !pages.isEmpty else { return nil }
        let top = collectionView.contentOffset.y
        let candidates = collectionView.indexPathsForVisibleItems.sorted {
            $0.item < $1.item
        }
        guard let index = candidates.first(where: {
            guard let frame = collectionView.layoutAttributesForItem(at: $0)?.frame
            else { return false }
            return frame.maxY > top
        }) ?? candidates.first,
              let frame = collectionView.layoutAttributesForItem(at: index)?.frame
        else { return nil }
        let progress = min(1, max(0, (top - frame.minY) / max(1, frame.height)))
        return (index.item, progress)
    }

    private func restoreWebtoonPosition(_ anchor: (index: Int, progress: CGFloat)) {
        guard displayMode == .webtoon, anchor.index < pages.count else { return }
        let indexPath = IndexPath(item: anchor.index, section: 0)
        guard let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame
        else { return }
        let target = frame.minY + anchor.progress * frame.height
        let maxOffset = max(0, collectionView.contentSize.height
            - collectionView.bounds.height)
        collectionView.setContentOffset(
            CGPoint(x: 0, y: min(maxOffset, max(0, target))), animated: false
        )
        updatePagePrompt()
    }

    private func showWebtoonWidthPicker() {
        guard displayMode == .webtoon else { return }
        let sheet = UIAlertController(
            title: "Largura do Webtoon",
            message: "Adaptável: largura total em pé, 75% com o iPad deitado.",
            preferredStyle: .actionSheet
        )
        let modes: [ReaderWebtoonWidth] = [
            .adaptive, .full, .wide, .comfortable, .narrow
        ]
        for mode in modes {
            sheet.addAction(UIAlertAction(
                title: (mode == webtoonWidth ? "✓ " : "") + mode.title,
                style: .default
            ) { [weak self] _ in
                guard let self = self else { return }
                self.saveWorkSetting(\.webtoonWidth, value: mode.rawValue)
                self.changeWebtoonWidth(to: mode)
            })
        }
        sheet.addAction(UIAlertAction(title: "Cancelar", style: .cancel))
        if let popover = sheet.popoverPresentationController {
            popover.barButtonItem = navigationItem.rightBarButtonItem
        }
        present(sheet, animated: true)
    }

    private func changeWebtoonWidth(to mode: ReaderWebtoonWidth) {
        guard displayMode == .webtoon, mode != webtoonWidth else { return }
        let anchor = captureWebtoonPosition()
        webtoonWidth = mode
        let fraction = effectiveWebtoonWidthFraction()
        lastAppliedWebtoonFraction = fraction
        for case let cell as ReaderPageCell in collectionView.visibleCells {
            cell.setWebtoonWidthFraction(fraction)
        }
        layout.invalidateLayout()
        collectionView.layoutIfNeeded()
        if let anchor = anchor { restoreWebtoonPosition(anchor) }
    }

    private func showScaleComparison() {
        guard displayMode == .pages else { return }
        if controlsHidden {
            controlsHidden = false
            controlsView.isHidden = false
            pageNavigationView.isHidden = false
            navigationController?.setNavigationBarHidden(false, animated: true)
        }
        scaleComparisonControl.selectedSegmentIndex = scaleMode.rawValue
        scaleComparisonView.isHidden = false
    }

    @objc private func closeScaleComparison() {
        scaleComparisonView.isHidden = true
    }

    @objc private func comparisonScaleChanged(_ sender: UISegmentedControl) {
        guard displayMode == .pages,
              let selected = ReaderScaleMode(rawValue: sender.selectedSegmentIndex)
        else { return }
        saveWorkSetting(\.scaleMode, value: selected.rawValue)
        applyScaleMode(selected)
    }

    private func applyScaleMode(_ selected: ReaderScaleMode) {
        scaleMode = selected
        scaleComparisonControl.selectedSegmentIndex = selected.rawValue
        guard displayMode == .pages else { return }

        // The current page stays visible throughout comparison, without a
        // collection reload, progress mutation, or new source request.
        for cell in collectionView.visibleCells {
            if let page = cell as? ReaderPageCell { page.setScaleMode(selected) }
            if let spread = cell as? ReaderSpreadCell {
                spread.first.setScaleMode(selected)
                spread.second.setScaleMode(selected)
            }
        }
    }

    private func changeChapter(to newChapter: Chapter) {
        guard !isChangingChapter,
              newChapter.id != chapter.id,
              let resolve = pageResolver else { return }

        if prefetchedChapterID == newChapter.id && !prefetchedChapterPages.isEmpty {
            displayChapter(newChapter, pages: prefetchedChapterPages)
            return
        }

        isChangingChapter = true
        navigationItem.rightBarButtonItem?.isEnabled = false
        updatePageNavigation()
        navigationItem.prompt = "Carregando capítulo…"
        resolve(newChapter) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isChangingChapter = false
                self.navigationItem.rightBarButtonItem?.isEnabled = true
                switch result {
                case .success(let newPages):
                    if newPages.isEmpty {
                        self.presentReaderError(ReaderError.noPages)
                    } else {
                        self.displayChapter(newChapter, pages: newPages)
                    }
                case .failure(let error):
                    self.presentReaderError(error)
                }
                self.updatePagePrompt()
            }
        }
    }

    private func presentReaderError(_ error: Error) {
        let alert = UIAlertController(
            title: "Não foi possível abrir o capítulo",
            message: error.localizedDescription,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    private func displayChapter(_ newChapter: Chapter, pages newPages: [Page]) {
        // Persist the outgoing chapter before changing the active identity.
        persistProgress(index: currentPageIndex())
        chapter = newChapter
        pages = newPages
        title = newChapter.name
        aspectRatios.removeAll()
        rebuildSpreads(for: view.bounds.size)
        lastPersistedIndex = -1
        lastPersistedFraction = nil
        lastPersistedEnd = nil
        pendingWebtoonAnchor = nil
        initialPageIndex = 0
        prefetchedChapterID = nil
        prefetchedChapterPages.removeAll()
        prefetchingChapterID = nil
        attemptedPreloadChapterID = nil
        loadInitialProgress()

        collectionView.setContentOffset(.zero, animated: false)
        collectionView.reloadData()
        layout.invalidateLayout()
        let index = min(max(0, initialPageIndex), newPages.count - 1)
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.collectionView.layoutIfNeeded()
            self.collectionView.scrollToItem(
                at: IndexPath(item: self.item(forPage: index), section: 0),
                at: self.displayMode == .pages ? .centeredHorizontally : .top,
                animated: false
            )
            self.updatePagePrompt()
            self.persistProgress(index: index)
            self.prefetchUpcomingChapterIfNeeded()
        }
    }

    private func prefetchUpcomingChapterIfNeeded(for index: Int? = nil) {
        guard !lightMode, preferences.preloadNextChapter,
              let resolve = pageResolver,
              !pages.isEmpty,
              (index ?? currentPageIndex()) >= max(0, pages.count - 2),
              let next = adjacentChapter(forward: true),
              prefetchedChapterID != next.id,
              prefetchingChapterID != next.id,
              attemptedPreloadChapterID != next.id else {
            return
        }
        let originChapterID = chapter.id
        prefetchingChapterID = next.id
        attemptedPreloadChapterID = next.id
        resolve(next) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if self.prefetchingChapterID == next.id {
                    self.prefetchingChapterID = nil
                }
                guard self.chapter.id == originChapterID else { return }
                if case .success(let upcomingPages) = result, !upcomingPages.isEmpty {
                    self.prefetchedChapterID = next.id
                    self.prefetchedChapterPages = upcomingPages
                    for page in upcomingPages.prefix(2) {
                        self.imageLoader.prefetch(page: page)
                    }
                }
                // Preload failures must not interrupt the currently open chapter.
            }
        }
    }

    private func toggleControls() {
        controlsHidden.toggle()
        controlsView.isHidden = controlsHidden
        pageNavigationView.isHidden = controlsHidden
        if controlsHidden {
            scaleComparisonView.isHidden = true
        }

        navigationController?.setNavigationBarHidden(
            controlsHidden,
            animated: true
        )
    }

    private func configurePageNavigation() {
        pageNavigationView.translatesAutoresizingMaskIntoConstraints = false
        pageNavigationView.backgroundColor = UIColor(white: 0.09, alpha: 0.93)
        view.addSubview(pageNavigationView)

        pageNavigationSlider.translatesAutoresizingMaskIntoConstraints = false
        pageNavigationSlider.minimumValue = 0
        pageNavigationSlider.maximumValue = Float(max(0, pages.count - 1))
        pageNavigationSlider.value = 0
        pageNavigationSlider.tintColor = UIColor(red: 0.38, green: 0.67, blue: 1, alpha: 1)
        pageNavigationSlider.accessibilityLabel = "Ir para página"
        pageNavigationSlider.addTarget(
            self, action: #selector(pageScrubBegan), for: .touchDown
        )
        pageNavigationSlider.addTarget(
            self, action: #selector(pageScrubChanged), for: .valueChanged
        )
        pageNavigationSlider.addTarget(
            self, action: #selector(pageScrubEnded),
            for: [.touchUpInside, .touchUpOutside, .touchCancel]
        )
        pageNavigationView.addSubview(pageNavigationSlider)

        pageNavigationLabel.translatesAutoresizingMaskIntoConstraints = false
        pageNavigationLabel.textColor = .white
        pageNavigationLabel.font = UIFont.monospacedDigitSystemFont(
            ofSize: 12, weight: .medium
        )
        pageNavigationLabel.textAlignment = .center
        pageNavigationView.addSubview(pageNavigationLabel)

        for button in [previousChapterButton, nextChapterButton] {
            button.translatesAutoresizingMaskIntoConstraints = false
            button.titleLabel?.font = UIFont.systemFont(ofSize: 12, weight: .semibold)
            button.setTitleColor(.white, for: .normal)
            pageNavigationView.addSubview(button)
        }
        previousChapterButton.setTitle("‹ Cap.", for: .normal)
        nextChapterButton.setTitle("Cap. ›", for: .normal)
        previousChapterButton.accessibilityLabel = "Capítulo anterior"
        nextChapterButton.accessibilityLabel = "Próximo capítulo"
        previousChapterButton.addTarget(
            self, action: #selector(previousChapterTapped), for: .touchUpInside
        )
        nextChapterButton.addTarget(
            self, action: #selector(nextChapterTapped), for: .touchUpInside
        )
        updatePageNavigation()
    }

    private func updatePageNavigation() {
        guard !isScrubbingPage else { return }
        let count = pages.count
        let index = count > 0 ? min(max(0, currentPageIndex()), count - 1) : 0
        pageNavigationSlider.maximumValue = Float(max(0, count - 1))
        pageNavigationSlider.value = Float(index)
        pageNavigationSlider.isEnabled = count > 1 && !isChangingChapter
        pageNavigationLabel.text = count == 0
            ? "0 / 0" : String(index + 1) + " / " + String(count)
        previousChapterButton.isEnabled = !isChangingChapter &&
            pageResolver != nil && adjacentChapter(forward: false) != nil
        nextChapterButton.isEnabled = !isChangingChapter &&
            pageResolver != nil && adjacentChapter(forward: true) != nil
        previousChapterButton.alpha = previousChapterButton.isEnabled ? 1 : 0.35
        nextChapterButton.alpha = nextChapterButton.isEnabled ? 1 : 0.35
    }

    @objc private func pageScrubBegan() {
        isScrubbingPage = true
    }

    @objc private func pageScrubChanged() {
        let index = min(max(0, Int(pageNavigationSlider.value.rounded())), max(0, pages.count - 1))
        pageNavigationLabel.text = pages.isEmpty
            ? "0 / 0" : String(index + 1) + " / " + String(pages.count)
    }

    @objc private func pageScrubEnded() {
        isScrubbingPage = false
        guard !pages.isEmpty, !isChangingChapter else {
            updatePageNavigation()
            return
        }
        let index = min(max(0, Int(pageNavigationSlider.value.rounded())), pages.count - 1)
        collectionView.layoutIfNeeded()
        collectionView.scrollToItem(
            at: IndexPath(item: item(forPage: index), section: 0),
            at: displayMode == .pages ? .centeredHorizontally : .top,
            animated: false
        )
        persistProgress(index: index)
        prefetchUpcomingChapterIfNeeded(for: index)
        updatePagePrompt()
    }

    @objc private func previousChapterTapped() {
        if let chapter = adjacentChapter(forward: false) {
            changeChapter(to: chapter)
        }
    }

    @objc private func nextChapterTapped() {
        guard let next = adjacentChapter(forward: true) else { return }
        let visiblePage = currentPageIndex()
        let onLastPage = pageRange(forItem: item(forPage: visiblePage)).upperBound == pages.count
        guard onLastPage else {
            changeChapter(to: next)
            return
        }

        let sheet = UIAlertController(title: "Avançar capítulo", message: nil, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: "Próximo não lido", style: .default) { [weak self] _ in
            self?.openNextUnreadChapter()
        })
        sheet.addAction(UIAlertAction(title: "Próximo capítulo", style: .default) { [weak self] _ in
            self?.changeChapter(to: next)
        })
        sheet.addAction(UIAlertAction(title: "Cancelar", style: .cancel))
        sheet.popoverPresentationController?.sourceView = nextChapterButton
        sheet.popoverPresentationController?.sourceRect = nextChapterButton.bounds
        present(sheet, animated: true)
    }

    private func openNextUnreadChapter() {
        guard !findingNextUnread, !isChangingChapter, pageResolver != nil else { return }
        guard let repository = progressRepository else {
            presentReaderError(ReaderError.readingProgressUnavailable)
            return
        }
        findingNextUnread = true
        persistProgress(index: currentPageIndex())
        let originID = chapter.id
        let sourceID = self.sourceID
        let mangaID = manga.id
        let chapters = chaptersInReadingOrder
        let group = chapterGroup

        Self.progressQueue.async { [weak self] in
            let next = Result {
                let states = try repository.chapterStates(sourceID: sourceID, sourceMangaID: mangaID)
                let readIDs = Set(states.values.lazy.filter { $0.isRead }.map { $0.sourceChapterID })
                return ChapterReadingOrder.nextUnread(
                    after: originID, in: chapters, readIDs: readIDs, group: group
                )
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.findingNextUnread = false
                guard self.chapter.id == originID, !self.isChangingChapter,
                      self.navigationController?.topViewController === self else { return }
                switch next {
                case .success(let chapter?):
                    self.changeChapter(to: chapter)
                case .success(nil):
                    let alert = UIAlertController(
                        title: "Tudo em dia",
                        message: group?.onlyPreferred == true
                            ? "Nenhum próximo capítulo não lido do grupo preferido."
                            : "Nenhum próximo capítulo não lido nesta lista.",
                        preferredStyle: .alert
                    )
                    alert.addAction(UIAlertAction(title: "OK", style: .default))
                    self.present(alert, animated: true)
                case .failure(let error):
                    self.presentReaderError(error)
                }
            }
        }
    }

    private func configureScaleComparison() {
        scaleComparisonView.translatesAutoresizingMaskIntoConstraints = false
        scaleComparisonView.backgroundColor = UIColor(white: 0.08, alpha: 0.94)
        scaleComparisonView.isHidden = true
        view.addSubview(scaleComparisonView)

        scaleComparisonLabel.translatesAutoresizingMaskIntoConstraints = false
        scaleComparisonLabel.text = "Escala das páginas"
        scaleComparisonLabel.font = UIFont.systemFont(ofSize: 13, weight: .semibold)
        scaleComparisonLabel.textColor = .white
        scaleComparisonView.addSubview(scaleComparisonLabel)

        scaleComparisonCloseButton.translatesAutoresizingMaskIntoConstraints = false
        scaleComparisonCloseButton.setTitle("Fechar", for: .normal)
        scaleComparisonCloseButton.setTitleColor(.white, for: .normal)
        scaleComparisonCloseButton.titleLabel?.font = UIFont.systemFont(ofSize: 13)
        scaleComparisonCloseButton.addTarget(
            self, action: #selector(closeScaleComparison), for: .touchUpInside
        )
        scaleComparisonView.addSubview(scaleComparisonCloseButton)

        scaleComparisonControl.translatesAutoresizingMaskIntoConstraints = false
        scaleComparisonControl.selectedSegmentIndex = scaleMode.rawValue
        scaleComparisonControl.tintColor = .white
        scaleComparisonControl.setTitleTextAttributes(
            [.font: UIFont.systemFont(ofSize: 11)], for: .normal
        )
        scaleComparisonControl.addTarget(
            self, action: #selector(comparisonScaleChanged(_:)), for: .valueChanged
        )
        scaleComparisonView.addSubview(scaleComparisonControl)
    }

    private func configureControls() {
        controlsView.translatesAutoresizingMaskIntoConstraints = false
        controlsView.backgroundColor = UIColor(white: 0.08, alpha: 0.88)
        view.addSubview(controlsView)

        brightnessLabel.translatesAutoresizingMaskIntoConstraints = false
        brightnessLabel.text = "Brilho"
        brightnessLabel.textColor = .white
        brightnessLabel.font = UIFont.systemFont(ofSize: 13, weight: .medium)
        controlsView.addSubview(brightnessLabel)

        brightnessSlider.translatesAutoresizingMaskIntoConstraints = false
        brightnessSlider.minimumValue = 0.05
        brightnessSlider.maximumValue = 1
        brightnessSlider.value = Float(UIScreen.main.brightness)
        brightnessSlider.addTarget(
            self,
            action: #selector(brightnessChanged),
            for: .valueChanged
        )
        controlsView.addSubview(brightnessSlider)

        directionButton.translatesAutoresizingMaskIntoConstraints = false
        directionButton.titleLabel?.font = UIFont.systemFont(ofSize: 12, weight: .semibold)
        directionButton.addTarget(
            self,
            action: #selector(directionTapped),
            for: .touchUpInside
        )
        controlsView.addSubview(directionButton)
        updateDirectionButton()
    }

    @objc private func brightnessChanged() {
        UIScreen.main.brightness = CGFloat(brightnessSlider.value)
    }

    @objc private func modeChanged() {
        closeScaleComparison()
        let current = currentPageIndex()
        pendingWebtoonAnchor = nil
        displayMode = ReaderDisplayMode(rawValue: modeControl.selectedSegmentIndex) ?? .pages
        ReaderPreferences.shared.setDisplayMode(displayMode, sourceID: sourceID, mangaID: manga.id)
        lastAppliedWebtoonFraction = -1
        rebuildSpreads(for: view.bounds.size)

        layout.scrollDirection = displayMode == .pages ? .horizontal : .vertical
        layout.minimumLineSpacing = displayMode == .webtoon && preferences.webtoonGapEnabled ? 8 : 0
        collectionView.isPagingEnabled = displayMode == .pages
        applyPageDirection()
        collectionView.reloadData()
        layout.invalidateLayout()

        DispatchQueue.main.async { [weak self] in
            guard let self = self,
                  current < self.pages.count else {
                return
            }

            self.collectionView.scrollToItem(
                at: IndexPath(item: self.item(forPage: current), section: 0),
                at: self.displayMode == .pages ? .centeredHorizontally : .top,
                animated: false
            )
            self.updatePagePrompt()
        }
    }

    @objc private func directionTapped() {
        guard displayMode == .pages else { return }

        let direction: ReaderPageDirection = pageDirection == .leftToRight
            ? .rightToLeft : .leftToRight
        saveWorkSetting(\.pageDirection, value: direction.rawValue)
        changePageDirection(to: direction)
    }

    private func saveWorkSetting(_ field: WritableKeyPath<ReaderWorkPreferences, Int?>, value: Int) {
        var settings = workSettings ?? ReaderWorkPreferences()
        settings[keyPath: field] = value
        workSettings = settings
        preferences.setWorkPreferences(settings, sourceID: sourceID, mangaID: manga.id)
    }

    private func resetWorkSettings() {
        workSettings = nil
        preferences.setWorkPreferences(nil, sourceID: sourceID, mangaID: manga.id)
        applyScaleMode(preferences.scaleMode)
        refreshSpreads()
        changePageDirection(to: preferences.pageDirection)
        if displayMode == .webtoon {
            changeWebtoonWidth(to: preferences.webtoonWidth)
        } else {
            webtoonWidth = preferences.webtoonWidth
        }
    }

    private func changePageDirection(to direction: ReaderPageDirection) {
        guard pageDirection != direction else { return }
        guard displayMode == .pages else {
            pageDirection = direction
            return
        }
        let current = currentPageIndex()
        pageDirection = direction
        applyPageDirection()
        collectionView.reloadData()
        layout.invalidateLayout()

        DispatchQueue.main.async { [weak self] in
            guard let self = self,
                  current < self.pages.count else {
                return
            }

            self.collectionView.scrollToItem(
                at: IndexPath(item: self.item(forPage: current), section: 0),
                at: .centeredHorizontally,
                animated: false
            )
            self.updatePagePrompt()
        }
    }

    private func applyPageDirection() {
        collectionView.semanticContentAttribute = pageDirection == .rightToLeft
            ? .forceRightToLeft
            : .forceLeftToRight
        directionButton.isEnabled = displayMode == .pages
        directionButton.alpha = displayMode == .pages ? 1 : 0.45
        updateDirectionButton()
    }

    private func updateDirectionButton() {
        directionButton.setTitle(
            pageDirection == .rightToLeft ? "← RTL" : "LTR →",
            for: .normal
        )
    }

    private func loadInitialProgress() {
        guard let repository = progressRepository else { return }

        do {
            let state = try Self.progressQueue.sync {
                try repository.chapterState(
                    sourceID: sourceID,
                    sourceMangaID: manga.id,
                    sourceChapterID: chapter.id
                )
            }
            if let state = state {
                initialPageIndex = min(max(0, state.lastPageRead), max(0, pages.count - 1))
                if displayMode == .webtoon {
                    let fraction = preferences.webtoonFraction(sourceID: sourceID, mangaID: manga.id,
                                                               chapterID: chapter.id, page: initialPageIndex)
                    if fraction > 0 {
                        pendingWebtoonAnchor = (initialPageIndex, CGFloat(fraction))
                    }
                }
            }
        } catch {
            initialPageIndex = 0
        }
    }

    @discardableResult
    private func rebuildSpreads(for size: CGSize) -> Bool {
        let updated: [Range<Int>]?
        if displayMode == .pages, workSettings?.twoPageLandscape == 1,
           traitCollection.userInterfaceIdiom == .pad, size.width > size.height {
            updated = ReaderPageSpreads.make(count: pages.count, aspectRatios: aspectRatios)
        } else {
            updated = nil
        }
        guard updated != spreadRows else { return false }
        spreadRows = updated
        return true
    }

    private func scrollToPage(_ page: Int) {
        guard pages.indices.contains(page) else { return }
        collectionView.layoutIfNeeded()
        collectionView.scrollToItem(
            at: IndexPath(item: item(forPage: page), section: 0),
            at: displayMode == .pages ? .centeredHorizontally : .top,
            animated: false
        )
    }

    private func refreshSpreads() {
        let page = currentPageIndex()
        guard rebuildSpreads(for: view.bounds.size) else { return }
        collectionView.reloadData()
        layout.invalidateLayout()
        scrollToPage(page)
        updatePagePrompt()
    }

    private func pageRange(forItem item: Int) -> Range<Int> {
        if let rows = spreadRows, rows.indices.contains(item) { return rows[item] }
        return item..<(item + 1)
    }

    private func item(forPage page: Int) -> Int {
        return spreadRows?.firstIndex { $0.contains(page) } ?? page
    }

    func collectionView(
        _ collectionView: UICollectionView,
        numberOfItemsInSection section: Int
    ) -> Int {
        return spreadRows?.count ?? pages.count
    }

    func collectionView(
        _ collectionView: UICollectionView,
        cellForItemAt indexPath: IndexPath
    ) -> UICollectionViewCell {
        let range = pageRange(forItem: indexPath.item)
        if spreadRows != nil,
           let spread = collectionView.dequeueReusableCell(
               withReuseIdentifier: ReaderSpreadCell.reuseIdentifier, for: indexPath
           ) as? ReaderSpreadCell {
            spread.paired = range.count == 2
            spread.rightToLeft = pageDirection == .rightToLeft
            spread.setNeedsLayout()
            configurePage(spread.first, index: range.lowerBound)
            if spread.paired { configurePage(spread.second, index: range.lowerBound + 1) }
            return spread
        }
        guard let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: ReaderPageCell.reuseIdentifier, for: indexPath
        ) as? ReaderPageCell else { return UICollectionViewCell() }
        configurePage(cell, index: range.lowerBound)
        return cell
    }

    private func configurePage(_ cell: ReaderPageCell, index: Int) {
        let page = pages[index]
        let renderedChapterID = chapter.id
        cell.configure(
            page: page, loader: imageLoader,
            zoomEnabled: displayMode == .pages,
            scaleMode: displayMode == .webtoon ? .fitWidth : scaleMode,
            webtoonMode: displayMode == .webtoon,
            webtoonWidthFraction: effectiveWebtoonWidthFraction(),
            trimMargins: displayMode == .pages && preferences.trimMargins,
            backgroundColor: readerBackgroundColor(), foregroundColor: readerForegroundColor()
        ) { [weak self] image in
            guard let self = self, renderedChapterID == self.chapter.id,
                  self.pages.indices.contains(index), self.pages[index].imageUrl == page.imageUrl,
                  image.size.width > 0 else { return }
            let ratio = image.size.height / image.size.width
            guard ratio.isFinite, ratio > 0 else { return }
            if self.aspectRatios[index] != ratio {
                self.aspectRatios[index] = ratio
                if self.displayMode == .webtoon {
                    self.layout.invalidateLayout()
                } else if self.spreadRows != nil, ratio < 0.90, !self.spreadRefreshScheduled {
                    self.spreadRefreshScheduled = true
                    DispatchQueue.main.async { [weak self] in
                        guard let self = self else { return }
                        self.spreadRefreshScheduled = false
                        self.refreshSpreads()
                    }
                }
            }
            if self.spreadRows != nil, !self.spreadRefreshScheduled,
               self.pageRange(forItem: self.item(forPage: index)).contains(self.currentPageIndex()),
               index >= self.pages.count - 2 {
                self.persistProgress(index: self.currentPageIndex())
            }
            if let anchor = self.pendingWebtoonAnchor, anchor.index == index {
                self.pendingWebtoonAnchor = nil
                self.collectionView.layoutIfNeeded()
                self.restoreWebtoonPosition(anchor)
            }
        }
    }

    func collectionView(
        _ collectionView: UICollectionView,
        prefetchItemsAt indexPaths: [IndexPath]
    ) {
        for path in indexPaths {
            for index in pageRange(forItem: path.item) where pages.indices.contains(index) {
                imageLoader.prefetch(page: pages[index])
            }
        }
    }

    func collectionView(
        _ collectionView: UICollectionView,
        willDisplay cell: UICollectionViewCell,
        forItemAt indexPath: IndexPath
    ) {
        let page = pageRange(forItem: indexPath.item).upperBound - 1
        if page >= pages.count - 2 {
            prefetchUpcomingChapterIfNeeded(for: page)
        }
    }

    func collectionView(
        _ collectionView: UICollectionView,
        layout collectionViewLayout: UICollectionViewLayout,
        sizeForItemAt indexPath: IndexPath
    ) -> CGSize {
        let width = max(1, collectionView.bounds.width)

        if displayMode == .pages {
            return CGSize(
                width: width,
                height: max(1, collectionView.bounds.height)
            )
        }

        let ratio = aspectRatios[indexPath.item] ?? 1.5
        // Exact same content width as ReaderPageCell.layoutImage, so there
        // are no artificial gaps/overlaps between continuous Webtoon images.
        let artWidth = width * effectiveWebtoonWidthFraction()
        return CGSize(width: width, height: max(1, artWidth * ratio))
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        updatePagePrompt()
        persistProgress(index: currentPageIndex())
        prefetchUpcomingChapterIfNeeded()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        pendingWebtoonAnchor = nil
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { saveVisibleProgress() }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if displayMode == .webtoon {
            updatePagePrompt()
        }
    }

    private func currentPageIndex() -> Int {
        guard !pages.isEmpty else { return 0 }

        if displayMode == .pages {
            let center = CGPoint(
                x: collectionView.contentOffset.x + collectionView.bounds.width / 2,
                y: collectionView.contentOffset.y + collectionView.bounds.height / 2
            )

            if let indexPath = collectionView.indexPathForItem(at: center) {
                let range = pageRange(forItem: indexPath.item)
                return range.contains(lastPersistedIndex) ? lastPersistedIndex : range.lowerBound
            }

            return 0
        }

        let visible = collectionView.indexPathsForVisibleItems
            .sorted { $0.item < $1.item }
        return visible.first?.item ?? 0
    }

    private func updatePagePrompt() {
        updatePageNavigation()
        guard preferences.showPageNumber else {
            navigationItem.prompt = nil
            return
        }

        guard !pages.isEmpty else {
            navigationItem.prompt = "0 páginas"
            return
        }

        let index = currentPageIndex()
        navigationItem.prompt = "\(index + 1) / \(pages.count)"
    }

    private func readerBackgroundColor() -> UIColor {
        switch preferences.backgroundStyle {
        case .black:
            return .black
        case .gray:
            return UIColor(white: 0.20, alpha: 1)
        case .white:
            return .white
        }
    }

    private func readerForegroundColor() -> UIColor {
        return preferences.backgroundStyle == .white ? .black : .white
    }

    private func persistProgress(index: Int) {
        guard pendingWebtoonAnchor == nil else { return }
        let anchor = captureWebtoonPosition()
        let index = anchor?.index ?? index
        let fraction = anchor?.progress
        let reachedEnd: Bool?
        if displayMode == .webtoon {
            reachedEnd = aspectRatios[pages.count - 1] != nil &&
                collectionView.contentOffset.y + collectionView.bounds.height >= collectionView.contentSize.height - 2
        } else if spreadRows != nil {
            let range = pageRange(forItem: item(forPage: index))
            reachedEnd = range.upperBound == pages.count && range.allSatisfy { aspectRatios[$0] != nil }
        } else {
            reachedEnd = nil
        }
        guard index >= 0, index < pages.count,
              index != lastPersistedIndex || fraction != lastPersistedFraction ||
                reachedEnd != lastPersistedEnd else {
            return
        }

        lastPersistedIndex = index
        lastPersistedFraction = fraction
        lastPersistedEnd = reachedEnd

        // Capture an immutable chapter snapshot: next/previous chapter may
        // change while SQLite persistence is queued on a background thread.
        let currentChapter = chapter
        let currentManga = manga
        let currentSourceID = sourceID
        let pageCount = pages.count
        let repository = progressRepository
        Self.progressQueue.async {
            guard let repository = repository else { return }
            do {
                try repository.recordProgress(sourceID: currentSourceID, manga: currentManga,
                                              chapter: currentChapter, pageIndex: index, totalPages: pageCount,
                                              reachedEnd: reachedEnd)
                ReaderPreferences.shared.setWebtoonFraction(
                    fraction.map { Double($0) }, sourceID: currentSourceID, mangaID: currentManga.id,
                    chapterID: currentChapter.id, page: index
                )
            } catch {
                // The next scroll or close can retry a failed write.
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, self.chapter.id == currentChapter.id,
                          self.lastPersistedIndex == index,
                          self.lastPersistedFraction == fraction,
                          self.lastPersistedEnd == reachedEnd else { return }
                    self.lastPersistedIndex = -1
                }
            }
        }
    }
}
