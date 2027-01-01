import UIKit

final class MihonImportViewController: UITableViewController, UIDocumentPickerDelegate {
    private var works: [MihonWork] = []
    private var imported: [Int: Int] = [:]
    private var busy = false
    private var activeSearch: MigrationManager?
    private var activeLoader: InstalledSourceRuntimeLoader?

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Importar do Mihon"
        tableView.tableFooterView = UIView()
        ThemeManager.shared.style(tableView: tableView)
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "Escolher backup", style: .plain, target: self, action: #selector(chooseFile)
        )
        showEmpty("Abra um backup .tachibk para ver as obras, categorias e progresso antes de importar.")
    }

    @objc private func chooseFile() {
        guard !busy else { return }
        let picker = UIDocumentPickerViewController(documentTypes: ["public.data"], in: .import)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let file = urls.first, !busy else { return }
        setBusy("Lendo backup…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let access = file.startAccessingSecurityScopedResource()
            defer { if access { file.stopAccessingSecurityScopedResource() } }
            let outcome = Result { try MihonBackup.read(file) }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.setBusy(nil)
                switch outcome {
                case .success(let works):
                    self.works = works
                    self.imported.removeAll()
                    self.navigationItem.prompt = "\(works.count) obras no backup"
                    self.showEmpty(works.isEmpty ? "O arquivo não contém obras salvas na biblioteca." : nil)
                    self.tableView.reloadData()
                case .failure(let error):
                    self.show(error.localizedDescription, title: "Falha ao ler o backup")
                }
            }
        }
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return works.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "MihonWork")
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: "MihonWork")
        let work = works[indexPath.row]
        cell.textLabel?.text = work.title
        cell.textLabel?.numberOfLines = 2
        let detail = [work.source, work.categories.sorted().joined(separator: ", "),
                      "\(work.chapters.filter { $0.read || $0.page > 0 }.count) capítulos com progresso"]
            .filter { !$0.isEmpty }.joined(separator: " • ")
        cell.detailTextLabel?.text = imported[indexPath.row].map { "Importada • \($0) capítulos associados" } ?? detail
        cell.detailTextLabel?.numberOfLines = 2
        cell.accessoryType = imported[indexPath.row] == nil ? .disclosureIndicator : .checkmark
        ThemeManager.shared.style(cell: cell)
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard !busy, imported[indexPath.row] == nil else { return }
        let work = works[indexPath.row]
        let row = indexPath.row
        do {
            let migration = try MigrationManager.defaultManager()
            activeSearch = migration
            setBusy("Buscando \(work.title)…")
            migration.search(title: work.title, excludingSourceID: "", progress: { [weak self] done, total in
                if self?.busy == true { self?.navigationItem.prompt = "Fontes consultadas: \(done)/\(total)" }
            }) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.activeSearch = nil
                    self.setBusy(nil)
                    guard self.viewIfLoaded?.window != nil else { return }
                    switch result {
                    case .success(let matches) where !matches.isEmpty:
                        let options = matches.sorted {
                            Self.rank($0, for: work) > Self.rank($1, for: work)
                        }
                        let picker = MihonMatchViewController(work: work, choices: options)
                        picker.select = { [weak self] target in self?.prepare(target, work: work, row: row) }
                        self.navigationController?.pushViewController(picker, animated: true)
                    case .success:
                        self.show("As fontes instaladas não retornaram essa obra.", title: "Nenhuma correspondência")
                    case .failure(let error):
                        self.show(error.localizedDescription, title: "Busca indisponível")
                    }
                }
            }
        } catch {
            show(error.localizedDescription, title: "Busca indisponível")
        }
    }

    private static func rank(_ candidate: MigrationCandidate, for work: MihonWork) -> Int {
        let titleMatches = MihonWork.nameKey(candidate.summary.title) == MihonWork.nameKey(work.title)
        let original = MihonWork.nameKey(work.source)
        let source = MihonWork.nameKey(candidate.source.manifest.displayName)
        let sameSource = !original.isEmpty && (source.contains(original) || original.contains(source))
        return (titleMatches ? 2 : 0) + (sameSource ? 1 : 0)
    }

    private func prepare(_ candidate: MigrationCandidate, work: MihonWork, row: Int) {
        do {
            let loader = try InstalledSourceRuntimeLoader.defaultLoader()
            activeLoader = loader
            setBusy("Conferindo capítulos…")
            let source = candidate.source.manifest.id
            let id = candidate.summary.id
            loader.load(sourceID: source) { [weak self] result in
                switch result {
                case .failure(let error):
                    self?.failed(error)
                case .success(let runtime):
                    runtime.callDecoded("details", arguments: [id], as: Manga.self) { [weak self] details in
                        switch details {
                        case .failure(let error):
                            self?.failed(error)
                        case .success(let manga):
                            runtime.callDecoded("chapters", arguments: [id], as: [Chapter].self) { [weak self] chapters in
                                switch chapters {
                                case .failure(let error):
                                    self?.failed(error)
                                case .success(let chapters):
                                    let state = work.matching(chapters)
                                    DispatchQueue.main.async {
                                        guard let self = self else { return }
                                        self.activeLoader = nil
                                        self.setBusy(nil)
                                        self.confirm(candidate, manga: manga, chapters: chapters, state: state, row: row)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        } catch {
            failed(error)
        }
    }

    private func confirm(
        _ candidate: MigrationCandidate, manga: Manga, chapters: [Chapter], state: MihonLibraryState, row: Int
    ) {
        guard navigationController?.topViewController === self else { return }
        let message = [candidate.source.manifest.displayName,
                       "\(state.chapters.count) capítulos com progresso correspondente",
                       state.categories.sorted().joined(separator: ", ")].filter { !$0.isEmpty }.joined(separator: "\n")
        let alert = UIAlertController(title: manga.title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancelar", style: .cancel))
        alert.addAction(UIAlertAction(title: "Importar obra", style: .default) { [weak self] _ in
            guard let self = self else { return }
            self.setBusy("Salvando obra…")
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                do {
                    try LibraryRepository.defaultRepository().add(
                        sourceID: candidate.source.manifest.id, manga: manga, chapters: chapters, mihonState: state
                    )
                    DispatchQueue.main.async {
                        guard let self = self else { return }
                        self.imported[row] = state.chapters.count
                        self.setBusy(nil)
                        self.tableView.reloadRows(at: [IndexPath(row: row, section: 0)], with: .none)
                    }
                } catch {
                    self?.failed(error)
                }
            }
        })
        present(alert, animated: true)
    }

    private func failed(_ error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.activeLoader = nil
            self.setBusy(nil)
            self.show(error.localizedDescription, title: "Falha na importação")
        }
    }

    private func setBusy(_ message: String?) {
        busy = message != nil
        navigationItem.prompt = message
        navigationItem.rightBarButtonItem?.isEnabled = !busy
    }

    private func showEmpty(_ message: String?) {
        guard let message = message else { tableView.backgroundView = nil; return }
        let label = UILabel()
        label.text = message
        label.textAlignment = .center
        label.textColor = ThemeManager.shared.palette.secondaryText
        label.numberOfLines = 0
        tableView.backgroundView = label
    }

    private func show(_ message: String, title: String) {
        guard navigationController?.topViewController === self else { return }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }
}

private final class MihonMatchViewController: UITableViewController {
    private let choices: [MigrationCandidate]
    var select: ((MigrationCandidate) -> Void)?

    init(work: MihonWork, choices: [MigrationCandidate]) {
        self.choices = choices
        super.init(style: .plain)
        title = work.title
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.prompt = "Escolha a obra correspondente"
        tableView.tableFooterView = UIView()
        ThemeManager.shared.style(tableView: tableView)
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return choices.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "MihonMatch")
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: "MihonMatch")
        let candidate = choices[indexPath.row]
        cell.textLabel?.text = candidate.summary.title
        cell.detailTextLabel?.text = candidate.source.manifest.displayName
        cell.accessoryType = .disclosureIndicator
        ThemeManager.shared.style(cell: cell)
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        let candidate = choices[indexPath.row]
        let callback = select
        navigationController?.popViewController(animated: false)
        callback?(candidate)
    }
}
