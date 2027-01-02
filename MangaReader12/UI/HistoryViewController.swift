import UIKit

final class HistoryViewController: UITableViewController {
    private var records: [HistoryRecord] = []
    private var coverDomainsBySource: [String: [String]] = [:]
    private var repository: ReadingProgressRepository?
    private var startupError: Error?
    private var resumeLatestOnOpen = false
    private var didAttemptResume = false
    private let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()

    init(resumeLatest: Bool = false) {
        self.resumeLatestOnOpen = resumeLatest
        super.init(style: .plain)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "Histórico"
        tableView.tableFooterView = UIView()
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 100
        tableView.register(
            MangaCoverCell.self,
            forCellReuseIdentifier: MangaCoverCell.reuseIdentifier
        )
        applyTheme()

        do {
            repository = try ReadingProgressRepository.defaultRepository()
        } catch {
            startupError = error
        }

        reloadHistory()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reloadHistory()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard resumeLatestOnOpen, !didAttemptResume else { return }
        didAttemptResume = true
        // A saved chapter ID is needed for a genuine "Continuar lendo".
        // Without one, retain normal History navigation for the user.
        if let saved = records.first(where: { $0.sourceChapterID != nil }) {
            open(saved)
        }
    }

    private func reloadHistory() {
        guard let repository = repository else {
            tableView.reloadData()
            return
        }

        do {
            records = try repository.history()
            let lifecycle = try? SourceLifecycleManager.defaultManager()
            let sources = (try? lifecycle?.installedSources()) ?? []
            coverDomainsBySource = Dictionary(uniqueKeysWithValues: sources.map {
                ($0.manifest.id, $0.manifest.domains)
            })
            startupError = nil
        } catch {
            startupError = error
        }

        if records.isEmpty && startupError == nil {
            let label = UILabel()
            label.text = "Seu histórico de leitura aparecerá aqui."
            label.textAlignment = .center
            label.numberOfLines = 0
            label.textColor = ThemeManager.shared.palette.secondaryText
            tableView.backgroundView = label
        } else {
            tableView.backgroundView = nil
        }

        tableView.reloadData()
    }

    override func tableView(
        _ tableView: UITableView,
        numberOfRowsInSection section: Int
    ) -> Int {
        return startupError == nil ? records.count : 1
    }

    override func tableView(
        _ tableView: UITableView,
        cellForRowAt indexPath: IndexPath
    ) -> UITableViewCell {
        if let error = startupError {
            let cell = tableView.dequeueReusableCell(withIdentifier: "HistoryError")
                ?? UITableViewCell(style: .subtitle, reuseIdentifier: "HistoryError")
            ThemeManager.shared.style(cell: cell)
            cell.textLabel?.text = "Erro ao abrir Histórico"
            cell.detailTextLabel?.text = error.localizedDescription
            cell.detailTextLabel?.numberOfLines = 0
            cell.accessoryType = .none
            return cell
        }

        guard let cell = tableView.dequeueReusableCell(
            withIdentifier: MangaCoverCell.reuseIdentifier,
            for: indexPath
        ) as? MangaCoverCell else {
            return UITableViewCell()
        }

        let record = records[indexPath.row]
        var details: [String] = []
        if let chapterName = record.chapterName {
            details.append(chapterName)
        }
        details.append(dateFormatter.string(
            from: Date(timeIntervalSince1970: record.lastReadAt)
        ))

        cell.configure(
            title: record.mangaTitle,
            subtitle: details.joined(separator: " • "),
            coverURL: record.cover,
            allowedDomains: coverDomainsBySource[record.sourceID] ?? []
        )
        cell.accessoryType = .disclosureIndicator
        return cell
    }

    override func tableView(
        _ tableView: UITableView,
        didSelectRowAt indexPath: IndexPath
    ) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard startupError == nil else { return }
        open(records[indexPath.row])
    }

    override func tableView(
        _ tableView: UITableView,
        commit editingStyle: UITableViewCell.EditingStyle,
        forRowAt indexPath: IndexPath
    ) {
        guard editingStyle == .delete,
              let repository = repository,
              startupError == nil else {
            return
        }

        let record = records[indexPath.row]

        do {
            try repository.removeHistory(
                sourceID: record.sourceID,
                sourceMangaID: record.sourceMangaID
            )
            reloadHistory()
        } catch {
            showError(error)
        }
    }

    private func open(_ record: HistoryRecord) {
        if record.sourceID == MangaDotSourceTest.sourceID {
            if let id = Int(record.sourceMangaID), id > 0 {
                navigationController?.pushViewController(
                    MangaDotSourceViewController(
                        work: MangaDotSourceTest.Work(id: id, title: record.mangaTitle),
                        resumeChapterID: resumeLatestOnOpen ? record.sourceChapterID : nil
                    ),
                    animated: true
                )
            } else if let link = record.mangaURL,
                      let chapter = MangaDotSourceTest.chapter(fromPublicLink: link) {
                navigationController?.pushViewController(
                    MangaDotSourceViewController(chapter: chapter), animated: true
                )
            } else {
                showMessage(title: "MangaDot", message: "O capítulo do histórico está indisponível.")
            }
            return
        }
        if record.sourceID == "local.cbz" {
            do {
                guard let comic = try LocalComicStore.shared.find(
                    id: record.sourceMangaID
                ) else {
                    showMessage(
                        title: "Arquivo não encontrado",
                        message: "O CBZ foi removido ou não está mais disponível."
                    )
                    return
                }
                try LocalComicStore.open(comic, from: navigationController)
            } catch {
                showError(error)
            }
            return
        }
        do {
            let manager = try SourceLifecycleManager.defaultManager()
            guard let sourceRecord = try manager.installedSources().first(where: {
                $0.manifest.id == record.sourceID
            }) else {
                showMessage(
                    title: "Source ausente",
                    message: "A source usada neste histórico não está instalada."
                )
                return
            }

            guard sourceRecord.enabled else {
                showMessage(
                    title: "Source desativada",
                    message: "Ative \(sourceRecord.manifest.displayName) em Explorar."
                )
                return
            }

            navigationItem.prompt = "Carregando source…"
            let loader = try InstalledSourceRuntimeLoader.defaultLoader()

            loader.load(sourceID: record.sourceID) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.navigationItem.prompt = nil

                    switch result {
                    case .success(let runtime):
                        let summary = SourceMangaSummary(
                            id: record.sourceMangaID,
                            title: record.mangaTitle,
                            cover: record.cover,
                            url: record.mangaURL
                        )

                        self.navigationController?.pushViewController(
                            MangaDetailsViewController(
                                sourceRecord: sourceRecord,
                                runtime: runtime,
                                summary: summary,
                                resumeChapterID: self.resumeLatestOnOpen
                                    ? record.sourceChapterID : nil
                            ),
                            animated: true
                        )

                    case .failure(let error):
                        self.showError(error)
                    }
                }
            }
        } catch {
            showError(error)
        }
    }

    private func showError(_ error: Error) {
        showMessage(title: "Erro", message: error.localizedDescription)
    }

    private func showMessage(title: String, message: String) {
        let alert = UIAlertController(
            title: title,
            message: message,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }
}

extension HistoryViewController: ThemeApplicable {
    func applyTheme() {
        ThemeManager.shared.style(tableView: tableView)
        tableView.reloadData()
    }
}
