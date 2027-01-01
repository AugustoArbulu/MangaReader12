import UIKit

final class OPDSCatalogViewController: UITableViewController {
    private let endpoint: URL
    private let feedURL: URL
    private let headers: [String: String]
    private let client: HTTPClient
    private var catalog: OPDSCatalog?
    private var request: URLSessionDataTask?

    private init(endpoint: URL, feed: URL, headers: [String: String]) {
        self.endpoint = endpoint
        self.feedURL = feed
        self.headers = headers
        self.client = HTTPClient(policy: OPDSCatalog.policy(for: endpoint, maxBytes: 2 * 1024 * 1024),
                                 cookieStorage: nil)
        super.init(style: .plain)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { request?.cancel() }

    static func configure(from presenter: UIViewController) {
        let alert = UIAlertController(
            title: "Conectar ao Komga", message: "Informe o endereço do servidor. Em HTTP local, as credenciais trafegam sem criptografia.",
            preferredStyle: .alert
        )
        alert.addTextField {
            $0.placeholder = "https://servidor ou http://192.168.1.10:25600"
            $0.keyboardType = .URL
            $0.autocapitalizationType = .none
            $0.autocorrectionType = .no
            $0.text = UserDefaults.standard.string(forKey: "opds.lastEndpoint")
        }
        alert.addTextField {
            $0.placeholder = "Usuário"
            $0.autocapitalizationType = .none
            $0.autocorrectionType = .no
        }
        alert.addTextField {
            $0.placeholder = "Senha"
            $0.isSecureTextEntry = true
        }
        alert.addAction(UIAlertAction(title: "Cancelar", style: .cancel))
        alert.addAction(UIAlertAction(title: "Conectar", style: .default) { [weak alert, weak presenter] _ in
            guard let presenter = presenter, let fields = alert?.textFields, fields.count == 3 else { return }
            do {
                let endpoint = try OPDSCatalog.endpoint(fields[0].text ?? "")
                let username = fields[1].text ?? ""
                let password = fields[2].text ?? ""
                var headers: [String: String] = [:]
                if !username.isEmpty || !password.isEmpty {
                    headers["Authorization"] = "Basic " + Data((username + ":" + password).utf8).base64EncodedString()
                }
                if endpoint.query == nil {
                    UserDefaults.standard.set(endpoint.absoluteString, forKey: "opds.lastEndpoint")
                }
                presenter.navigationController?.pushViewController(
                    OPDSCatalogViewController(endpoint: endpoint, feed: endpoint, headers: headers), animated: true
                )
            } catch {
                show(error, from: presenter)
            }
        })
        presenter.present(alert, animated: true)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Komga"
        tableView.tableFooterView = UIView()
        ThemeManager.shared.style(tableView: tableView)
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .refresh, target: self, action: #selector(loadFeed)
        )
        loadFeed()
    }

    @objc private func loadFeed() {
        request?.cancel()
        navigationItem.rightBarButtonItem?.isEnabled = false
        var feedHeaders = headers
        feedHeaders["Accept"] = "application/atom+xml"
        request = client.send(HTTPRequest(url: feedURL.absoluteString, headers: feedHeaders)) { [weak self] result in
            let parsed = result.flatMap { response -> Result<OPDSCatalog, Error> in
                if response.statusCode == 401 || response.statusCode == 403 {
                    return .failure(OPDSCatalog.CatalogError.signIn)
                }
                guard response.statusCode == 200 else {
                    return .failure(OPDSCatalog.CatalogError.status(response.statusCode))
                }
                return Result { try OPDSCatalog.parse(response.data) }
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.navigationItem.rightBarButtonItem?.isEnabled = true
                switch parsed {
                case .success(let catalog):
                    self.catalog = catalog
                    if !catalog.title.isEmpty { self.title = catalog.title }
                    self.tableView.reloadData()
                case .failure(let error):
                    guard self.viewIfLoaded?.window != nil else { return }
                    Self.show(error, from: self)
                }
            }
        }
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return (catalog?.entries.count ?? 0) + (catalog?.next == nil ? 0 : 1)
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "OPDS")
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: "OPDS")
        let entry = catalog.flatMap { $0.entries.indices.contains(indexPath.row) ? $0.entries[indexPath.row] : nil }
        cell.textLabel?.text = entry?.title ?? "Próxima página do catálogo"
        cell.detailTextLabel?.text = (entry?.stream?.pageCount).map { "\($0) páginas" }
        cell.textLabel?.numberOfLines = 2
        cell.accessoryType = .disclosureIndicator
        ThemeManager.shared.style(cell: cell)
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let catalog = catalog else { return }
        do {
            if !catalog.entries.indices.contains(indexPath.row), let next = catalog.next {
                try navigate(next)
            } else if catalog.entries.indices.contains(indexPath.row) {
                let entry = catalog.entries[indexPath.row]
                if let stream = entry.stream {
                    try openBook(entry, stream: stream)
                } else if let folder = entry.navigation {
                    try navigate(folder)
                } else {
                    throw OPDSCatalog.CatalogError.unsupportedBook
                }
            }
        } catch {
            Self.show(error, from: self)
        }
    }

    private func navigate(_ link: OPDSCatalog.Link) throws {
        guard let url = URL(string: link.href, relativeTo: feedURL)?.absoluteURL else {
            throw OPDSCatalog.CatalogError.invalidFeed
        }
        _ = try client.policy.validatedURL(url.absoluteString)
        navigationController?.pushViewController(
            OPDSCatalogViewController(endpoint: endpoint, feed: url, headers: headers), animated: true
        )
    }

    private func openBook(_ entry: OPDSCatalog.Entry, stream: OPDSCatalog.Link) throws {
        let policy = OPDSCatalog.policy(for: endpoint, maxBytes: 20 * 1024 * 1024)
        let pages = try OPDSCatalog.pages(for: stream, relativeTo: feedURL, policy: policy, headers: headers)
        let source = "local.opds"
        let origin = endpoint.scheme.map { "\($0)://" } ?? ""
        let identity = origin + (endpoint.host ?? "") + ":" + String(endpoint.port ?? 0) +
            (entry.id.isEmpty ? stream.href : entry.id)
        let id = SHA256Digest.hex(Data(identity.utf8))
        let manga = Manga(id: id, title: entry.title, altTitles: [], cover: nil, author: nil,
                          artist: nil, description: nil, status: .unknown, genres: [], url: nil)
        let chapter = Chapter(id: "book", name: entry.title, number: 1, volume: nil, date: nil,
                              scanlator: nil, language: nil, url: nil)
        let manifest = SourceManifest(id: source, name: "Komga", version: "1.0.0", lang: "und",
                                      author: "WebReader", script: endpoint.absoluteString, icon: nil,
                                      apiVersion: 1, minAppVersion: "0.1.0", domains: [endpoint.host ?? ""],
                                      nsfw: false, sha256: nil)
        let reader = ReaderViewController(sourceID: source, manga: manga, chapter: chapter,
                                          pages: pages, manifest: manifest, originPolicy: policy)
        reader.hidesBottomBarWhenPushed = true
        navigationController?.pushViewController(reader, animated: true)
    }

    private static func show(_ error: Error, from controller: UIViewController) {
        let alert = UIAlertController(title: "Komga", message: error.localizedDescription, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        controller.present(alert, animated: true)
    }
}
