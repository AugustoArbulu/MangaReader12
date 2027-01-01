import UIKit
import WebKit

final class MangaDotSourceTestViewController: UITableViewController, UISearchBarDelegate {
    private typealias Probe = MangaDotSourceTest

    private enum Screen {
        case catalogue
        case chapters(Probe.Work)
        case page(Probe.Chapter)
    }

    private enum Item {
        case work(Probe.Work)
        case chapter(Probe.Chapter)
        case image(UIImage)
    }

    private let screen: Screen
    private let client: HTTPClient
    private var report: [String]
    private var items: [Item] = []
    private var task: URLSessionDataTask?
    private var loading = false
    private var searchBar: UISearchBar?
    private var chapterWebView: WKWebView?
    private var chapterWebTimeout: DispatchWorkItem?

    convenience init() {
        self.init(
            screen: .catalogue,
            client: Self.makeClient(for: MangaDotSourceTest.host),
            report: []
        )
    }

    private static func makeClient(for host: String) -> HTTPClient {
        return HTTPClient(policy: HTTPPolicy(allowedDomains: [host]), cookieStorage: nil)
    }

    private init(screen: Screen, client: HTTPClient, report: [String]) {
        self.screen = screen
        self.client = client
        self.report = report
        super.init(style: .grouped)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        task?.cancel()
        chapterWebTimeout?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 52
        ThemeManager.shared.style(tableView: tableView)
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "Copiar resultado", style: .plain, target: self, action: #selector(copyReport)
        )
        navigationItem.rightBarButtonItem?.isEnabled = !report.isEmpty
        tableView.register(ProbeImageCell.self, forCellReuseIdentifier: ProbeImageCell.reuseIdentifier)

        switch screen {
        case .catalogue:
            title = "MangaDot · teste nativo"
            let bar = UISearchBar(frame: CGRect(x: 0, y: 0, width: tableView.bounds.width, height: 56))
            bar.placeholder = "Título ou link de capítulo"
            bar.text = Probe.sampleTitle
            bar.delegate = self
            ThemeManager.shared.style(searchBar: bar)
            tableView.tableHeaderView = bar
            searchBar = bar
        case .chapters(let work):
            title = work.title
            loadChapters(work)
        case .page(let chapter):
            title = chapter.displayTitle
            report.append("Versão · \(chapter.id) · \(chapter.routeKind)")
            if !chapter.groups.isEmpty || chapter.language != nil {
                report.append("Tradução · " + chapter.subtitle)
            }
            report.append(chapter.publicLink)
            loadFirstPage(chapter)
        }
    }

    private var actionTitle: String? {
        if searchBar != nil { return "Testar título ou capítulo" }
        if case .page = screen { return "Testar imagem publicada no site" }
        return nil
    }

    override func numberOfSections(in tableView: UITableView) -> Int { return 2 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return section == 0 ? report.count + (actionTitle == nil ? 0 : 1) : items.count
    }

    override func tableView(
        _ tableView: UITableView, titleForHeaderInSection section: Int
    ) -> String? {
        if section == 0 { return "Acesso nativo" }
        guard !items.isEmpty else { return nil }
        switch screen {
        case .catalogue: return "Obras encontradas"
        case .chapters: return "Capítulos e scans"
        case .page: return "Prévia da primeira página"
        }
    }

    override func tableView(
        _ tableView: UITableView, cellForRowAt indexPath: IndexPath
    ) -> UITableViewCell {
        if indexPath.section == 0 {
            if indexPath.row == 0, let actionTitle = actionTitle {
                let cell = makeTextCell(actionTitle)
                cell.textLabel?.textColor = ThemeManager.shared.palette.accent
                cell.selectionStyle = loading ? .none : .default
                cell.accessibilityTraits = loading ? [.button, .notEnabled] : .button
                return cell
            }
            let index = indexPath.row - (actionTitle == nil ? 0 : 1)
            return makeTextCell(report[index])
        }
        switch items[indexPath.row] {
        case .work(let work):
            let cell = makeTextCell(work.title)
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = .default
            cell.accessibilityTraits = .button
            return cell
        case .chapter(let chapter):
            let cell = makeTextCell(chapter.displayTitle, detail: chapter.subtitle)
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = .default
            cell.accessibilityTraits = .button
            return cell
        case .image(let image):
            guard let cell = tableView.dequeueReusableCell(
                withIdentifier: ProbeImageCell.reuseIdentifier, for: indexPath
            ) as? ProbeImageCell else { return UITableViewCell() }
            ThemeManager.shared.style(cell: cell)
            cell.preview.image = image
            cell.selectionStyle = .none
            return cell
        }
    }

    override func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        guard indexPath.section == 1, case .image(let image) = items[indexPath.row],
              image.size.width > 0 else { return UITableView.automaticDimension }
        let width = max(1, tableView.bounds.width - 32)
        return max(120, min(900, width * image.size.height / image.size.width))
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard !loading else { return }

        if indexPath.section == 0 {
            guard indexPath.row == 0 else { return }
            if searchBar != nil {
                loadCatalogue()
            } else if case .page(let chapter) = screen {
                loadPublicChapter(chapter)
            }
            return
        }
        switch items[indexPath.row] {
        case .work(let work):
            push(.chapters(work))
        case .chapter(let chapter):
            push(.page(chapter))
        case .image:
            break
        }
    }

    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        loadCatalogue()
    }

    private func push(_ destination: Screen) {
        navigationController?.pushViewController(
            MangaDotSourceTestViewController(screen: destination, client: client, report: report),
            animated: true
        )
    }

    private func makeTextCell(_ title: String, detail: String? = nil) -> UITableViewCell {
        let key = detail == nil ? "ProbeText" : "ProbeSubtitle"
        let cell = tableView.dequeueReusableCell(withIdentifier: key)
            ?? UITableViewCell(style: detail == nil ? .default : .subtitle, reuseIdentifier: key)
        ThemeManager.shared.style(cell: cell)
        cell.textLabel?.text = title
        cell.textLabel?.numberOfLines = 0
        cell.detailTextLabel?.text = detail
        cell.detailTextLabel?.numberOfLines = 0
        cell.accessoryType = .none
        cell.selectionStyle = .none
        cell.accessibilityTraits = .staticText
        return cell
    }

    private func loadCatalogue() {
        guard !loading else { return }
        searchBar?.resignFirstResponder()
        let text = searchBar?.text ?? ""
        if let chapter = Probe.chapter(fromPublicLink: text) {
            navigationController?.pushViewController(
                MangaDotSourceTestViewController(
                    screen: .page(chapter), client: Self.makeClient(for: chapter.originHost), report: []
                ),
                animated: true
            )
            return
        }
        items = []
        report = []
        do {
            let request = try Probe.searchRequest(text)
            run("Catálogo", request: request, decode: Probe.decodeWorks) { [weak self] works in
                self?.items = works.map(Item.work)
                return works.isEmpty ? "nenhuma obra encontrada" : "\(works.count) obra(s)"
            }
        } catch {
            showResult("Catálogo · " + error.localizedDescription)
        }
    }

    private func loadChapters(_ work: Probe.Work) {
        do {
            run("Capítulos", request: try Probe.chaptersRequest(work), decode: Probe.decodeChapters) { [weak self] chapters in
                self?.items = chapters.map(Item.chapter)
                let groupCount = Set(chapters.flatMap { $0.groups.map { $0.lowercased() } }).count
                return "\(chapters.count) versão(ões), \(groupCount) grupo(s)"
            }
        } catch {
            showResult("Capítulos · " + error.localizedDescription)
        }
    }

    private func loadFirstPage(_ chapter: Probe.Chapter) {
        do {
            let request = try Probe.pagesRequest(chapter)
            run("Endereço da página", request: request, decode: { data in
                try Probe.firstImageRequest(data, originHost: chapter.originHost)
            }) { [weak self] imageRequest in
                self?.loadImage(imageRequest)
                return "recebido"
            }
        } catch {
            showResult("Endereço da página · " + error.localizedDescription)
        }
    }

    private func loadImage(_ request: HTTPRequest, label: String = "Primeira página") {
        run(label, request: request, decode: { data in
            guard let image = ImageCompatibilityDecoder.page(data) else {
                throw PreviewError.invalidImage
            }
            return image
        }) { [weak self] image in
            self?.items = [.image(image)]
            return "imagem exibida pelo leitor nativo"
        }
    }

    private enum PreviewError: Error, LocalizedError {
        case invalidImage
        var errorDescription: String? { return "O leitor nativo não conseguiu decodificar a imagem." }
    }

    private func run<Value>(
        _ label: String, request: HTTPRequest, decode: @escaping (Data) throws -> Value,
        onValue: @escaping (Value) -> String
    ) {
        guard !loading else { return }
        loading = true
        navigationItem.prompt = label + " · consultando…"
        tableView.reloadData()
        task = client.send(request) { [weak self] result in
            // Decode response data on the network callback, outside the UI thread.
            let status: String
            let value: Value?
            switch result {
            case .success(let response):
                let summary = Probe.responseSummary(response)
                if (200..<300).contains(response.statusCode) {
                    do {
                        value = try decode(response.data)
                        status = summary
                    } catch {
                        value = nil
                        status = summary + " · " + error.localizedDescription
                    }
                } else {
                    value = nil
                    status = [summary, Probe.failureDetails(response)].compactMap { $0 }.joined(separator: " · ")
                }
            case .failure(let error):
                value = nil
                status = error.localizedDescription
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.task = nil
                self.loading = false
                self.navigationItem.prompt = nil
                self.report.append(label + " · " + status)
                if let value = value {
                    let index = self.report.count - 1
                    let detail = onValue(value)
                    self.report[index] += " · " + detail
                }
                self.refreshResults()
            }
        }
    }

    private func showResult(_ line: String) {
        report.append(line)
        refreshResults()
    }

    private func refreshResults() {
        navigationItem.rightBarButtonItem?.isEnabled = !report.isEmpty
        tableView.reloadData()
    }

    @objc private func copyReport() {
        guard !report.isEmpty else { return }
        UIPasteboard.general.string = (["MangaDot · teste nativo"] + report).joined(separator: "\n")
        if !loading { navigationItem.prompt = "Resultado copiado" }
    }
}

extension MangaDotSourceTestViewController: WKNavigationDelegate {
    private func loadPublicChapter(_ chapter: Probe.Chapter) {
        guard let url = URL(string: chapter.publicLink) else { return }

        items = []
        loading = true
        navigationItem.prompt = "Página pública do capítulo · consultando…"
        refreshResults()

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        chapterWebView = webView

        let timeout = DispatchWorkItem { [weak self] in
            self?.finishPublicChapter("tempo limite de carregamento")
        }
        chapterWebTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: timeout)
        webView.load(URLRequest(url: url))
    }

    private func finishPublicChapter(_ detail: String) {
        guard let webView = chapterWebView else { return }
        chapterWebView = nil
        chapterWebTimeout?.cancel()
        chapterWebTimeout = nil
        webView.navigationDelegate = nil
        webView.stopLoading()
        navigationItem.prompt = nil
        loading = false
        showResult("Página pública do capítulo · " + detail)
    }

    private func matchesPublicChapter(_ url: URL?) -> Bool {
        guard case .page(let chapter) = screen,
              let url = url,
              let opened = Probe.chapter(fromPublicLink: url.absoluteString) else { return false }
        return opened.id == chapter.id && opened.originHost == chapter.originHost
            && opened.isUserUpload == chapter.isUserUpload
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard navigationAction.targetFrame?.isMainFrame == true else {
            decisionHandler(.cancel)
            return
        }
        if matchesPublicChapter(navigationAction.request.url) {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
            finishPublicChapter("navegação saiu do endereço do capítulo")
        }
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        guard navigationResponse.isForMainFrame,
              let response = navigationResponse.response as? HTTPURLResponse,
              matchesPublicChapter(response.url) else {
            decisionHandler(.cancel)
            finishPublicChapter("resposta fora do endereço do capítulo")
            return
        }
        if response.statusCode == 200, response.mimeType == "text/html" {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
            finishPublicChapter("HTTP \(response.statusCode) · página indisponível")
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard chapterWebView === webView, matchesPublicChapter(webView.url),
              case .page(let chapter) = screen else { return }

        // Read the first page's ordinary image element without running site APIs.
        let script = #"""
            (function() {
                var images = document.querySelectorAll('img[alt][src]');
                for (var i = 0; i < images.length; i++) {
                    if (/\bpage\s+1\s*$/i.test(images[i].getAttribute('alt'))) {
                        return images[i].currentSrc || images[i].src;
                    }
                }
                return null;
            })()
            """#
        webView.evaluateJavaScript(script) { [weak self, weak webView] value, error in
            guard let self = self, let webView = webView, self.chapterWebView === webView else { return }
            guard error == nil, let address = value as? String, let url = URL(string: address) else {
                self.finishPublicChapter("a página não informou o endereço da primeira imagem")
                return
            }
            guard url.scheme == "https", url.host == chapter.originHost, url.port == nil,
                  url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
                  url.path.hasPrefix("/chapters/") else {
                self.finishPublicChapter("endereço da imagem fora do escopo do teste")
                return
            }
            self.finishPublicChapter("HTTP 200 · endereço da primeira imagem encontrado")
            self.loadImage(
                HTTPRequest(url: url.absoluteString, headers: ["Accept": "image/*"]),
                label: "Imagem publicada · leitor nativo"
            )
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        reportWebNavigationFailure(webView, error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        reportWebNavigationFailure(webView, error)
    }

    private func reportWebNavigationFailure(_ webView: WKWebView, _ error: Error) {
        guard chapterWebView === webView else { return }
        finishPublicChapter("falha de navegação (\((error as NSError).code))")
    }
}

private final class ProbeImageCell: UITableViewCell {
    static let reuseIdentifier = "MangaDotProbeImage"
    let preview = UIImageView()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        preview.contentMode = .scaleAspectFit
        preview.translatesAutoresizingMaskIntoConstraints = false
        preview.accessibilityLabel = "Primeira página do capítulo"
        preview.isAccessibilityElement = true
        contentView.addSubview(preview)
        NSLayoutConstraint.activate([
            preview.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            preview.topAnchor.constraint(equalTo: contentView.layoutMarginsGuide.topAnchor),
            preview.bottomAnchor.constraint(equalTo: contentView.layoutMarginsGuide.bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        preview.image = nil
    }
}
