import UIKit

final class ChapterGroupPickerViewController: UITableViewController {
    private let groups: [String]
    private let onChange: (ChapterGroupPreference?) -> Void
    private var selection: ChapterGroupPreference?

    init(
        groups: [String], selection: ChapterGroupPreference?,
        onChange: @escaping (ChapterGroupPreference?) -> Void
    ) {
        self.groups = groups
        self.selection = selection
        self.onChange = onChange
        super.init(style: .grouped)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Grupo de tradução"
        ThemeManager.shared.style(tableView: tableView)
    }

    override func numberOfSections(in tableView: UITableView) -> Int { return 2 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return section == 0 ? groups.count + 1 : 1
    }

    override func tableView(
        _ tableView: UITableView, titleForFooterInSection section: Int
    ) -> String? {
        if section == 0 {
            return "O grupo escolhido aparece primeiro quando há várias versões de um capítulo."
        }
        return "Ative para mostrar apenas os capítulos do grupo escolhido."
    }

    override func tableView(
        _ tableView: UITableView, cellForRowAt indexPath: IndexPath
    ) -> UITableViewCell {
        let identifier = indexPath.section == 0 ? "TranslationGroup" : "TranslationFilter"
        let cell = tableView.dequeueReusableCell(withIdentifier: identifier)
            ?? UITableViewCell(style: .default, reuseIdentifier: identifier)
        ThemeManager.shared.style(cell: cell)
        if indexPath.section == 1 {
            cell.textLabel?.text = "Somente grupo preferido"
            let toggle = UISwitch()
            toggle.isEnabled = selection != nil
            toggle.isOn = selection?.onlyPreferred == true
            toggle.accessibilityLabel = "Somente grupo preferido"
            toggle.addTarget(self, action: #selector(filterChanged(_:)), for: .valueChanged)
            cell.accessoryView = toggle
            cell.selectionStyle = .none
        } else {
            let group = indexPath.row == 0 ? nil : groups[indexPath.row - 1]
            cell.textLabel?.text = group ?? "Qualquer grupo"
            let selected = group.map(ChapterGroupPreference.identity(for:)) ==
                selection.map { ChapterGroupPreference.identity(for: $0.group) }
            cell.accessoryType = selected ? .checkmark : .none
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.section == 0 else { return }
        let group = indexPath.row == 0 ? nil : groups[indexPath.row - 1]
        selection = group.map {
            ChapterGroupPreference(group: $0, onlyPreferred: selection?.onlyPreferred == true)
        }
        onChange(selection)
        tableView.reloadData()
    }

    @objc private func filterChanged(_ sender: UISwitch) {
        guard let preference = selection else { return }
        selection = ChapterGroupPreference(group: preference.group, onlyPreferred: sender.isOn)
        onChange(selection)
    }
}

final class LinkedWorksViewController: UITableViewController, UISearchResultsUpdating {
    private let work: LinkedReadingWork
    private let library: LibraryRepository
    private let organization = ReadingOrganizationStore.shared
    private var links: [LinkedReadingWork] = []
    private var candidates: [LinkedReadingWork] = []
    private var installedSources: [String: InstalledSourceRecord] = [:]
    private var sourcesByName: [String: String] = [:]
    private var libraryRecords: [LibraryMangaRecord] = []
    private var filter = ""
    private var opening = false

    init(work: LinkedReadingWork, library: LibraryRepository) {
        self.work = work
        self.library = library
        super.init(style: .grouped)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Fontes vinculadas"
        ThemeManager.shared.style(tableView: tableView)

        let search = UISearchController(searchResultsController: nil)
        search.searchResultsUpdater = self
        search.obscuresBackgroundDuringPresentation = false
        search.searchBar.placeholder = "Buscar na Biblioteca"
        ThemeManager.shared.style(searchBar: search.searchBar)
        navigationItem.searchController = search
        definesPresentationContext = true
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if let manager = try? SourceLifecycleManager.defaultManager(),
           let sources = try? manager.installedSources() {
            installedSources = [:]
            sourcesByName = [:]
            for source in sources {
                installedSources[source.manifest.id] = source
                sourcesByName[source.manifest.id] = source.manifest.displayName
            }
        }
        do {
            libraryRecords = try library.list()
        } catch {
            libraryRecords = []
            showMessage(error.localizedDescription)
        }
        reloadWorks()
    }

    func updateSearchResults(for searchController: UISearchController) {
        filter = (searchController.searchBar.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        reloadWorks()
    }

    private func reloadWorks() {
        links = organization.linked(to: work.identity)
        let linkedIDs = Set(links.map { $0.identity })
        candidates = libraryRecords.compactMap { record in
            let identity = ReadingWorkIdentity(sourceID: record.sourceID, mangaID: record.sourceMangaID)
            guard identity.sourceID != work.identity.sourceID,
                  !linkedIDs.contains(identity),
                  filter.isEmpty || record.title.localizedCaseInsensitiveContains(filter)
                    || sourceName(identity).localizedCaseInsensitiveContains(filter) else { return nil }
            return LinkedReadingWork(
                identity: identity, title: record.title, cover: record.cover, url: record.url
            )
        }
        tableView.reloadData()
    }

    private func sourceName(_ identity: ReadingWorkIdentity) -> String {
        return LibrarySourceLabels.displayName(sourceID: identity.sourceID, knownNames: sourcesByName)
    }

    override func numberOfSections(in tableView: UITableView) -> Int { return 2 }

    override func tableView(
        _ tableView: UITableView, numberOfRowsInSection section: Int
    ) -> Int {
        return section == 0 ? links.count : candidates.count
    }

    override func tableView(
        _ tableView: UITableView, titleForHeaderInSection section: Int
    ) -> String? {
        return section == 0 ? "Versões vinculadas" : "Vincular uma obra da Biblioteca"
    }

    override func tableView(
        _ tableView: UITableView, titleForFooterInSection section: Int
    ) -> String? {
        if section == 0 {
            return links.isEmpty ? nil : "Toque para abrir ou deslize para desvincular."
        }
        guard candidates.isEmpty else { return nil }
        return filter.isEmpty ? "Adicione à Biblioteca uma versão de outra fonte." : "Nenhum resultado."
    }

    override func tableView(
        _ tableView: UITableView, cellForRowAt indexPath: IndexPath
    ) -> UITableViewCell {
        let identifier = "LinkedWork"
        let cell = tableView.dequeueReusableCell(withIdentifier: identifier)
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: identifier)
        let item = indexPath.section == 0 ? links[indexPath.row] : candidates[indexPath.row]
        ThemeManager.shared.style(cell: cell)
        cell.textLabel?.text = item.title
        cell.detailTextLabel?.text = sourceName(item.identity)
        cell.accessoryType = .disclosureIndicator
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard !opening else { return }
        if indexPath.section == 0 {
            open(links[indexPath.row])
        } else {
            let target = candidates[indexPath.row]
            let alert = UIAlertController(
                title: "Vincular versões?",
                message: "\(target.title) • \(sourceName(target.identity))",
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "Cancelar", style: .cancel))
            alert.addAction(UIAlertAction(title: "Vincular", style: .default) { [weak self] _ in
                guard let self = self else { return }
                self.organization.link(self.work, to: target)
                self.reloadWorks()
            })
            present(alert, animated: true)
        }
    }

    override func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
        return indexPath.section == 0
    }

    override func tableView(
        _ tableView: UITableView, editActionsForRowAt indexPath: IndexPath
    ) -> [UITableViewRowAction]? {
        guard indexPath.section == 0 else { return nil }
        let target = links[indexPath.row].identity
        let unlink = UITableViewRowAction(style: .destructive, title: "Desvincular") { [weak self] _, _ in
            guard let self = self else { return }
            self.organization.unlink(self.work.identity, from: target)
            self.reloadWorks()
        }
        return [unlink]
    }

    private func open(_ item: LinkedReadingWork) {
        guard let source = installedSources[item.identity.sourceID], source.enabled else {
            showMessage("Instale ou ative essa fonte em Explorar para abrir a versão vinculada.")
            return
        }
        do {
            let loader = try InstalledSourceRuntimeLoader.defaultLoader()
            opening = true
            navigationItem.prompt = "Carregando fonte…"
            loader.load(sourceID: item.identity.sourceID) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.opening = false
                    self.navigationItem.prompt = nil
                    guard self.navigationController?.topViewController === self else { return }
                    switch result {
                    case .success(let runtime):
                        self.navigationItem.searchController?.isActive = false
                        let summary = SourceMangaSummary(
                            id: item.identity.mangaID, title: item.title, cover: item.cover, url: item.url
                        )
                        self.navigationController?.pushViewController(
                            MangaDetailsViewController(sourceRecord: source, runtime: runtime, summary: summary),
                            animated: true
                        )
                    case .failure(let error):
                        self.showMessage(error.localizedDescription)
                    }
                }
            }
        } catch {
            showMessage(error.localizedDescription)
        }
    }

    private func showMessage(_ message: String) {
        let alert = UIAlertController(title: "Fontes vinculadas", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }
}
