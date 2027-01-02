import SafariServices
import UIKit

final class MangaDotSourceViewController: UITableViewController, UISearchBarDelegate {
    private typealias Source = MangaDotSourceTest

    private enum Screen {
        case catalogue
        case chapters(Source.Work, resumeChapterID: String?)
        case chapter(Source.Chapter, work: Source.Work?)
    }

    private let screen: Screen
    private let client: HTTPClient
    private var report: [String]
    private var works: [Source.Work] = []
    private var chapters: [Source.Chapter] = []
    private var pages: [Page] = []
    private var task: URLSessionDataTask?
    private var loading = false
    private var message: String?
    private var searchBar: UISearchBar?

    convenience init() {
        self.init(screen: .catalogue)
    }

    convenience init(work: MangaDotSourceTest.Work, resumeChapterID: String?) {
        self.init(screen: .chapters(work, resumeChapterID: resumeChapterID))
    }

    convenience init(chapter: MangaDotSourceTest.Chapter) {
        self.init(screen: .chapter(chapter, work: nil))
    }

    private init(screen: Screen, report: [String] = []) {
        let host: String
        if case .chapter(let chapter, _) = screen {
            host = chapter.originHost
        } else {
            host = Source.host
        }
        self.screen = screen
        self.report = report
        self.client = HTTPClient(
            policy: HTTPPolicy(allowedDomains: [host], exactOrigin: URL(string: "https://\(host)/")),
            cookieStorage: nil
        )
        super.init(style: .grouped)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit { task?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 52
        ThemeManager.shared.style(tableView: tableView)
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "Copiar diagnóstico", style: .plain, target: self, action: #selector(copyReport)
        )
        navigationItem.rightBarButtonItem?.isEnabled = !report.isEmpty

        switch screen {
        case .catalogue:
            title = "MangaDot"
            let bar = UISearchBar(frame: CGRect(x: 0, y: 0, width: tableView.bounds.width, height: 56))
            bar.placeholder = "Título ou link de capítulo"
            bar.delegate = self
            ThemeManager.shared.style(searchBar: bar)
            tableView.tableHeaderView = bar
            searchBar = bar
        case .chapters(let work, let resumeChapterID):
            title = work.title
            loadChapters(work, resumeChapterID: resumeChapterID)
        case .chapter(let chapter, _):
            title = chapter.displayTitle
            report.append(chapter.publicLink)
            loadPages(chapter)
        }
    }

    override func numberOfSections(in tableView: UITableView) -> Int { return 2 }

    private var actionCount: Int {
        switch screen {
        case .catalogue: return 1
        case .chapters: return 0
        case .chapter: return 2
        }
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        if section == 0 { return actionCount + (message == nil ? 0 : 1) }
        return works.count + chapters.count
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        guard section == 1 else { return nil }
        if !works.isEmpty { return "Obras encontradas" }
        if !chapters.isEmpty { return "Capítulos e scans" }
        return nil
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if indexPath.section == 0 {
            if indexPath.row >= actionCount { return makeTextCell(message ?? "") }
            switch screen {
            case .catalogue:
                return makeActionCell("Buscar", enabled: !loading)
            case .chapter(_, _):
                if indexPath.row == 1 { return makeActionCell("Abrir capítulo no site") }
                return makeActionCell("Ler no WebReader", enabled: !loading)
            case .chapters:
                return UITableViewCell()
            }
        }

        let cell: UITableViewCell
        switch screen {
        case .catalogue:
            cell = makeTextCell(works[indexPath.row].title)
        case .chapters:
            let chapter = chapters[indexPath.row]
            cell = makeTextCell(chapter.displayTitle, detail: chapter.subtitle)
        case .chapter:
            return UITableViewCell()
        }
        cell.accessoryType = .disclosureIndicator
        cell.selectionStyle = .default
        cell.accessibilityTraits = .button
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)

        if indexPath.section == 0 {
            guard indexPath.row < actionCount else { return }
            switch screen {
            case .catalogue:
                loadCatalogue()
            case .chapter(let chapter, let work):
                if indexPath.row == 1 {
                    openWebsite(chapter)
                } else if !loading {
                    if pages.isEmpty {
                        loadPages(chapter)
                    } else {
                        openReader(chapter, work: work)
                    }
                }
            case .chapters:
                break
            }
            return
        }

        switch screen {
        case .catalogue:
            push(.chapters(works[indexPath.row], resumeChapterID: nil))
        case .chapters(let work, _):
            push(.chapter(chapters[indexPath.row], work: work))
        case .chapter:
            break
        }
    }

    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        loadCatalogue()
    }

    private func push(_ destination: Screen, report: [String]? = nil) {
        navigationController?.pushViewController(
            MangaDotSourceViewController(screen: destination, report: report ?? self.report),
            animated: true
        )
    }

    private func makeTextCell(_ title: String, detail: String? = nil) -> UITableViewCell {
        let key = detail == nil ? "MangaDotText" : "MangaDotSubtitle"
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

    private func makeActionCell(_ title: String, enabled: Bool = true) -> UITableViewCell {
        let cell = makeTextCell(title)
        if enabled { cell.textLabel?.textColor = ThemeManager.shared.palette.accent }
        cell.selectionStyle = enabled ? .default : .none
        cell.accessibilityTraits = enabled ? .button : [.button, .notEnabled]
        return cell
    }

    private func loadCatalogue() {
        guard !loading else { return }
        searchBar?.resignFirstResponder()
        let text = searchBar?.text ?? ""
        if let chapter = Source.chapter(fromPublicLink: text) {
            push(.chapter(chapter, work: nil), report: [])
            return
        }

        works = []
        report = []
        do {
            run("Busca", request: try Source.searchRequest(text), decode: Source.decodeWorks) { controller, found in
                controller.works = found
                controller.message = found.isEmpty ? "Nenhuma obra encontrada." : nil
                return "\(found.count) obra(s)"
            }
        } catch {
            showResult("Busca", error: error)
        }
    }

    private func loadChapters(_ work: Source.Work, resumeChapterID: String?) {
        do {
            run("Capítulos", request: try Source.chaptersRequest(work), decode: Source.decodeChapters) { controller, found in
                controller.chapters = found
                controller.message = found.isEmpty ? "Nenhum capítulo encontrado." : nil
                if let resumeChapterID = resumeChapterID,
                   let chapter = found.first(where: { $0.readingID == resumeChapterID }),
                   controller.navigationController?.topViewController === controller {
                    controller.push(.chapter(chapter, work: work))
                }
                return "\(found.count) versão(ões)"
            }
        } catch {
            showResult("Capítulos", error: error)
        }
    }

    private func loadPages(_ chapter: Source.Chapter) {
        guard case .chapter(_, let work) = screen else { return }
        do {
            run("Páginas", request: try Source.pagesRequest(chapter), decode: { data in
                try Source.imageRequests(data, originHost: chapter.originHost)
            }) { controller, requests in
                controller.pages = requests.enumerated().map { index, request in
                    Page(index: index, imageUrl: request.url, headers: request.headers)
                }
                if controller.navigationController?.topViewController === controller,
                   controller.presentedViewController == nil {
                    controller.openReader(chapter, work: work)
                }
                return "\(requests.count) página(s)"
            }
        } catch {
            showResult("Páginas", error: error)
        }
    }

    private func openReader(_ chapter: Source.Chapter, work: Source.Work?) {
        let manga = Manga(
            id: work.map { String($0.id) } ?? chapter.publicLink,
            title: work?.title ?? "MangaDot · " + chapter.displayTitle,
            altTitles: [], cover: nil, author: nil, artist: nil, description: nil,
            status: .unknown, genres: [], url: work == nil ? chapter.publicLink : nil
        )
        let entry = Chapter(
            id: chapter.readingID, name: chapter.displayTitle, number: chapter.number,
            volume: nil, date: nil, scanlator: chapter.groups.joined(separator: ", "),
            language: chapter.language, url: chapter.publicLink
        )
        let manifest = SourceManifest(
            id: Source.sourceID, name: "MangaDot", version: "1.0.0",
            lang: "mul", author: "WebReader", script: "https://localhost.invalid/not-used",
            icon: nil, apiVersion: 1, minAppVersion: "0.1.0",
            domains: [chapter.originHost], nsfw: false, sha256: nil
        )
        let reader = ReaderViewController(
            sourceID: Source.sourceID, manga: manga, chapter: entry, pages: pages, manifest: manifest,
            originPolicy: HTTPPolicy(
                allowedDomains: [chapter.originHost], timeout: 25, maxResponseBytes: 20 * 1024 * 1024
            )
        )
        reader.hidesBottomBarWhenPushed = true
        navigationController?.pushViewController(reader, animated: true)
    }

    private func openWebsite(_ chapter: Source.Chapter) {
        guard let url = URL(string: chapter.publicLink) else { return }
        let browser = SFSafariViewController(url: url)
        browser.dismissButtonStyle = .done
        present(browser, animated: true)
    }

    private func run<Value>(
        _ label: String, request: HTTPRequest, decode: @escaping (Data) throws -> Value,
        onValue: @escaping (MangaDotSourceViewController, Value) -> String
    ) {
        guard !loading else { return }
        loading = true
        message = nil
        navigationItem.prompt = label + " · consultando…"
        tableView.reloadData()
        task = client.send(request) { [weak self] result in
            let status: String
            let value: Value?
            switch result {
            case .success(let response):
                let summary = Source.responseSummary(response)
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
                    status = [summary, Source.failureDetails(response)].compactMap { $0 }.joined(separator: " · ")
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
                let index = self.report.count
                self.report.append(label + " · " + status)
                if let value = value {
                    let detail = onValue(self, value)
                    self.report[index] += " · " + detail
                } else {
                    self.message = status
                }
                self.refreshResults()
            }
        }
    }

    private func showResult(_ label: String, error: Error) {
        message = error.localizedDescription
        report.append(label + " · " + error.localizedDescription)
        refreshResults()
    }

    private func refreshResults() {
        navigationItem.rightBarButtonItem?.isEnabled = !report.isEmpty
        tableView.reloadData()
    }

    @objc private func copyReport() {
        guard !report.isEmpty else { return }
        UIPasteboard.general.string = (["MangaDot"] + report).joined(separator: "\n")
        if !loading { navigationItem.prompt = "Diagnóstico copiado" }
    }
}
