import UIKit

final class SourceBrowserViewController: UITableViewController, UISearchBarDelegate {
    private let sourceRecord: InstalledSourceRecord
    private var runtime: JavaScriptSourceRuntime?
    private var items: [SourceMangaSummary] = []
    private var excludedTags: Set<String> = []
    private var hideUnclassified = false
    // Optional source-backed filters. They are applied by the source's
    // search endpoint before pagination; local exclusions remain separate.
    private var remoteFilterOptions: SourceRemoteFilterOptions?
    private var remoteFilters = SourceRemoteFilterSelection()
    private var manuallyHiddenIDs: Set<String> = []
    // On-demand, one-page snapshot. It never claims coverage of all Canvas
    // titles and is intentionally not persisted across app sessions.
    private var canvasBLGLSampleIDs: Set<String> = []
    private var sampleLookupRunning = false

    private var displayedItems: [SourceMangaSummary] {
        return items.filter { item in
            if manuallyHiddenIDs.contains(item.id) { return false }
            if excludedTags.isEmpty { return true }
            if let titleNo = canvasTitleNumber(item.id),
               canvasBLGLSampleIDs.contains(titleNo),
               !excludedTags.isDisjoint(with: ["bl", "gl", "lgbtq"]) {
                return false
            }
            guard let tags = item.tags, !tags.isEmpty else {
                return !hideUnclassified
            }
            return !tags.contains { label in
                excludedTags.contains { SourceTagMatcher.matches(label, exclusion: $0) }
            }
        }
    }

    private func canvasTitleNumber(_ raw: String) -> String? {
        guard let url = URLComponents(string: raw),
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "www.webtoons.com",
              url.path.hasPrefix("/en/canvas/"),
              let number = url.queryItems?.first(where: { $0.name == "title_no" })?.value,
              number.range(of: "^[0-9]{1,12}$", options: .regularExpression) != nil else {
            return nil
        }
        return number
    }
    private var currentPage = 1
    private var hasNextPage = false
    private var loading = false
    private var currentQuery: String?
    private var browseCategories: [SourceBrowseCategory] = []
    private var selectedCategory: SourceBrowseCategory?
    // A category can change while the previous asynchronous source request
    // is running. Ignore old responses and execute the newest request.
    private var requestEpoch = 0
    private var pendingReload = false
    private let browseHeader = UIView()
    private let browseHeaderButton = UIButton(type: .system)
    private let browseHeaderHint = UILabel()

    private var isMangaDex: Bool {
        return sourceRecord.manifest.id == MangaDexPublicHTTPS.sourceID
    }
    private let mangaDexTags = MangaDexTagsLoader()

    private lazy var sourceSearchController: UISearchController = {
        let controller = UISearchController(searchResultsController: nil)
        controller.obscuresBackgroundDuringPresentation = false
        controller.searchBar.placeholder = "Buscar nesta source"
        controller.searchBar.delegate = self
        return controller
    }()

    init(sourceRecord: InstalledSourceRecord) {
        self.sourceRecord = sourceRecord
        let key = "explore.filters." + sourceRecord.manifest.id
        self.excludedTags = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        self.hideUnclassified = UserDefaults.standard.bool(forKey: key + ".hideUnknown")
        if let saved = UserDefaults.standard.data(forKey: "explore.remote." + sourceRecord.manifest.id),
           let selected = try? JSONDecoder().decode(SourceRemoteFilterSelection.self, from: saved) {
            self.remoteFilters = selected
        }
        self.manuallyHiddenIDs = Set(
            UserDefaults.standard.stringArray(forKey: "explore.hidden." + sourceRecord.manifest.id) ?? []
        )
        super.init(style: .plain)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = sourceRecord.manifest.displayName
        tableView.tableFooterView = UIView()
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 100
        tableView.register(
            MangaCoverCell.self,
            forCellReuseIdentifier: MangaCoverCell.reuseIdentifier
        )
        navigationItem.searchController = sourceSearchController
        navigationItem.hidesSearchBarWhenScrolling = false
        if isMangaDex {
            navigationItem.rightBarButtonItem = UIBarButtonItem(
                title: "Idioma", style: .plain, target: self, action: #selector(showMangaDexLanguage)
            )
        }
        definesPresentationContext = true
        configureBrowseHeader()
        applyTheme()

        refreshControl = UIRefreshControl()
        refreshControl?.addTarget(
            self,
            action: #selector(refreshPulled),
            for: .valueChanged
        )

        loadRuntime()
    }

    // A small, explicit source-backed discovery menu. Empty categories
    // mean a legacy API v1 adapter; Popular and search continue to work.
    private func configureBrowseHeader() {
        browseHeader.frame = CGRect(
            x: 0, y: 0, width: tableView.bounds.width, height: 68
        )
        browseHeader.autoresizingMask = [.flexibleWidth]

        browseHeaderButton.frame = CGRect(
            x: 16, y: 6, width: max(1, tableView.bounds.width - 32), height: 36
        )
        browseHeaderButton.autoresizingMask = [.flexibleWidth]
        browseHeaderButton.contentHorizontalAlignment = .left
        browseHeaderButton.titleLabel?.font = UIFont.systemFont(
            ofSize: 16, weight: .semibold
        )
        browseHeaderButton.addTarget(
            self, action: #selector(showBrowseMenu), for: .touchUpInside
        )
        browseHeader.addSubview(browseHeaderButton)

        browseHeaderHint.frame = CGRect(
            x: 16, y: 41, width: max(1, tableView.bounds.width - 32), height: 19
        )
        browseHeaderHint.autoresizingMask = [.flexibleWidth]
        browseHeaderHint.font = UIFont.systemFont(ofSize: 12)
        browseHeaderHint.textColor = .gray
        browseHeader.addSubview(browseHeaderHint)
        tableView.tableHeaderView = browseHeader
        updateBrowseHeader()
    }

    private func updateBrowseHeader() {
        let title = currentQuery != nil
            ? "Busca por título"
            : (selectedCategory?.title ?? "Populares")
        let active = excludedTags.count
        let remoteCount = remoteFilters.includedTags.count +
            remoteFilters.excludedTags.count + remoteFilters.types.count +
            remoteFilters.statuses.count + (remoteFilters.sort == nil ? 0 : 1) +
            (remoteFilters.order == nil ? 0 : 1)
        browseHeaderButton.setTitle(
            (isMangaDex ? "Filtros: " : "Explorar: ") + title +
                (remoteFilterOptions != nil && remoteCount > 0
                    ? "   • " + String(remoteCount) + " filtros da fonte" : "") +
                (active > 0 ? "   • " + String(active) + " exclusões locais" : "") +
                (!manuallyHiddenIDs.isEmpty ? "   • " + String(manuallyHiddenIDs.count) + " ocultas" : "") +
                "  ▾",
            for: .normal
        )

        if isMangaDex {
            let tagCount = MangaDexTagSelection.current.count
            browseHeaderHint.text = "Idioma dos capítulos: " + MangaDexChapterLanguage.current.title +
                (tagCount > 0 ? " • " + String(tagCount) + (tagCount == 1 ? " tag" : " tags") : "")
        } else if remoteFilterOptions != nil && remoteCount > 0 {
            browseHeaderHint.text = "Tags, tipo e status filtrados pelo site • paginação remota"
        } else if !canvasBLGLSampleIDs.isEmpty &&
            !excludedTags.isDisjoint(with: ["bl", "gl", "lgbtq"]) {
            browseHeaderHint.text = "Tags + amostra CANVAS BL/GL de 1 página • cobertura parcial"
        } else if !excludedTags.isEmpty {
            browseHeaderHint.text = "Exclusões por tags declaradas • obras sem tags podem permanecer"
        } else if let category = selectedCategory {
            browseHeaderHint.text = category.kind == "genre"
                ? "Gênero da fonte • resultados do site"
                : (category.kind == "latest"
                    ? "Atualizações recentes da fonte"
                    : "Ranking da fonte")
        } else {
            browseHeaderHint.text = currentQuery != nil
                ? "Resultados da busca nesta fonte"
                : "Toque para escolher seção, gênero e exclusões"
        }
    }

    private func loadBrowseCategories() {
        guard let runtime = runtime else { return }
        runtime.callDecoded(
            "browseCategories",
            as: [SourceBrowseCategory].self
        ) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                switch result {
                case .success(let candidates):
                    var seen = Set<String>()
                    self.browseCategories = Array(candidates.prefix(32))
                        .filter { category in
                            category.isValid &&
                            category.id != "popular" &&
                            seen.insert(category.id).inserted
                        }
                        .prefix(24)
                        .map { $0 }
                case .failure:
                    // Missing optional function on old source scripts is fine.
                    self.browseCategories = []
                }
                self.updateBrowseHeader()
            }
        }
    }

    private func loadRemoteFilterOptions() {
        guard !isMangaDex, let runtime = runtime else { return }
        runtime.callDecoded(
            "filterOptions",
            as: SourceRemoteFilterOptions.self
        ) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                switch result {
                case .success(let options) where options.isValid:
                    self.remoteFilterOptions = options
                    self.remoteFilters = self.remoteFilters.sanitized(for: options)
                    if !self.supportsRemoteSortOrder { self.remoteFilters.order = nil }
                    self.updateBrowseHeader()
                    // Saved filters must apply to the very first visible
                    // page; ignore the unfiltered in-flight response.
                    if self.remoteFilters.hasActiveFilters {
                        self.loadFirstPage()
                    }
                default:
                    // Optional capability: legacy sources remain unchanged.
                    self.remoteFilterOptions = nil
                }
            }
        }
    }

    private var supportsRemoteSortOrder: Bool {
        return !["local.hitomi", "kei.asmhentai.all"].contains(sourceRecord.manifest.id)
    }

    @objc private func showMangaDexLanguage() {
        let sheet = UIAlertController(title: "Idioma dos capítulos", message: nil, preferredStyle: .actionSheet)
        for language in MangaDexChapterLanguage.allCases {
            let label = (language == MangaDexChapterLanguage.current ? "✓ " : "") + language.title
            sheet.addAction(UIAlertAction(title: label, style: .default) { [weak self] _ in
                guard let self = self, language != MangaDexChapterLanguage.current else { return }
                MangaDexChapterLanguage.current = language
                self.updateBrowseHeader()
                self.loadFirstPage()
            })
        }
        sheet.addAction(UIAlertAction(title: "Cancelar", style: .cancel))
        sheet.popoverPresentationController?.barButtonItem = navigationItem.rightBarButtonItem
        present(sheet, animated: true)
    }

    private var savedMangaDexFilters: SourceRemoteFilterSelection {
        let tags = MangaDexTagSelection.current
        let filters = MangaDexCatalogueFilters.current
        let ratings = filters.ratings.isEmpty ? MangaDexCatalogueFilters.defaultRatings : filters.ratings
        return SourceRemoteFilterSelection(
            includedTags: tags.included, excludedTags: tags.excluded,
            types: filters.types.map(\.rawValue), statuses: filters.statuses.map(\.rawValue),
            sort: filters.sort?.rawValue, order: filters.direction?.rawValue,
            contentRatings: ratings.map(\.rawValue)
        )
    }

    private func saveMangaDexFilters(_ selection: SourceRemoteFilterSelection) {
        MangaDexTagSelection.current = MangaDexTagSelection(
            included: selection.includedTags, excluded: selection.excludedTags
        )
        MangaDexCatalogueFilters.current = MangaDexCatalogueFilters(
            types: selection.types.compactMap(MangaDexCatalogueFilters.WorkType.init(rawValue:)),
            statuses: selection.statuses.compactMap(MangaDexCatalogueFilters.Status.init(rawValue:)),
            ratings: selection.contentRatings.map { $0.compactMap(MangaDexCatalogueFilters.Rating.init(rawValue:)) }
                ?? MangaDexCatalogueFilters.defaultRatings,
            sort: selection.sort.flatMap(MangaDexCatalogueFilters.Sort.init(rawValue:)),
            direction: selection.order.flatMap(MangaDexCatalogueFilters.Direction.init(rawValue:))
        )
    }

    @objc private func showBrowseMenu() {
        let initialSelection = isMangaDex ? savedMangaDexFilters : remoteFilters
        let controller = SourceDiscoverySheetViewController(
            categories: browseCategories,
            selectedID: selectedCategory?.id,
            exclusions: excludedTags,
            hideUnknown: hideUnclassified,
            remoteOptions: isMangaDex ? .mangaDex : remoteFilterOptions,
            remoteSelection: initialSelection,
            hiddenCount: manuallyHiddenIDs.count,
            hasTagNamespaces: sourceRecord.manifest.id == "local.hitomi",
            supportsSortOrder: supportsRemoteSortOrder,
            allowsCanvasSample: sourceRecord.manifest.id == "kei.webtoons.en",
            isMangaDex: isMangaDex
        )
        if isMangaDex {
            let loader = mangaDexTags
            controller.mangaDexCatalogue = loader.catalogue
            controller.loadMangaDexCatalogue = loader.load
        }
        if remoteFilterOptions?.supportsTagIndex == true, let runtime = runtime {
            controller.tagIndexLoader = { scope, initial, query, offset, completion in
                runtime.callDecoded(
                    "tagIndex", arguments: [scope, initial, query, offset] as [Any],
                    as: SourceTagIndexPage.self, completion: completion
                )
            }
        }
        controller.onApply = { [weak self] selectedID, exclusions, hideUnknown, didChooseSection, remoteSelection in
            guard let self = self else { return }
            let previousID = self.selectedCategory?.id
            let wasSearching = self.currentQuery != nil
            let remoteChanged = (self.isMangaDex || self.remoteFilterOptions != nil) &&
                initialSelection != remoteSelection
            if self.isMangaDex {
                self.saveMangaDexFilters(remoteSelection)
            } else {
                self.remoteFilters = remoteSelection
                if let data = try? JSONEncoder().encode(remoteSelection) {
                    UserDefaults.standard.set(
                        data, forKey: "explore.remote." + self.sourceRecord.manifest.id
                    )
                }
            }
            self.selectedCategory = self.browseCategories.first { $0.id == selectedID }
            self.excludedTags = exclusions
            self.hideUnclassified = hideUnknown

            let key = "explore.filters." + self.sourceRecord.manifest.id
            UserDefaults.standard.set(exclusions.sorted(), forKey: key)
            UserDefaults.standard.set(hideUnknown, forKey: key + ".hideUnknown")
            self.updateBrowseHeader()

            let sectionChanged = previousID != self.selectedCategory?.id || (wasSearching && didChooseSection)
            if sectionChanged {
                self.currentQuery = nil
                self.sourceSearchController.searchBar.text = nil
                self.sourceSearchController.searchBar.resignFirstResponder()
            }
            if sectionChanged || remoteChanged {
                self.loadFirstPage()
            } else {
                self.tableView.reloadData()
                self.updateEmptyState()
            }
        }
        controller.onRestoreHidden = { [weak self] in
            self?.restoreAllHiddenWorks()
        }
        controller.onRequestCanvasSample = { [weak self] in
            self?.verifyCanvasBLGLSample()
        }
        controller.modalPresentationStyle = .overFullScreen
        controller.modalTransitionStyle = .crossDissolve
        present(controller, animated: true)
    }

    private func persistHiddenIDs() {
        // Personal preference only; never deletes library/reader/download files.
        UserDefaults.standard.set(
            manuallyHiddenIDs.sorted(),
            forKey: "explore.hidden." + sourceRecord.manifest.id
        )
        updateBrowseHeader()
        tableView.reloadData()
        updateEmptyState()
    }

    private func hideWork(_ summary: SourceMangaSummary) {
        guard !summary.id.isEmpty else { return }
        manuallyHiddenIDs.insert(summary.id)
        persistHiddenIDs()
    }

    private func restoreAllHiddenWorks() {
        manuallyHiddenIDs.removeAll()
        persistHiddenIDs()
    }

    private func verifyCanvasBLGLSample() {
        guard sourceRecord.manifest.id == "kei.webtoons.en",
              !sampleLookupRunning,
              let runtime = runtime else { return }
        guard !excludedTags.isDisjoint(with: ["bl", "gl", "lgbtq"]) else {
            showMessage(
                title: "Amostra BL/GL",
                message: "Marque BL, GL ou LGBTQ+ nas exclusões antes de consultar a lista."
            )
            return
        }
        sampleLookupRunning = true
        // Do not leave stale positives after a failed or partial refresh.
        canvasBLGLSampleIDs.removeAll()
        updateBrowseHeader()
        tableView.reloadData()
        runtime.callDecoded(
            "classificationSample",
            as: SourceCanvasClassificationSample.self
        ) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.sampleLookupRunning = false
                switch result {
                case .success(let payload):
                    guard payload.source == "canvas-blgl-first-page",
                          payload.complete == false else {
                        self.showMessage(
                            title: "Amostra BL/GL",
                            message: "A fonte retornou um formato de classificação inesperado."
                        )
                        return
                    }
                    self.canvasBLGLSampleIDs = Set(
                        payload.titleNumbers.prefix(60).filter {
                            $0.range(
                                of: "^[0-9]{1,12}$",
                                options: .regularExpression
                            ) != nil
                        }
                    )
                    self.tableView.reloadData()
                    self.updateBrowseHeader()
                    self.updateEmptyState()
                    self.showMessage(
                        title: "Amostra BL/GL consultada",
                        message: "Foram reconhecidas " +
                            String(self.canvasBLGLSampleIDs.count) +
                            " obras da primeira página da categoria CANVAS BL/GL. " +
                            "As exclusões BL, GL ou LGBTQ+ usam essas correspondências " +
                            "somente nesta sessão. Isto não cobre o catálogo inteiro."
                    )
                case .failure(let error):
                    self.showMessage(
                        title: "Amostra BL/GL indisponível",
                        message: error.localizedDescription +
                            "\nNenhuma obra será excluída por esse cruzamento."
                    )
                }
            }
        }
    }

    private func updateEmptyState() {
        guard !loading, displayedItems.isEmpty else {
            tableView.backgroundView = nil
            return
        }
        let label = UILabel()
        label.numberOfLines = 0
        label.textAlignment = .center
        label.font = UIFont.systemFont(ofSize: 14)
        label.textColor = ThemeManager.shared.palette.secondaryText
        label.text = excludedTags.isEmpty && manuallyHiddenIDs.isEmpty
            ? "Nenhuma obra encontrada nesta seção."
            : "Nenhuma obra visível após aplicar suas preferências.\n" +
                "Desative exclusões ou restaure as obras ocultas em Explorar."
        label.frame = tableView.bounds.insetBy(dx: 28, dy: 20)
        tableView.backgroundView = label
    }

    @objc private func refreshPulled() {
        loadFirstPage()
    }

    private func loadRuntime() {
        guard sourceRecord.enabled else {
            showMessage(
                title: "Source desativada",
                message: "Ative essa source em Explorar antes de abri-la."
            )
            return
        }

        loading = true
        navigationItem.prompt = "Carregando source…"

        do {
            let loader = try InstalledSourceRuntimeLoader.defaultLoader()
            loader.load(sourceID: sourceRecord.manifest.id) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self = self else { return }

                    switch result {
                    case .success(let runtime):
                        self.runtime = runtime
                        self.loading = false
                        self.navigationItem.prompt = nil
                        self.loadBrowseCategories()
                        self.loadRemoteFilterOptions()
                        self.loadFirstPage()

                    case .failure(let error):
                        self.loading = false
                        self.navigationItem.prompt = nil
                        self.refreshControl?.endRefreshing()
                        self.showError(error)
                    }
                }
            }
        } catch {
            loading = false
            navigationItem.prompt = nil
            refreshControl?.endRefreshing()
            showError(error)
        }
    }

    private func loadFirstPage() {
        guard runtime != nil else {
            refreshControl?.endRefreshing()
            return
        }
        requestEpoch += 1
        currentPage = 1
        items = []
        hasNextPage = false
        tableView.reloadData()
        updateEmptyState()
        if loading {
            pendingReload = true
        } else {
            loadPage(1)
        }
    }

    private func loadPage(_ page: Int) {
        guard let runtime = runtime, !loading else {
            refreshControl?.endRefreshing()
            return
        }

        let epoch = requestEpoch
        let query = currentQuery
        let category = selectedCategory
        loading = true
        navigationItem.prompt = query != nil ? "Buscando…" :
            (category?.kind == "genre" ? "Filtrando gênero…" :
                (category?.kind == "latest" ? "Carregando recentes…" :
                    "Carregando listagem…"))

        let completion: (Result<SourcePagedMangaResult, Error>) -> Void = {
            [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.loading = false
                self.navigationItem.prompt = nil
                self.refreshControl?.endRefreshing()

                // Never allow an in-flight response for a previous category,
                // query or pagination sequence to overwrite the current UI.
                if epoch != self.requestEpoch || self.pendingReload {
                    self.pendingReload = false
                    self.loadPage(1)
                    return
                }

                switch result {
                case .success(let pageResult):
                    if page == 1 {
                        self.items = pageResult.items
                    } else {
                        let known = Set(self.items.map { $0.id })
                        var seen = known
                        self.items.append(contentsOf: pageResult.items.filter {
                            seen.insert($0.id).inserted
                        })
                    }

                    self.currentPage = page
                    self.hasNextPage = pageResult.hasNextPage
                    self.tableView.reloadData()
                    self.updateEmptyState()

                case .failure(let error):
                    self.showError(error)
                }
            }
        }

        if !isMangaDex && remoteFilterOptions != nil && remoteFilters.hasActiveFilters {
            // Remote filters must be applied at the source, before paging.
            // Using source.search for empty queries avoids the unfiltered
            // popular/browse paths and works with existing API v1.
            let categorySort = category?.kind == "latest"
                ? "Latest Updates" : "Popularity"
            let fallbackSort = query == nil ? categorySort : "Best Match"
            runtime.callDecoded(
                "search",
                arguments: [
                    query ?? "", page,
                    remoteFilters.arguments(
                        fallbackSort: fallbackSort, browseCategory: category?.id,
                        sourceID: sourceRecord.manifest.id
                    )
                ] as [Any],
                as: SourcePagedMangaResult.self,
                completion: completion
            )
        } else if let query = query, !query.isEmpty {
            runtime.callDecoded(
                "search",
                arguments: [query, page, [] as [Any]],
                as: SourcePagedMangaResult.self,
                completion: completion
            )
        } else if let category = category {
            runtime.callDecoded(
                "browse",
                arguments: [category.id, page],
                as: SourcePagedMangaResult.self,
                completion: completion
            )
        } else {
            runtime.callDecoded(
                "popular",
                arguments: [page],
                as: SourcePagedMangaResult.self,
                completion: completion
            )
        }
    }

    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        let query = (searchBar.text ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        currentQuery = query.isEmpty ? nil : query
        searchBar.resignFirstResponder()
        updateBrowseHeader()
        loadFirstPage()
    }

    func searchBarCancelButtonClicked(_ searchBar: UISearchBar) {
        currentQuery = nil
        updateBrowseHeader()
        loadFirstPage()
    }

    override func tableView(
        _ tableView: UITableView,
        numberOfRowsInSection section: Int
    ) -> Int {
        return displayedItems.count
    }

    override func tableView(
        _ tableView: UITableView,
        cellForRowAt indexPath: IndexPath
    ) -> UITableViewCell {
        guard let cell = tableView.dequeueReusableCell(
            withIdentifier: MangaCoverCell.reuseIdentifier,
            for: indexPath
        ) as? MangaCoverCell else {
            return UITableViewCell()
        }

        let item = displayedItems[indexPath.row]
        cell.configure(
            title: item.title,
            subtitle: item.url ?? item.id,
            coverURL: item.cover,
            allowedDomains: sourceRecord.manifest.domains
        )
        cell.accessoryType = .disclosureIndicator
        return cell
    }

    override func tableView(
        _ tableView: UITableView,
        willDisplay cell: UITableViewCell,
        forRowAt indexPath: IndexPath
    ) {
        guard indexPath.row == displayedItems.count - 1,
              hasNextPage,
              !loading else {
            return
        }

        loadPage(currentPage + 1)
    }

    override func tableView(
        _ tableView: UITableView,
        editActionsForRowAt indexPath: IndexPath
    ) -> [UITableViewRowAction]? {
        guard indexPath.section == 0, indexPath.row < displayedItems.count else {
            return nil
        }
        // Capture the exact work before async swipe actions or reloads shift
        // the row. Do not delete it from Library, history or downloads.
        let work = displayedItems[indexPath.row]
        let hide = UITableViewRowAction(style: .normal, title: "Ocultar") {
            [weak self] _, _ in
            self?.hideWork(work)
        }
        hide.backgroundColor = ThemeManager.shared.palette.secondaryText
        return [hide]
    }

    override func tableView(
        _ tableView: UITableView,
        didSelectRowAt indexPath: IndexPath
    ) {
        tableView.deselectRow(at: indexPath, animated: true)

        guard let runtime = runtime else { return }

        navigationController?.pushViewController(
            MangaDetailsViewController(
                sourceRecord: sourceRecord,
                runtime: runtime,
                summary: displayedItems[indexPath.row]
            ),
            animated: true
        )
    }

    private func showError(_ error: Error) {
        showMessage(title: "Erro da source", message: error.localizedDescription)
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


private struct SourceRemoteFilterOptions: Decodable {
    let tags: [String]
    let types: [String]
    let statuses: [String]
    let sorts: [String]
    // Absent for older adapters (e.g. WeebCentral); defaults preserve
    // their existing multi-select and include/exclude behavior.
    let supportsTagExclusions: Bool?
    let supportsTagIndex: Bool?
    let tagAliases: [String: String]?
    let singleTypeStatus: Bool?

    static let mangaDex = Self(
        tags: [], types: MangaDexCatalogueFilters.WorkType.allCases.map(\.rawValue),
        statuses: MangaDexCatalogueFilters.Status.allCases.map(\.rawValue),
        sorts: MangaDexCatalogueFilters.Sort.allCases.map(\.rawValue),
        supportsTagExclusions: true, supportsTagIndex: false, tagAliases: nil, singleTypeStatus: false
    )

    static func isIndexedTerm(_ value: String) -> Bool {
        guard value.count <= 178, !value.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0)
        }), let divider = value.firstIndex(of: ":") else { return false }
        let namespace = String(value[..<divider])
        let name = value[value.index(after: divider)...]
        return ["tag", "male", "female", "artist", "group", "series", "character", "type", "language"]
            .contains(namespace) && !name.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var allowsTagExclusions: Bool { return supportsTagExclusions != false }
    var requiresSingleTypeStatus: Bool { return singleTypeStatus == true }

    var isValid: Bool {
        func clean(_ items: [String], maxCount: Int) -> Bool {
            guard !items.isEmpty, items.count <= maxCount,
                  Set(items).count == items.count else { return false }
            return items.allSatisfy {
                $0.range(
                    of: "^[A-Za-z][A-Za-z0-9 .'-]{0,49}$",
                    options: .regularExpression
                ) != nil
            }
        }
        return (tags.isEmpty || clean(tags, maxCount: 60)) &&
            clean(types, maxCount: 16) &&
            clean(statuses, maxCount: 16) &&
            clean(sorts, maxCount: 16)
    }
}

// Generic optional Source API v1 filter values. Only values explicitly
// advertised by filterOptions are kept, never arbitrary query parameters.
private struct SourceRemoteFilterSelection: Codable, Equatable {
    var includedTags: [String] = []
    var excludedTags: [String] = []
    var types: [String] = []
    var statuses: [String] = []
    var sort: String? = nil
    var order: String? = nil
    var contentRatings: [String]? = nil

    var hasActiveFilters: Bool {
        return !includedTags.isEmpty || !excludedTags.isEmpty ||
            !types.isEmpty || !statuses.isEmpty ||
            sort != nil || order != nil
    }

    func sanitized(for options: SourceRemoteFilterOptions) -> SourceRemoteFilterSelection {
        var cleaned = SourceRemoteFilterSelection()
        if options.supportsTagIndex == true {
            func indexed(_ tags: [String]) -> [String] {
                var seen = Set<String>()
                return tags.map { options.tagAliases?[$0] ?? $0 }.filter {
                    SourceRemoteFilterOptions.isIndexedTerm($0) && seen.insert($0).inserted
                }
            }

            cleaned.excludedTags = options.allowsTagExclusions ? Array(indexed(excludedTags).prefix(12)) : []
            let included = indexed(includedTags).filter { !cleaned.excludedTags.contains($0) }
            cleaned.includedTags = Array(included.prefix(12 - cleaned.excludedTags.count))
        } else {
            cleaned.excludedTags = options.allowsTagExclusions
                ? options.tags.filter { excludedTags.contains($0) } : []
            cleaned.includedTags = options.tags.filter {
                includedTags.contains($0) && !cleaned.excludedTags.contains($0)
            }
        }
        cleaned.types = options.types.filter { types.contains($0) }
        cleaned.statuses = options.statuses.filter { statuses.contains($0) }
        if options.requiresSingleTypeStatus {
            cleaned.types = Array(cleaned.types.prefix(1))
            cleaned.statuses = Array(cleaned.statuses.prefix(1))
        }
        cleaned.sort = options.sorts.contains(sort ?? "") ? sort : nil
        cleaned.order = ["Ascending", "Descending"].contains(order ?? "") ? order : nil
        return cleaned
    }

    func arguments(fallbackSort: String, browseCategory: String?, sourceID: String) -> [String: Any] {
        var payload: [String: Any] = [
            "includedTags": includedTags,
            "excludedTags": excludedTags,
            "types": types,
            "statuses": statuses,
            "sort": sort ?? fallbackSort,
            "order": order ?? "Descending"
        ]
        // Their browse sections are expressed by sort. The adapters reject
        // undeclared keys, including an empty browseCategory.
        if !["kei.asurascans.en", "kei.weebcentral.en"].contains(sourceID) {
            payload["browseCategory"] = browseCategory ?? ""
        }
        return payload
    }
}

private struct SourceCanvasClassificationSample: Decodable {
    let source: String
    let complete: Bool
    let titleNumbers: [String]
}

// Content exclusions use only a source-provided classification label. Titles,
// covers, URL slugs, character names, and images are never used to infer genre.
private enum SourceTagMatcher {
    static func matches(_ tag: String, exclusion: String) -> Bool {
        let normalized = tag.folding(
            options: [.diacriticInsensitive, .caseInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
        .lowercased()
        .replacingOccurrences(
            of: "[^a-z0-9]+", with: " ", options: .regularExpression
        )
        .trimmingCharacters(in: .whitespacesAndNewlines)

        switch exclusion {
        case "bl":
            return ["bl", "boys love", "boy s love", "yaoi", "shounen ai",
                    "shonen ai"].contains(normalized)
        case "gl":
            return ["gl", "girls love", "girl s love", "yuri", "shoujo ai",
                    "shojo ai"].contains(normalized)
        case "lgbtq":
            return ["lgbt", "lgbtq", "lgbtqia", "lgbtqia plus", "queer"]
                .contains(normalized)
        case "harem":
            return ["harem", "reverse harem", "harém"].contains(normalized)
        case "horror":
            return ["horror", "terror"].contains(normalized)
        default:
            return false
        }
    }
}


// The source browser and picker both call this loader on the main queue.
private final class MangaDexTagsLoader {
    private(set) var catalogue: MangaDexTagCatalogue?
    private var client: HTTPClient?
    private var pending: [(Result<MangaDexTagCatalogue, Error>) -> Void] = []

    func load(completion: @escaping (Result<MangaDexTagCatalogue, Error>) -> Void) {
        if let catalogue = catalogue {
            completion(.success(catalogue))
            return
        }
        pending.append(completion)
        guard client == nil else { return }

        let policy = HTTPPolicy(allowedDomains: ["api.mangadex.org"], maxResponseBytes: 512 * 1024)
        let client = HTTPClient(policy: policy, cookieStorage: nil)
        self.client = client
        client.sendReadingRequest(
            HTTPRequest(url: "https://api.mangadex.org/manga/tag", headers: ["Accept": "application/json"]),
            mangaDexCompatibility: true
        ) { [weak self] response in
            let result = response.flatMap { reply -> Result<MangaDexTagCatalogue, Error> in
                guard reply.statusCode == 200 else {
                    return .failure(MangaDexTagCatalogue.CatalogueError.status(reply.statusCode))
                }
                return Result { try MangaDexTagCatalogue.decode(reply.data) }
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                if case .success(let catalogue) = result { self.catalogue = catalogue }
                self.client = nil
                let callbacks = self.pending
                self.pending.removeAll()
                callbacks.forEach { $0(result) }
            }
        }
    }
}

private struct SourceIndexedTag: Decodable {
    let term: String
    let name: String
    let namespace: String
    let count: Int?
}

private struct SourceTagIndexPage: Decodable {
    let items: [SourceIndexedTag]
    let nextOffset: Int?
}

private final class SourceTagIndexViewController: UITableViewController, UISearchBarDelegate {
    typealias Loader = (
        String, String, String, Int, @escaping (Result<SourceTagIndexPage, Error>) -> Void
    ) -> Void

    private static let scopes = [
        ("tags", "Temas"), ("tag", "Tags gerais"), ("female", "Femininas"),
        ("male", "Masculinas"), ("artist", "Artistas"), ("group", "Grupos"),
        ("series", "Séries"), ("character", "Personagens"),
        ("type", "Tipos de obra"), ("language", "Idiomas")
    ]

    private let load: Loader
    private let allowsExclusions: Bool
    private let hasTagNamespaces: Bool
    private let onSave: ([String], [String]) -> Void
    private var included: [String]
    private var excluded: [String]
    private var scope = "tags"
    private var initial = "a"
    private var query = ""
    private var entries: [SourceIndexedTag] = []
    private var offset: Int?
    private var loading = false
    private var errorMessage: String?
    private var generation = 0
    private var pendingSearch: DispatchWorkItem?

    private let search = UISearchBar()
    private let mode = UISegmentedControl(items: ["Incluir", "Excluir"])
    private let scopeButton = UIButton(type: .system)
    private let letterButton = UIButton(type: .system)

    init(
        included: [String], excluded: [String], allowsExclusions: Bool, hasTagNamespaces: Bool,
        loader: @escaping Loader, onSave: @escaping ([String], [String]) -> Void
    ) {
        self.included = included
        self.excluded = excluded
        self.allowsExclusions = allowsExclusions
        self.hasTagNamespaces = hasTagNamespaces
        self.load = loader
        self.onSave = onSave
        super.init(style: .grouped)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Todas as tags"
        ThemeManager.shared.style(tableView: tableView)
        tableView.keyboardDismissMode = .onDrag
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .cancel, target: self, action: #selector(cancelTapped)
        )
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "Concluir", style: .done, target: self, action: #selector(saveTapped)
        )

        search.placeholder = "Buscar uma tag"
        search.autocapitalizationType = .none
        search.autocorrectionType = .no
        search.delegate = self
        ThemeManager.shared.style(searchBar: search)
        mode.selectedSegmentIndex = 0
        mode.setEnabled(allowsExclusions, forSegmentAt: 1)
        scopeButton.setTitle("Temas ▾", for: .normal)
        scopeButton.accessibilityLabel = "Categoria de tags"
        scopeButton.addTarget(self, action: #selector(scopeTapped), for: .touchUpInside)
        letterButton.setTitle("A ▾", for: .normal)
        letterButton.accessibilityLabel = "Letra inicial"
        letterButton.addTarget(self, action: #selector(letterTapped), for: .touchUpInside)

        let controls = UIStackView(arrangedSubviews: [scopeButton, letterButton, mode])
        scopeButton.isHidden = !hasTagNamespaces
        mode.isHidden = !allowsExclusions
        controls.axis = .horizontal
        controls.spacing = 8
        controls.alignment = .center
        controls.distribution = .fillEqually

        let header = UIView(frame: CGRect(x: 0, y: 0, width: tableView.bounds.width, height: 100))
        let stack = UIStackView(arrangedSubviews: [search, controls])
        stack.axis = .vertical
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: header.topAnchor),
            stack.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -10),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: header.bottomAnchor),
            controls.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ])
        tableView.tableHeaderView = header
        resetList()
    }

    private func resetList(after delay: TimeInterval = 0) {
        pendingSearch?.cancel()
        generation += 1
        entries.removeAll()
        offset = 0
        loading = false
        errorMessage = nil
        let current = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.generation == current else { return }
            self.requestPage()
        }
        pendingSearch = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        tableView.reloadData()
    }

    private func requestPage() {
        guard let start = offset, !loading else { return }
        loading = true
        let current = generation
        load(scope, initial, query, start) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self, self.generation == current else { return }
                self.loading = false
                switch result {
                case .success(let page):
                    var seen = Set(self.entries.map { $0.term })
                    self.entries.append(contentsOf: page.items.filter {
                        SourceRemoteFilterOptions.isIndexedTerm($0.term) && seen.insert($0.term).inserted
                    })
                    self.offset = page.nextOffset.flatMap { $0 > start ? $0 : nil }
                    self.errorMessage = nil
                case .failure(let error):
                    self.offset = nil
                    self.errorMessage = error.localizedDescription
                }
                self.tableView.reloadData()
            }
        }
    }

    func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        letterButton.isEnabled = query.isEmpty && scope != "type" && scope != "language"
        resetList(after: 0.35)
    }

    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        searchBar.resignFirstResponder()
        resetList()
    }

    override func numberOfSections(in tableView: UITableView) -> Int { return 2 }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        return section == 0 ? "Selecionadas" : "Tags da fonte"
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return section == 0 ? included.count + excluded.count : max(1, entries.count)
    }

    private func selectedTerm(at row: Int) -> String {
        return row < included.count ? included[row] : excluded[row - included.count]
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "IndexedTag") ??
            UITableViewCell(style: .subtitle, reuseIdentifier: "IndexedTag")
        let palette = ThemeManager.shared.palette
        cell.backgroundColor = palette.background
        cell.textLabel?.textColor = palette.primaryText
        cell.detailTextLabel?.textColor = palette.secondaryText
        cell.detailTextLabel?.text = nil
        cell.textLabel?.numberOfLines = 0
        cell.accessoryType = .none
        cell.selectionStyle = .default

        if indexPath.section == 0 {
            let term = selectedTerm(at: indexPath.row)
            cell.textLabel?.text = term
            cell.detailTextLabel?.text = indexPath.row < included.count ? "Incluída · toque para remover" :
                "Excluída · toque para remover"
        } else if entries.isEmpty {
            cell.textLabel?.text = errorMessage.map { $0 + " · toque para tentar novamente" } ??
                (offset != nil ? "Carregando tags…" : "Nenhuma tag encontrada.")
            cell.selectionStyle = errorMessage == nil ? .none : .default
        } else {
            let entry = entries[indexPath.row]
            cell.textLabel?.text = entry.name
            let selection = included.contains(entry.term) ? " · Incluída" :
                (excluded.contains(entry.term) ? " · Excluída" : "")
            let count = entry.count.map { " · " + String($0) + " obras" } ?? ""
            cell.detailTextLabel?.text = entry.namespace + count + selection
            cell.accessoryType = selection.isEmpty ? .none : .checkmark
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        if indexPath.section == 1, !entries.isEmpty, indexPath.row >= entries.count - 6 {
            // Avoid reloading the table during UIKit's willDisplay callback.
            DispatchQueue.main.async { [weak self] in self?.requestPage() }
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if indexPath.section == 0 {
            let term = selectedTerm(at: indexPath.row)
            included.removeAll { $0 == term }
            excluded.removeAll { $0 == term }
        } else if entries.isEmpty {
            if errorMessage != nil { resetList() }
            return
        } else {
            let term = entries[indexPath.row].term
            let excluding = allowsExclusions && mode.selectedSegmentIndex == 1
            let wasSelected = excluding ? excluded.contains(term) : included.contains(term)
            let alreadyPresent = included.contains(term) || excluded.contains(term)
            if !alreadyPresent && included.count + excluded.count >= 12 {
                let alert = UIAlertController(title: "Limite de tags", message: "Remova uma das 12 tags selecionadas para adicionar outra.", preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                present(alert, animated: true)
                return
            }
            included.removeAll { $0 == term }
            excluded.removeAll { $0 == term }
            if !wasSelected {
                if excluding { excluded.append(term) } else { included.append(term) }
            }
        }
        tableView.reloadData()
    }

    @objc private func scopeTapped() {
        showChoices(title: "Categoria de tags", anchor: scopeButton, choices: Self.scopes) { [weak self] value, label in
            guard let self = self else { return }
            self.scope = value
            self.scopeButton.setTitle(label + " ▾", for: .normal)
            self.letterButton.isEnabled = self.query.isEmpty && value != "type" && value != "language"
            self.resetList()
        }
    }

    @objc private func letterTapped() {
        let letters = "abcdefghijklmnopqrstuvwxyz".map { (String($0), String($0).uppercased()) }
        showChoices(title: "Letra inicial", anchor: letterButton, choices: letters + [("123", "123 / outras")]) { [weak self] value, label in
            guard let self = self else { return }
            self.initial = value
            self.letterButton.setTitle(label + " ▾", for: .normal)
            self.resetList()
        }
    }

    private func showChoices(
        title: String, anchor: UIView, choices: [(String, String)],
        selection: @escaping (String, String) -> Void
    ) {
        search.resignFirstResponder()
        let dialog = UIAlertController(title: title, message: nil, preferredStyle: .actionSheet)
        for (value, label) in choices {
            dialog.addAction(UIAlertAction(title: label, style: .default) { _ in selection(value, label) })
        }
        dialog.addAction(UIAlertAction(title: "Cancelar", style: .cancel))
        dialog.popoverPresentationController?.sourceView = anchor
        dialog.popoverPresentationController?.sourceRect = anchor.bounds
        present(dialog, animated: true)
    }

    @objc private func saveTapped() {
        let callback = onSave
        let selected = included
        let rejected = excluded
        dismiss(animated: true) { callback(selected, rejected) }
    }

    @objc private func cancelTapped() { dismiss(animated: true) }
}

// A custom iOS 12 UIKit bottom sheet replaces UIAlertController actionSheet.
// It is full-screen dimmed even on iPad, and its content is vertically scrollable
// on older 4-inch devices. Categories come solely from optional source metadata.
private final class SourceDiscoverySheetViewController: UIViewController, UISearchBarDelegate {
    typealias FilterCallback = (
        String?, Set<String>, Bool, Bool, SourceRemoteFilterSelection
    ) -> Void
    var onApply: FilterCallback?
    var onRestoreHidden: (() -> Void)?
    var onRequestCanvasSample: (() -> Void)?
    var tagIndexLoader: SourceTagIndexViewController.Loader?
    var mangaDexCatalogue: MangaDexTagCatalogue?
    var loadMangaDexCatalogue: ((@escaping (Result<MangaDexTagCatalogue, Error>) -> Void) -> Void)?

    private let indexedTagsButton = UIButton(type: .system)
    private let categories: [SourceBrowseCategory]
    private var selectedID: String?
    private var exclusions: Set<String>
    private var hideUnknown: Bool
    private var didChooseSection = false
    private let remoteOptions: SourceRemoteFilterOptions?
    private var remoteSelection: SourceRemoteFilterSelection
    private let hiddenCount: Int
    private let allowsCanvasSample: Bool
    private let hasTagNamespaces: Bool
    private let supportsSortOrder: Bool
    private let isMangaDex: Bool
    private let mangaDexTagSections = UIStackView()
    private let mangaDexTagSearch = UISearchBar()
    private var loadingMangaDexTags = false
    private var mangaDexTagsError: String?

    private let backdrop = UIControl()
    private let sheet = UIView()
    private let scroller = UIScrollView()
    private let content = UIStackView()
    private let footer = UIView()
    private let infoLabel = UILabel()
    private let unknownToggle = UISwitch()
    private var categoryChips: [String: UIButton] = [:]
    private var exclusionChips: [String: UIButton] = [:]
    private var remoteTagChips: [String: UIButton] = [:]
    private var remoteTypeChips: [String: UIButton] = [:]
    private var remoteStatusChips: [String: UIButton] = [:]
    private var remoteSortChips: [String: UIButton] = [:]
    private var remoteOrderChips: [String: UIButton] = [:]
    private var ratingChips: [String: UIButton] = [:]

    private let exclusionChoices: [(id: String, label: String)] = [
        ("bl", "BL (Boys' Love)"),
        ("gl", "GL (Girls' Love)"),
        ("lgbtq", "LGBTQ+"),
        ("harem", "Harém"),
        ("horror", "Terror")
    ]

    init(
        categories: [SourceBrowseCategory],
        selectedID: String?,
        exclusions: Set<String>,
        hideUnknown: Bool,
        remoteOptions: SourceRemoteFilterOptions?,
        remoteSelection: SourceRemoteFilterSelection,
        hiddenCount: Int,
        hasTagNamespaces: Bool,
        supportsSortOrder: Bool,
        allowsCanvasSample: Bool,
        isMangaDex: Bool = false
    ) {
        self.categories = categories
        self.selectedID = selectedID
        self.exclusions = exclusions
        self.hideUnknown = hideUnknown
        self.remoteOptions = remoteOptions
        self.remoteSelection = remoteSelection
        self.hiddenCount = hiddenCount
        self.hasTagNamespaces = hasTagNamespaces
        self.supportsSortOrder = supportsSortOrder
        self.allowsCanvasSample = allowsCanvasSample
        self.isMangaDex = isMangaDex
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let palette = ThemeManager.shared.palette
        view.backgroundColor = .clear

        backdrop.translatesAutoresizingMaskIntoConstraints = false
        backdrop.backgroundColor = UIColor.black.withAlphaComponent(0.62)
        backdrop.addTarget(
            self, action: #selector(closeTapped), for: .touchUpInside
        )
        view.addSubview(backdrop)

        sheet.translatesAutoresizingMaskIntoConstraints = false
        sheet.backgroundColor = palette.background
        sheet.layer.cornerRadius = 22
        sheet.layer.masksToBounds = true
        view.addSubview(sheet)

        let preferredWidth = sheet.widthAnchor.constraint(equalToConstant: 560)
        preferredWidth.priority = UILayoutPriority(750)
        NSLayoutConstraint.activate([
            backdrop.topAnchor.constraint(equalTo: view.topAnchor),
            backdrop.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            backdrop.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            backdrop.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            sheet.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            sheet.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor),
            sheet.widthAnchor.constraint(lessThanOrEqualToConstant: 560),
            preferredWidth,
            sheet.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            sheet.heightAnchor.constraint(equalTo: view.heightAnchor, multiplier: 0.88)
        ])

        let heading = UILabel()
        heading.translatesAutoresizingMaskIntoConstraints = false
        heading.text = "Explorar"
        heading.font = UIFont.systemFont(ofSize: 23, weight: .bold)
        heading.textColor = palette.primaryText
        sheet.addSubview(heading)

        let close = UIButton(type: .system)
        close.translatesAutoresizingMaskIntoConstraints = false
        close.setTitle("✕", for: .normal)
        close.setTitleColor(palette.secondaryText, for: .normal)
        close.titleLabel?.font = UIFont.systemFont(ofSize: 19, weight: .medium)
        close.accessibilityLabel = "Fechar filtros"
        close.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        sheet.addSubview(close)

        scroller.translatesAutoresizingMaskIntoConstraints = false
        scroller.alwaysBounceVertical = true
        scroller.showsVerticalScrollIndicator = true
        scroller.keyboardDismissMode = .onDrag
        sheet.addSubview(scroller)

        content.translatesAutoresizingMaskIntoConstraints = false
        content.axis = .vertical
        content.spacing = 14
        content.alignment = .fill
        scroller.addSubview(content)

        footer.translatesAutoresizingMaskIntoConstraints = false
        footer.backgroundColor = palette.barBackground
        sheet.addSubview(footer)

        NSLayoutConstraint.activate([
            heading.leadingAnchor.constraint(equalTo: sheet.leadingAnchor, constant: 22),
            heading.topAnchor.constraint(equalTo: sheet.topAnchor, constant: 19),
            heading.trailingAnchor.constraint(lessThanOrEqualTo: close.leadingAnchor, constant: -8),

            close.trailingAnchor.constraint(equalTo: sheet.trailingAnchor, constant: -17),
            close.topAnchor.constraint(equalTo: sheet.topAnchor, constant: 12),
            close.widthAnchor.constraint(equalToConstant: 44),
            close.heightAnchor.constraint(equalToConstant: 44),

            scroller.topAnchor.constraint(equalTo: sheet.topAnchor, constant: 65),
            scroller.leadingAnchor.constraint(equalTo: sheet.leadingAnchor),
            scroller.trailingAnchor.constraint(equalTo: sheet.trailingAnchor),
            scroller.bottomAnchor.constraint(equalTo: footer.topAnchor),

            content.topAnchor.constraint(equalTo: scroller.topAnchor, constant: 12),
            content.leadingAnchor.constraint(equalTo: scroller.leadingAnchor, constant: 18),
            content.trailingAnchor.constraint(equalTo: scroller.trailingAnchor, constant: -18),
            content.bottomAnchor.constraint(equalTo: scroller.bottomAnchor, constant: -22),
            content.widthAnchor.constraint(equalTo: scroller.widthAnchor, constant: -36),

            footer.leadingAnchor.constraint(equalTo: sheet.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: sheet.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 74)
        ])

        createSections()
        createFooter()
        refreshSelections()
        if isMangaDex && mangaDexCatalogue == nil { fetchMangaDexTags() }
    }

    private func createSections() {
        let rankings = categories.filter { $0.kind != "genre" }
        let genres = categories.filter { $0.kind == "genre" }
        let normal = SourceBrowseCategory(
            id: "popular", title: "Populares", kind: "ranking"
        )
        addSection(
            title: "DESCUBRA",
            subtitle: "Selecione uma lista da fonte.",
            choices: [(normal.id, normal.title)] +
                rankings.map { ($0.id, $0.id == "latest" ? "Recentes" : $0.title) },
            selection: .category
        )
        if !genres.isEmpty {
            addSection(
                title: "GÊNERO",
                subtitle: "Uma categoria remota por vez, conforme a fonte.",
                choices: genres.map { ($0.id, $0.title) },
                selection: .category
            )
        }

        if let options = remoteOptions {
            if tagIndexLoader != nil {
                updateIndexedTagsButton()
                indexedTagsButton.contentHorizontalAlignment = .left
                indexedTagsButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
                indexedTagsButton.addTarget(self, action: #selector(openIndexedTags), for: .touchUpInside)
                content.addArrangedSubview(indexedTagsButton)
            } else if !options.tags.isEmpty {
                addSection(
                    title: "GÊNEROS E TAGS DA FONTE",
                    subtitle: options.allowsTagExclusions
                        ? "1 toque: excluir (vermelho) • 2: incluir (azul) • 3: limpar. " +
                            "O site aplica os filtros antes da paginação."
                        : "Toque para incluir uma tag ou limpar a seleção.",
                    choices: options.tags.map { ($0, $0) },
                    selection: .remoteTag
                )
            }
            if options.types != ["Todos"] {
                addSection(
                    title: "TIPO DE OBRA",
                    subtitle: options.requiresSingleTypeStatus
                        ? "Um tipo por vez. Nenhum marcado = todos."
                        : "Escolha os tipos aceitos. Nenhum marcado = todos.",
                    choices: options.types.map { ($0, $0) },
                    selection: .remoteType
                )
            }
            if isMangaDex {
                addSection(
                    title: "CLASSIFICAÇÃO DE CONTEÚDO",
                    subtitle: "As opções 18+ precisam ser selecionadas. Sem seleção, use Livre e Sugestivo.",
                    choices: MangaDexCatalogueFilters.Rating.allCases.map { ($0.rawValue, $0.title) },
                    selection: .contentRating
                )
            }
            if options.statuses != ["Todos"] {
                addSection(
                    title: "STATUS",
                    subtitle: options.requiresSingleTypeStatus
                        ? "Um status por vez. Nenhum marcado = todos."
                        : "Selecione um ou mais status. Nenhum = todos.",
                    choices: options.statuses.map {
                        ($0, isMangaDex ? MangaDexCatalogueFilters.Status(rawValue: $0)?.title ?? $0 : $0)
                    },
                    selection: .remoteStatus
                )
            }
            addSection(
                title: "ORDENAR POR",
                subtitle: "Sem seleção, use a ordenação da seção atual.",
                choices: options.sorts.map {
                    ($0, isMangaDex ? MangaDexCatalogueFilters.Sort(rawValue: $0)?.label ?? $0 : $0)
                },
                selection: .remoteSort
            )
            if supportsSortOrder {
                addSection(
                    title: "ORDEM",
                    subtitle: "Sem seleção = decrescente.",
                    choices: [
                        ("Ascending", "Crescente"), ("Descending", "Decrescente")
                    ],
                    selection: .remoteOrder
                )
            }
        }

        if isMangaDex {
            mangaDexTagSearch.placeholder = "Buscar uma tag"
            mangaDexTagSearch.autocapitalizationType = .none
            mangaDexTagSearch.autocorrectionType = .no
            mangaDexTagSearch.delegate = self
            ThemeManager.shared.style(searchBar: mangaDexTagSearch)
            scroller.keyboardDismissMode = .onDrag
            content.addArrangedSubview(mangaDexTagSearch)
            mangaDexTagSections.axis = .vertical
            mangaDexTagSections.spacing = content.spacing
            content.addArrangedSubview(mangaDexTagSections)
            renderMangaDexTags()
        }

        // Preserve older local exclusions if a source gains remote filters;
        // otherwise show only the source-backed filter controls.
        if remoteOptions == nil || !exclusions.isEmpty {
            addSection(
                title: remoteOptions == nil ? "EXCLUIR TAGS" : "EXCLUSÕES LOCAIS ANTIGAS",
                subtitle: "Oculta obras com tags explícitas correspondentes.",
                choices: exclusionChoices.map { ($0.id, $0.label) },
                selection: .exclusion
            )
        }

        let unknownRow = UIStackView()
        unknownRow.axis = .horizontal
        unknownRow.alignment = .center
        unknownRow.spacing = 12
        let unknownLabel = UILabel()
        unknownLabel.text = "Ocultar obras sem tags"
        unknownLabel.font = UIFont.systemFont(ofSize: 14, weight: .medium)
        unknownLabel.textColor = ThemeManager.shared.palette.primaryText
        unknownLabel.numberOfLines = 2
        unknownRow.addArrangedSubview(unknownLabel)
        unknownToggle.onTintColor = ThemeManager.shared.palette.accent
        unknownToggle.addTarget(
            self, action: #selector(unknownChanged), for: .valueChanged
        )
        unknownRow.addArrangedSubview(unknownToggle)
        if remoteOptions == nil || !exclusions.isEmpty {
            content.addArrangedSubview(unknownRow)
        }

        infoLabel.numberOfLines = 0
        infoLabel.textColor = ThemeManager.shared.palette.secondaryText
        infoLabel.font = UIFont.systemFont(ofSize: 12)
        if let options = remoteOptions {
            infoLabel.text = options.allowsTagExclusions
                ? "Filtros enviados ao mecanismo da fonte antes da paginação. " +
                    "Os resultados dependem das tags cadastradas no site. " +
                    "Filtros locais antigos podem continuar ocultando itens."
                : "Esta fonte oferece inclusão de tags. Os filtros são aplicados antes da paginação."
        } else {
            infoLabel.text = "Os filtros de exclusão usam apenas tags informadas na " +
                "listagem da fonte. A ausência de tags não comprova que a obra " +
                "não contém o tema excluído. Não analisamos títulos ou imagens."
        }
        content.addArrangedSubview(infoLabel)

        if allowsCanvasSample {
            let separator = UILabel()
            separator.text = "REFERÊNCIA OFICIAL (OPCIONAL)"
            separator.textColor = ThemeManager.shared.palette.secondaryText
            separator.font = UIFont.systemFont(ofSize: 11, weight: .bold)
            content.addArrangedSubview(separator)

            let description = UILabel()
            description.numberOfLines = 0
            description.font = UIFont.systemFont(ofSize: 12)
            description.textColor = ThemeManager.shared.palette.secondaryText
            description.text = "Consulta somente a primeira página da categoria " +
                "CANVAS BL/GL. Identifica algumas obras que não possuem tag na " +
                "listagem atual, mas NÃO cobre todo o catálogo."
            content.addArrangedSubview(description)

            let verify = makeWideAction(
                title: "Verificar 1 página do CANVAS BL/GL",
                action: #selector(verifyCanvasSampleTapped)
            )
            content.addArrangedSubview(verify)
        }

        if hiddenCount > 0 {
            let heading = UILabel()
            heading.text = "OBRAS OCULTAS (" + String(hiddenCount) + ")"
            heading.font = UIFont.systemFont(ofSize: 11, weight: .bold)
            heading.textColor = ThemeManager.shared.palette.secondaryText
            content.addArrangedSubview(heading)

            let restore = makeWideAction(
                title: "Restaurar todas as obras ocultas",
                action: #selector(restoreHiddenTapped(_:))
            )
            content.addArrangedSubview(restore)
        }
    }

    @objc private func fetchMangaDexTags() {
        guard let load = loadMangaDexCatalogue, !loadingMangaDexTags else { return }
        loadingMangaDexTags = true
        mangaDexTagsError = nil
        renderMangaDexTags()
        load { [weak self] result in
            guard let self = self else { return }
            self.loadingMangaDexTags = false
            switch result {
            case .success(let catalogue): self.mangaDexCatalogue = catalogue
            case .failure(let error): self.mangaDexTagsError = error.localizedDescription
            }
            self.renderMangaDexTags()
            self.refreshSelections()
        }
    }

    private func renderMangaDexTags() {
        for view in mangaDexTagSections.arrangedSubviews {
            mangaDexTagSections.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        remoteTagChips.removeAll()
        mangaDexTagSearch.isUserInteractionEnabled = mangaDexCatalogue != nil
        let explanation = UILabel()
        explanation.numberOfLines = 0
        explanation.font = UIFont.systemFont(ofSize: 12)
        explanation.textColor = ThemeManager.shared.palette.secondaryText
        guard let catalogue = mangaDexCatalogue else {
            explanation.text = mangaDexTagsError ?? "Carregando tags do MangaDex…"
            mangaDexTagSections.addArrangedSubview(explanation)
            if mangaDexTagsError != nil {
                mangaDexTagSections.addArrangedSubview(
                    makeWideAction(title: "Tentar carregar tags", action: #selector(fetchMangaDexTags))
                )
            }
            return
        }
        let query = (mangaDexTagSearch.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = catalogue.matching(query)
        explanation.text = matching.isEmpty ? "Nenhuma tag encontrada." :
            "Tags · 1 toque para excluir, 2 para incluir, 3 para limpar."
        mangaDexTagSections.addArrangedSubview(explanation)
        for (group, heading) in [("Gênero", "GÊNEROS"), ("Tema", "TEMAS"),
                                 ("Formato", "FORMATOS"), ("Conteúdo", "TAGS DE CONTEÚDO"), ("Tag", "OUTRAS TAGS")] {
            let tags = matching.filter { $0.group == group }
            guard !tags.isEmpty else { continue }
            addSection(title: heading, subtitle: "", choices: tags.map { ($0.id, $0.name) },
                       selection: .remoteTag, container: mangaDexTagSections)
        }
    }

    func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        renderMangaDexTags()
        refreshSelections()
    }

    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        searchBar.resignFirstResponder()
    }

    private func makeWideAction(title: String, action: Selector) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.setTitleColor(ThemeManager.shared.palette.primaryText, for: .normal)
        button.backgroundColor = ThemeManager.shared.palette.secondaryBackground
        button.titleLabel?.font = UIFont.systemFont(ofSize: 13, weight: .semibold)
        button.titleLabel?.numberOfLines = 2
        button.layer.cornerRadius = 12
        button.contentEdgeInsets = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true
        button.addTarget(self, action: action, for: .touchUpInside)
        return button
    }

    @objc private func restoreHiddenTapped(_ sender: UIButton) {
        onRestoreHidden?()
        sender.setTitle("Obras restauradas", for: .normal)
        sender.isEnabled = false
    }

    @objc private func verifyCanvasSampleTapped() {
        // Save any changes to the filter sheet before the explicitly
        // requested one-page network lookup begins.
        let applied = onApply
        let lookup = onRequestCanvasSample
        dismiss(animated: true) {
            applied?(
                self.selectedID, self.exclusions, self.hideUnknown,
                self.didChooseSection, self.remoteSelection
            )
            lookup?()
        }
    }

    private enum ChoiceKind {
        case category, exclusion, remoteTag, remoteType, remoteStatus,
             remoteSort, remoteOrder, contentRating
    }

    private func addSection(
        title: String,
        subtitle: String,
        choices: [(String, String)],
        selection: ChoiceKind,
        container: UIStackView? = nil
    ) {
        let target = container ?? content
        let header = UILabel()
        header.text = title
        header.textColor = ThemeManager.shared.palette.secondaryText
        header.font = UIFont.systemFont(ofSize: 11, weight: .bold)
        target.addArrangedSubview(header)

        if !subtitle.isEmpty {
            let detail = UILabel()
            detail.text = subtitle
            detail.numberOfLines = 0
            detail.textColor = ThemeManager.shared.palette.secondaryText
            detail.font = UIFont.systemFont(ofSize: 12)
            target.addArrangedSubview(detail)
        }

        for start in stride(from: 0, to: choices.count, by: 2) {
            let row = UIStackView()
            row.axis = .horizontal
            row.spacing = 8
            row.distribution = .fillEqually
            let end = min(start + 2, choices.count)
            for index in start..<end {
                let choice = choices[index]
                let button = UIButton(type: .system)
                button.setTitle(choice.1, for: .normal)
                button.titleLabel?.font = UIFont.systemFont(ofSize: 13, weight: .medium)
                button.titleLabel?.numberOfLines = 2
                button.titleLabel?.textAlignment = .center
                button.layer.cornerRadius = 12
                button.layer.borderWidth = 1
                button.contentEdgeInsets = UIEdgeInsets(
                    top: 7, left: 7, bottom: 7, right: 7
                )
                button.heightAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
                switch selection {
                case .category:
                    button.accessibilityIdentifier = "discover.category." + choice.0
                    categoryChips[choice.0] = button
                    button.addTarget(self, action: #selector(categoryTapped(_:)), for: .touchUpInside)
                case .exclusion:
                    button.accessibilityIdentifier = "discover.exclude." + choice.0
                    exclusionChips[choice.0] = button
                    button.addTarget(self, action: #selector(exclusionTapped(_:)), for: .touchUpInside)
                case .remoteTag:
                    button.accessibilityIdentifier = "discover.remote.tag." + choice.0
                    remoteTagChips[choice.0] = button
                    button.addTarget(self, action: #selector(remoteTagTapped(_:)), for: .touchUpInside)
                case .remoteType:
                    button.accessibilityIdentifier = "discover.remote.type." + choice.0
                    remoteTypeChips[choice.0] = button
                    button.addTarget(self, action: #selector(remoteTypeTapped(_:)), for: .touchUpInside)
                case .remoteStatus:
                    button.accessibilityIdentifier = "discover.remote.status." + choice.0
                    remoteStatusChips[choice.0] = button
                    button.addTarget(self, action: #selector(remoteStatusTapped(_:)), for: .touchUpInside)
                case .remoteSort:
                    button.accessibilityIdentifier = "discover.remote.sort." + choice.0
                    remoteSortChips[choice.0] = button
                    button.addTarget(self, action: #selector(remoteSortTapped(_:)), for: .touchUpInside)
                case .remoteOrder:
                    button.accessibilityIdentifier = "discover.remote.order." + choice.0
                    remoteOrderChips[choice.0] = button
                    button.addTarget(self, action: #selector(remoteOrderTapped(_:)), for: .touchUpInside)
                case .contentRating:
                    button.accessibilityIdentifier = "discover.remote.rating." + choice.0
                    ratingChips[choice.0] = button
                    button.addTarget(self, action: #selector(contentRatingTapped(_:)), for: .touchUpInside)
                }
                row.addArrangedSubview(button)
            }
            if end == start + 1 {
                row.addArrangedSubview(UIView())
            }
            target.addArrangedSubview(row)
        }
    }

    private func createFooter() {
        let clear = UIButton(type: .system)
        clear.translatesAutoresizingMaskIntoConstraints = false
        clear.setTitle("Limpar", for: .normal)
        clear.setTitleColor(ThemeManager.shared.palette.primaryText, for: .normal)
        clear.titleLabel?.font = UIFont.systemFont(ofSize: 14, weight: .semibold)
        clear.backgroundColor = ThemeManager.shared.palette.secondaryBackground
        clear.layer.cornerRadius = 12
        clear.addTarget(self, action: #selector(clearTapped), for: .touchUpInside)

        let apply = UIButton(type: .system)
        apply.translatesAutoresizingMaskIntoConstraints = false
        apply.setTitle("Aplicar filtros", for: .normal)
        apply.setTitleColor(.white, for: .normal)
        apply.titleLabel?.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        apply.backgroundColor = ThemeManager.shared.palette.accent
        apply.layer.cornerRadius = 12
        apply.addTarget(self, action: #selector(applyTapped), for: .touchUpInside)

        footer.addSubview(clear)
        footer.addSubview(apply)
        NSLayoutConstraint.activate([
            clear.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 18),
            clear.topAnchor.constraint(equalTo: footer.topAnchor, constant: 10),
            clear.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -10),
            clear.widthAnchor.constraint(equalToConstant: 94),

            apply.leadingAnchor.constraint(equalTo: clear.trailingAnchor, constant: 10),
            apply.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -18),
            apply.topAnchor.constraint(equalTo: clear.topAnchor),
            apply.bottomAnchor.constraint(equalTo: clear.bottomAnchor)
        ])
    }

    private func refreshSelections() {
        let palette = ThemeManager.shared.palette
        for (key, button) in categoryChips {
            let selected = key == (selectedID ?? "popular")
            button.backgroundColor = selected
                ? palette.accent.withAlphaComponent(0.17)
                : palette.secondaryBackground
            button.layer.borderColor = (selected ? palette.accent : palette.separator).cgColor
            button.setTitleColor(
                selected ? palette.accent : palette.primaryText, for: .normal
            )
        }
        for (key, button) in exclusionChips {
            let selected = exclusions.contains(key)
            button.backgroundColor = selected
                ? palette.accent.withAlphaComponent(0.17)
                : palette.secondaryBackground
            button.layer.borderColor = (selected ? palette.accent : palette.separator).cgColor
            button.setTitleColor(
                selected ? palette.accent : palette.primaryText, for: .normal
            )
        }
        for (tag, button) in remoteTagChips {
            let excluded = remoteSelection.excludedTags.contains(tag)
            let included = remoteSelection.includedTags.contains(tag)
            let color = excluded
                ? UIColor(red: 0.83, green: 0.29, blue: 0.32, alpha: 1)
                : palette.accent
            let label = mangaDexCatalogue?.label(for: tag) ?? tag
            button.setTitle((excluded ? "− " : (included ? "+ " : "")) + label, for: .normal)
            button.backgroundColor = (excluded || included)
                ? color.withAlphaComponent(0.17) : palette.secondaryBackground
            button.layer.borderColor =
                ((excluded || included) ? color : palette.separator).cgColor
            button.setTitleColor(
                (excluded || included) ? color : palette.primaryText, for: .normal
            )
            button.accessibilityValue = excluded ? "Excluir" :
                (included ? "Incluir" : "Sem filtro")
        }
        func styleRemote(_ chips: [String: UIButton], selected: [String]) {
            for (value, button) in chips {
                let active = selected.contains(value)
                button.backgroundColor = active
                    ? palette.accent.withAlphaComponent(0.17) : palette.secondaryBackground
                button.layer.borderColor =
                    (active ? palette.accent : palette.separator).cgColor
                button.setTitleColor(
                    active ? palette.accent : palette.primaryText, for: .normal
                )
            }
        }
        styleRemote(remoteTypeChips, selected: remoteSelection.types)
        styleRemote(remoteStatusChips, selected: remoteSelection.statuses)
        styleRemote(remoteSortChips, selected: remoteSelection.sort.map { [$0] } ?? [])
        styleRemote(remoteOrderChips, selected: remoteSelection.order.map { [$0] } ?? [])
        styleRemote(ratingChips, selected: remoteSelection.contentRatings ?? MangaDexCatalogueFilters.defaultRatings.map(\.rawValue))
        unknownToggle.isOn = hideUnknown
        unknownToggle.isEnabled = !exclusions.isEmpty
    }

    @objc private func categoryTapped(_ button: UIButton) {
        guard let key = button.accessibilityIdentifier?
            .replacingOccurrences(of: "discover.category.", with: "") else { return }
        selectedID = key == "popular" ? nil : key
        didChooseSection = true
        refreshSelections()
    }

    @objc private func exclusionTapped(_ button: UIButton) {
        guard let key = button.accessibilityIdentifier?
            .replacingOccurrences(of: "discover.exclude.", with: "") else { return }
        if exclusions.contains(key) {
            exclusions.remove(key)
        } else {
            exclusions.insert(key)
        }
        refreshSelections()
    }

    @objc private func remoteTagTapped(_ button: UIButton) {
        guard let tag = button.accessibilityIdentifier?
            .replacingOccurrences(of: "discover.remote.tag.", with: ""),
            let options = remoteOptions,
            (isMangaDex ? mangaDexCatalogue?.label(for: tag) != nil : options.tags.contains(tag)) else { return }
        let selected = remoteSelection.includedTags.contains(tag) || remoteSelection.excludedTags.contains(tag)
        if isMangaDex && !selected &&
            remoteSelection.includedTags.count + remoteSelection.excludedTags.count >= MangaDexTagSelection.maximumCount {
            let alert = UIAlertController(title: "Limite de tags",
                                          message: "Remova uma das 12 tags para adicionar outra.", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            present(alert, animated: true)
            return
        }
        remoteSelection.excludedTags.removeAll { $0 == tag }
        if remoteSelection.includedTags.contains(tag) {
            remoteSelection.includedTags.removeAll { $0 == tag }
        } else if !options.allowsTagExclusions ||
                    button.accessibilityValue == "Excluir" {
            remoteSelection.includedTags.append(tag)
        } else {
            remoteSelection.excludedTags.append(tag)
        }
        refreshSelections()
    }

    @objc private func remoteTypeTapped(_ button: UIButton) {
        guard let value = button.accessibilityIdentifier?
            .replacingOccurrences(of: "discover.remote.type.", with: ""),
            remoteOptions?.types.contains(value) == true else { return }
        if remoteSelection.types.contains(value) {
            remoteSelection.types.removeAll { $0 == value }
        } else {
            if remoteOptions?.requiresSingleTypeStatus == true {
                remoteSelection.types.removeAll()
            }
            remoteSelection.types.append(value)
        }
        refreshSelections()
    }

    @objc private func remoteStatusTapped(_ button: UIButton) {
        guard let value = button.accessibilityIdentifier?
            .replacingOccurrences(of: "discover.remote.status.", with: ""),
            remoteOptions?.statuses.contains(value) == true else { return }
        if remoteSelection.statuses.contains(value) {
            remoteSelection.statuses.removeAll { $0 == value }
        } else {
            if remoteOptions?.requiresSingleTypeStatus == true {
                remoteSelection.statuses.removeAll()
            }
            remoteSelection.statuses.append(value)
        }
        refreshSelections()
    }

    @objc private func remoteSortTapped(_ button: UIButton) {
        guard let value = button.accessibilityIdentifier?
            .replacingOccurrences(of: "discover.remote.sort.", with: ""),
            remoteOptions?.sorts.contains(value) == true else { return }
        remoteSelection.sort = remoteSelection.sort == value ? nil : value
        refreshSelections()
    }

    @objc private func remoteOrderTapped(_ button: UIButton) {
        guard let value = button.accessibilityIdentifier?
            .replacingOccurrences(of: "discover.remote.order.", with: ""),
            ["Ascending", "Descending"].contains(value) else { return }
        remoteSelection.order = remoteSelection.order == value ? nil : value
        refreshSelections()
    }

    @objc private func contentRatingTapped(_ button: UIButton) {
        guard let value = button.accessibilityIdentifier?.replacingOccurrences(of: "discover.remote.rating.", with: ""),
              MangaDexCatalogueFilters.Rating(rawValue: value) != nil else { return }
        var ratings = remoteSelection.contentRatings ?? MangaDexCatalogueFilters.defaultRatings.map(\.rawValue)
        if ratings.contains(value) { ratings.removeAll { $0 == value } } else { ratings.append(value) }
        remoteSelection.contentRatings = ratings
        refreshSelections()
    }

    @objc private func unknownChanged() {
        hideUnknown = unknownToggle.isOn
    }

    @objc private func clearTapped() {
        selectedID = nil
        didChooseSection = true
        exclusions.removeAll()
        hideUnknown = false
        remoteSelection = SourceRemoteFilterSelection()
        refreshSelections()
        scroller.setContentOffset(.zero, animated: true)
    }

    private func updateIndexedTagsButton() {
        let count = remoteSelection.includedTags.count + remoteSelection.excludedTags.count
        let title = count == 0 ? "Buscar todas as tags" : "Buscar todas as tags · " + String(count) + " selecionadas"
        indexedTagsButton.setTitle(title, for: .normal)
    }

    @objc private func openIndexedTags() {
        guard let load = tagIndexLoader, let options = remoteOptions else { return }
        let picker = SourceTagIndexViewController(
            included: remoteSelection.includedTags,
            excluded: remoteSelection.excludedTags,
            allowsExclusions: options.allowsTagExclusions,
            hasTagNamespaces: hasTagNamespaces,
            loader: load
        ) { [weak self] included, excluded in
            guard let self = self else { return }
            self.remoteSelection.includedTags = included
            self.remoteSelection.excludedTags = excluded
            self.updateIndexedTagsButton()
        }
        let navigation = UINavigationController(rootViewController: picker)
        navigation.modalPresentationStyle = .fullScreen
        present(navigation, animated: true)
    }

    @objc private func closeTapped() {
        dismiss(animated: true)
    }

    @objc private func applyTapped() {
        let callback = onApply
        dismiss(animated: true) {
            callback?(
                self.selectedID, self.exclusions, self.hideUnknown,
                self.didChooseSection, self.remoteSelection
            )
        }
    }
}

final class MangaDetailsViewController: UITableViewController {
    private let sourceRecord: InstalledSourceRecord
    private let runtime: JavaScriptSourceRuntime
    private let summary: SourceMangaSummary
    private let resumeChapterID: String?
    private var attemptedResume = false

    private var manga: Manga?
    private var chapters: [Chapter] = []
    private var visibleChapters: [Chapter] = []
    private let readingOrganization = ReadingOrganizationStore.shared

    private var workIdentity: ReadingWorkIdentity {
        return ReadingWorkIdentity(sourceID: sourceRecord.manifest.id, mangaID: summary.id)
    }
    private var pendingRequests = 0
    private var libraryRepository: LibraryRepository?
    private var readingRepository: ReadingProgressRepository?
    private var downloadManager: ChapterDownloadManager?
    private var chapterStates: [String: ChapterReadingState] = [:]
    private var isInLibrary = false
    private var hasCachedOfflineManga = false
    private var hasCachedOfflineChapters = false
    private var receivedRemoteDetails = false
    private var receivedRemoteChapters = false
    private let batchButton = UIButton(type: .system)
    private var batchQueue: [Chapter] = []
    private var batchIndex = 0
    private var batchSucceeded = 0
    private var batchFailed = 0
    private var batchRunning = false

    init(
        sourceRecord: InstalledSourceRecord,
        runtime: JavaScriptSourceRuntime,
        summary: SourceMangaSummary,
        resumeChapterID: String? = nil
    ) {
        self.sourceRecord = sourceRecord
        self.runtime = runtime
        self.summary = summary
        self.resumeChapterID = resumeChapterID
        super.init(style: .grouped)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = summary.title
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 92
        tableView.register(
            MangaDetailsHeaderCell.self,
            forCellReuseIdentifier: MangaDetailsHeaderCell.reuseIdentifier
        )
        configureBatchHeader()
        applyTheme()

        let refreshButton = UIBarButtonItem(
            barButtonSystemItem: .refresh,
            target: self,
            action: #selector(refreshTapped)
        )
        let libraryButton = UIBarButtonItem(
            title: "Biblioteca",
            style: .plain,
            target: self,
            action: #selector(libraryTapped)
        )
        let moreButton = UIBarButtonItem(
            title: "Mais",
            style: .plain,
            target: self,
            action: #selector(moreTapped)
        )
        navigationItem.rightBarButtonItems = [
            refreshButton,
            libraryButton,
            moreButton
        ]

        do {
            libraryRepository = try LibraryRepository.defaultRepository()
            isInLibrary = try libraryRepository?.isInLibrary(
                sourceID: sourceRecord.manifest.id,
                sourceMangaID: summary.id
            ) ?? false
            updateLibraryButton()
        } catch {
            libraryRepository = nil
        }

        readingRepository = try? ReadingProgressRepository.defaultRepository()
        downloadManager = try? ChapterDownloadManager.defaultManager()

        loadCachedOfflineChapters()
        loadDetailsAndChapters()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reloadReadingStates()
    }

    @objc private func refreshTapped() {
        loadDetailsAndChapters()
    }


    @objc private func moreTapped() {
        let sheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        if !ChapterGroupPreference.availableGroups(in: chapters).isEmpty ||
            readingOrganization.group(for: workIdentity) != nil {
            sheet.addAction(UIAlertAction(title: "Grupo de tradução", style: .default) { [weak self] _ in
                self?.showChapterGroups()
            })
        }
        if let repository = libraryRepository {
            sheet.addAction(UIAlertAction(title: "Fontes vinculadas", style: .default) { [weak self] _ in
                self?.showLinkedWorks(repository: repository)
            })
        }
        if isInLibrary {
            sheet.addAction(UIAlertAction(title: "Migrar", style: .default) { [weak self] _ in
                self?.migrationTapped()
            })
        }
        sheet.addAction(UIAlertAction(title: "Cancelar", style: .cancel))
        sheet.popoverPresentationController?.barButtonItem = navigationItem.rightBarButtonItems?.last
        present(sheet, animated: true)
    }

    private func showChapterGroups() {
        let selection = readingOrganization.group(for: workIdentity)
        var groups = ChapterGroupPreference.availableGroups(in: chapters)
        if let selection = selection, !groups.contains(where: {
            ChapterGroupPreference.identity(for: $0) == ChapterGroupPreference.identity(for: selection.group)
        }) {
            groups.insert(selection.group, at: 0)
        }
        let picker = ChapterGroupPickerViewController(groups: groups, selection: selection) { [weak self] choice in
            guard let self = self else { return }
            self.readingOrganization.setGroup(choice, for: self.workIdentity)
            self.updateVisibleChapters()
            self.tableView.reloadData()
        }
        navigationController?.pushViewController(picker, animated: true)
    }

    private func showLinkedWorks(repository: LibraryRepository) {
        let work = LinkedReadingWork(
            identity: workIdentity, title: manga?.title ?? summary.title,
            cover: manga?.cover ?? summary.cover, url: manga?.url ?? summary.url
        )
        navigationController?.pushViewController(
            LinkedWorksViewController(work: work, library: repository), animated: true
        )
    }

    private func updateVisibleChapters() {
        let preference = readingOrganization.group(for: workIdentity)
        visibleChapters = preference?.visibleChapters(from: chapters) ?? chapters
    }

    private func migrationTapped() {
        guard isInLibrary,
              let manga = manga else {
            showMessage(
                title: "Migração",
                message: "Adicione esta obra à Biblioteca antes de migrar."
            )
            return
        }

        navigationController?.pushViewController(
            MigrationViewController(
                originalSource: sourceRecord,
                originalManga: manga,
                originalChapters: chapters
            ),
            animated: true
        )
    }

    @objc private func libraryTapped() {
        guard let manga = manga,
              let repository = libraryRepository else {
            showMessage(
                title: "Biblioteca",
                message: "Aguarde os detalhes do mangá terminarem de carregar."
            )
            return
        }

        do {
            if isInLibrary {
                try repository.remove(
                    sourceID: sourceRecord.manifest.id,
                    sourceMangaID: manga.id
                )
                isInLibrary = false
                showMessage(
                    title: "Biblioteca",
                    message: "Mangá removido da Biblioteca."
                )
            } else {
                try repository.add(
                    sourceID: sourceRecord.manifest.id,
                    manga: manga,
                    chapters: chapters
                )
                isInLibrary = true
                showMessage(
                    title: "Biblioteca",
                    message: "Mangá adicionado à Biblioteca."
                )
            }

            updateLibraryButton()
        } catch {
            showError(error)
        }
    }

    private func updateLibraryButton() {
        guard let items = navigationItem.rightBarButtonItems,
              items.count > 2 else {
            return
        }

        items[1].title = isInLibrary ? "Remover" : "Biblioteca"
    }

    // Use downloaded chapters already persisted in SQLite before refreshing
    // the source. A disconnected Library can still open the local pages.
    private func loadCachedOfflineChapters() {
        guard let repository = try? DownloadRepository.defaultRepository(),
              let snapshot = try? repository.completedOfflineSnapshot(
                  sourceID: sourceRecord.manifest.id,
                  sourceMangaID: summary.id
              ) else { return }

        manga = snapshot.manga
        chapters = snapshot.chapters
        updateVisibleChapters()
        hasCachedOfflineManga = true
        hasCachedOfflineChapters = true
        tableView.reloadData()
        reloadReadingStates()
    }

    private func reportSourceFailure(_ error: Error, hasOfflineFallback: Bool) {
        // Suppress only disconnected-network error when a local copy is
        // available. Other server failures and invalid data remain visible.
        if hasOfflineFallback,
           let sourceError = error as? SourceRuntimeError,
           case .remoteError(let reason) = sourceError,
           reason.contains("-1009") {
            return
        }
        showError(error)
    }

    private func loadDetailsAndChapters() {
        guard pendingRequests == 0 else { return }

        pendingRequests = 2
        receivedRemoteDetails = false
        receivedRemoteChapters = false
        navigationItem.prompt = "Carregando detalhes e capítulos…"
        navigationItem.rightBarButtonItems?.first?.isEnabled = false

        runtime.callDecoded(
            "details",
            arguments: [summary.id],
            as: Manga.self
        ) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }

                switch result {
                case .success(let manga):
                    self.receivedRemoteDetails = true
                    self.manga = manga
                    self.title = manga.title
                    self.tableView.reloadSections(
                        IndexSet(integer: 0),
                        with: .automatic
                    )

                case .failure(let error):
                    self.reportSourceFailure(error, hasOfflineFallback: self.hasCachedOfflineManga)
                }

                self.finishRequest()
            }
        }

        runtime.callDecoded(
            "chapters",
            arguments: [summary.id],
            as: [Chapter].self
        ) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }

                switch result {
                case .success(let chapters):
                    self.receivedRemoteChapters = true
                    self.chapters = chapters
                    self.updateVisibleChapters()
                    self.reloadReadingStates()
                    self.tableView.reloadSections(
                        IndexSet(integer: 1),
                        with: .automatic
                    )

                case .failure(let error):
                    self.reportSourceFailure(error, hasOfflineFallback: self.hasCachedOfflineChapters)
                }

                self.finishRequest()
            }
        }
    }

    private func finishRequest() {
        pendingRequests = max(0, pendingRequests - 1)

        if pendingRequests == 0 {
            navigationItem.prompt = nil
            navigationItem.rightBarButtonItems?.first?.isEnabled = true

            // A partial offline snapshot must never replace a complete
            // previously persisted Library chapter list.
            if receivedRemoteDetails && receivedRemoteChapters &&
               isInLibrary,
               let manga = manga,
               let repository = libraryRepository {
                do {
                    try repository.add(
                        sourceID: sourceRecord.manifest.id,
                        manga: manga,
                        chapters: chapters
                    )
                } catch {
                    // Details remain usable even if refreshing cached Library
                    // metadata fails; the explicit Library action still reports
                    // persistence errors to the user.
                }
            }
            resumeSavedChapterIfAvailable()
        }
    }

    // Only the history-initiated path attempts automatic navigation.
    // Cached offline chapter lists are acceptable if the source is offline.
    // Never fall back to an arbitrary chapter when the saved ID is absent.
    private func resumeSavedChapterIfAvailable() {
        guard !attemptedResume,
              let chapterID = resumeChapterID,
              manga != nil,
              let chapter = chapters.first(where: { $0.id == chapterID }) else {
            return
        }
        attemptedResume = true
        loadPages(for: chapter)
    }

    override func numberOfSections(in tableView: UITableView) -> Int {
        return 2
    }

    override func tableView(
        _ tableView: UITableView,
        titleForHeaderInSection section: Int
    ) -> String? {
        if section == 0 { return "Detalhes" }
        if sourceRecord.manifest.id == MangaDexPublicHTTPS.sourceID, receivedRemoteChapters {
            return "Capítulos • " + MangaDexChapterLanguage.current.title
        }
        return "Capítulos"
    }

    override func tableView(
        _ tableView: UITableView,
        titleForFooterInSection section: Int
    ) -> String? {
        if section == 1, visibleChapters.isEmpty, !chapters.isEmpty,
           let preference = readingOrganization.group(for: workIdentity) {
            return "Nenhum capítulo de \(preference.group). Para ver todos, abra Mais → Grupo de tradução."
        }
        guard section == 1, sourceRecord.manifest.id == MangaDexPublicHTTPS.sourceID,
              receivedRemoteChapters, chapters.isEmpty else { return nil }
        return "Nenhum capítulo em " + MangaDexChapterLanguage.current.title +
            ". Volte ao catálogo do MangaDex para trocar o idioma."
    }

    override func tableView(
        _ tableView: UITableView,
        numberOfRowsInSection section: Int
    ) -> Int {
        if section == 0 {
            return 1
        }

        return visibleChapters.count
    }

    override func tableView(
        _ tableView: UITableView,
        cellForRowAt indexPath: IndexPath
    ) -> UITableViewCell {
        if indexPath.section == 0 {
            guard let cell = tableView.dequeueReusableCell(
                withIdentifier: MangaDetailsHeaderCell.reuseIdentifier,
                for: indexPath
            ) as? MangaDetailsHeaderCell else {
                return UITableViewCell()
            }

            cell.configure(
                manga: manga,
                fallback: summary,
                allowedDomains: sourceRecord.manifest.domains,
                sourceID: sourceRecord.manifest.id,
                sourceName: sourceRecord.manifest.displayName
            )
            return cell
        }

        let identifier = "ChapterCell"
        let cell = tableView.dequeueReusableCell(withIdentifier: identifier)
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: identifier)
        ThemeManager.shared.style(cell: cell)

        let chapter = visibleChapters[indexPath.row]
        cell.textLabel?.text = chapter.name

        var detailParts: [String] = []

        if let number = chapter.number {
            detailParts.append("Cap. \(format(number))")
        }

        if let volume = chapter.volume {
            detailParts.append("Vol. \(format(volume))")
        }

        if let date = chapter.date, !date.isEmpty {
            detailParts.append(date)
        }

        if let scanlator = chapter.scanlator, !scanlator.isEmpty {
            detailParts.append(scanlator)
        }

        if let state = chapterStates[chapter.id] {
            if state.isRead {
                detailParts.append("Lido")
            } else if state.lastPageRead > 0 {
                detailParts.append("Página \(state.lastPageRead + 1)")
            }

            if state.downloaded {
                detailParts.append("Offline")
            }

            cell.accessoryType = state.isRead ? .checkmark : .disclosureIndicator
        } else {
            cell.accessoryType = .disclosureIndicator
        }

        cell.detailTextLabel?.text = detailParts.joined(separator: " • ")
        return cell
    }

    override func tableView(
        _ tableView: UITableView,
        didSelectRowAt indexPath: IndexPath
    ) {
        tableView.deselectRow(at: indexPath, animated: true)

        guard indexPath.section == 1 else { return }
        loadPages(for: visibleChapters[indexPath.row])
    }

    private func loadPages(for chapter: Chapter) {
        guard let manga = manga else {
            showMessage(
                title: "Leitor",
                message: "Aguarde os detalhes do mangá terminarem de carregar."
            )
            return
        }

        if let manager = downloadManager,
           let localPages = try? manager.localPages(
                sourceID: sourceRecord.manifest.id,
                mangaID: manga.id,
                chapterID: chapter.id
           ),
           !localPages.isEmpty {
            openReader(
                manga: manga,
                chapter: chapter,
                pages: localPages
            )
            return
        }

        navigationItem.prompt = "Resolvendo páginas…"

        runtime.callDecoded(
            "pages",
            arguments: [chapter.id],
            as: [Page].self
        ) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.navigationItem.prompt = nil

                switch result {
                case .success(let pages):
                    guard !pages.isEmpty else {
                        self.showError(ReaderError.noPages)
                        return
                    }

                    self.openReader(
                        manga: manga,
                        chapter: chapter,
                        pages: pages
                    )

                case .failure(let error):
                    self.showError(error)
                }
            }
        }
    }

    private func openReader(
        manga: Manga,
        chapter: Chapter,
        pages: [Page]
    ) {
        let reader = ReaderViewController(
            sourceID: sourceRecord.manifest.id,
            manga: manga,
            chapter: chapter,
            pages: pages,
            manifest: sourceRecord.manifest,
            chapters: chapters,
            resolvePages: { [weak self] target, completion in
                guard let self = self else {
                    completion(.failure(ReaderError.noPages))
                    return
                }
                if let manager = self.downloadManager,
                   let local = try? manager.localPages(
                        sourceID: self.sourceRecord.manifest.id,
                        mangaID: manga.id,
                        chapterID: target.id
                   ),
                   !local.isEmpty {
                    completion(.success(local))
                    return
                }
                self.runtime.callDecoded(
                    "pages",
                    arguments: [target.id],
                    as: [Page].self,
                    completion: completion
                )
            }
        )

        reader.hidesBottomBarWhenPushed = true

        navigationController?.pushViewController(
            reader,
            animated: true
        )
    }

    private func reloadReadingStates() {
        guard let repository = readingRepository else { return }

        do {
            chapterStates = try repository.chapterStates(
                sourceID: sourceRecord.manifest.id,
                sourceMangaID: summary.id
            )
            if isViewLoaded {
                tableView.reloadData()
            }
        } catch {
            chapterStates = [:]
        }
    }

    private func configureBatchHeader() {
        let header = UIView(frame: CGRect(
            x: 0, y: 0, width: max(1, tableView.bounds.width), height: 56
        ))
        header.autoresizingMask = [.flexibleWidth]
        header.backgroundColor = ThemeManager.shared.palette.background
        batchButton.frame = header.bounds.insetBy(dx: 12, dy: 6)
        batchButton.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        batchButton.backgroundColor = ThemeManager.shared.palette.secondaryBackground
        batchButton.layer.cornerRadius = 11
        batchButton.setTitleColor(ThemeManager.shared.palette.accent, for: .normal)
        batchButton.titleLabel?.font = UIFont.systemFont(ofSize: 14, weight: .semibold)
        batchButton.setTitle("Selecionar capítulos para download (até 5)", for: .normal)
        batchButton.accessibilityLabel = "Selecionar vários capítulos para download"
        batchButton.addTarget(
            self, action: #selector(selectBatchChapters), for: .touchUpInside
        )
        header.addSubview(batchButton)
        tableView.tableHeaderView = header
    }

    @objc private func selectBatchChapters() {
        guard !batchRunning else {
            showMessage(
                title: "Lote em andamento",
                message: "Conclua o lote atual antes de iniciar outro."
            )
            return
        }
        guard !chapters.isEmpty, manga != nil, downloadManager != nil else {
            showMessage(
                title: "Capítulos indisponíveis",
                message: "Abra uma obra com capítulos carregados antes de iniciar um lote."
            )
            return
        }
        let offlineIDs = Set(
            chapters.filter { chapterStates[$0.id]?.downloaded == true }.map { $0.id }
        )
        let picker = ChapterBatchPickerViewController(
            chapters: chapters, offlineIDs: offlineIDs
        ) { [weak self] selected in
            self?.startDownloadBatch(selected)
        }
        navigationController?.pushViewController(picker, animated: true)
    }

    private func startDownloadBatch(_ selected: [Chapter]) {
        guard !batchRunning, !selected.isEmpty, selected.count <= 5,
              manga != nil, downloadManager != nil else { return }
        batchQueue = selected
        batchIndex = 0
        batchSucceeded = 0
        batchFailed = 0
        batchRunning = true
        batchButton.isEnabled = false
        prepareNextBatchChapter()
    }

    private func finishDownloadBatch(reason: String? = nil) {
        let count = batchQueue.count
        batchQueue = []
        batchRunning = false
        batchButton.isEnabled = true
        navigationItem.prompt = nil
        reloadReadingStates()
        showMessage(
            title: reason == nil ? "Lote concluído" : "Lote interrompido",
            message: "\(batchSucceeded) de \(count) capítulos concluídos, " +
                "\(batchFailed) com falha." +
                (reason.map { "\n" + $0 } ?? "")
        )
    }

    private func prepareNextBatchChapter() {
        guard batchRunning, let manga = manga,
              let manager = downloadManager else { return }
        guard batchIndex < batchQueue.count else {
            finishDownloadBatch()
            return
        }
        let chapter = batchQueue[batchIndex]
        batchIndex += 1
        let currentIndex = batchIndex
        let total = batchQueue.count
        navigationItem.prompt = "Lote \(currentIndex)/\(total): preparando…"
        // One pages() source call at a time, followed by one download job.
        // This protects older iPads and avoids a burst of requests to sites.
        runtime.callDecoded(
            "pages", arguments: [chapter.id], as: [Page].self
        ) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self, self.batchRunning else { return }
                switch result {
                case .failure(let error):
                    self.batchFailed += 1
                    if error.localizedDescription.contains("429") {
                        self.finishDownloadBatch(
                            reason: "A fonte limitou as solicitações (HTTP 429). " +
                                "Não foram feitas novas tentativas."
                        )
                    } else {
                        self.prepareNextBatchChapter()
                    }
                case .success(let pages):
                    guard !pages.isEmpty else {
                        self.batchFailed += 1
                        self.prepareNextBatchChapter()
                        return
                    }
                    manager.download(
                        sourceID: self.sourceRecord.manifest.id,
                        manga: manga,
                        chapter: chapter,
                        pages: pages,
                        manifest: self.sourceRecord.manifest,
                        progress: { [weak self] value in
                            DispatchQueue.main.async {
                                guard let self = self, self.batchRunning else { return }
                                self.navigationItem.prompt = String(
                                    format: "Lote %d/%d • %.0f%%",
                                    currentIndex, total, value * 100
                                )
                            }
                        },
                        completion: { [weak self] outcome in
                            DispatchQueue.main.async {
                                guard let self = self, self.batchRunning else { return }
                                switch outcome {
                                case .success:
                                    self.batchSucceeded += 1
                                    self.prepareNextBatchChapter()
                                case .failure(let error):
                                    self.batchFailed += 1
                                    if error.localizedDescription.contains("429") {
                                        self.finishDownloadBatch(
                                            reason: "A fonte limitou os downloads (HTTP 429)."
                                        )
                                    } else {
                                        self.prepareNextBatchChapter()
                                    }
                                }
                            }
                        }
                    )
                }
            }
        }
    }

    private func downloadChapter(_ chapter: Chapter) {
        guard let manga = manga,
              let manager = downloadManager else {
            showMessage(
                title: "Download",
                message: "O gerenciador de downloads ainda não está disponível."
            )
            return
        }

        navigationItem.prompt = "Preparando download…"

        runtime.callDecoded(
            "pages",
            arguments: [chapter.id],
            as: [Page].self
        ) { [weak self] result in
            guard let self = self else { return }

            switch result {
            case .success(let pages):
                guard !pages.isEmpty else {
                    DispatchQueue.main.async {
                        self.navigationItem.prompt = nil
                        self.showError(ReaderError.noPages)
                    }
                    return
                }

                manager.download(
                    sourceID: self.sourceRecord.manifest.id,
                    manga: manga,
                    chapter: chapter,
                    pages: pages,
                    manifest: self.sourceRecord.manifest,
                    progress: { [weak self] value in
                        self?.navigationItem.prompt = String(
                            format: "Baixando… %.0f%%",
                            value * 100
                        )
                    },
                    completion: { [weak self] downloadResult in
                        DispatchQueue.main.async {
                            guard let self = self else { return }
                            self.navigationItem.prompt = nil

                            switch downloadResult {
                            case .success:
                                self.reloadReadingStates()
                                self.showMessage(
                                    title: "Download concluído",
                                    message: "\(chapter.name) está disponível offline."
                                )

                            case .failure(let error):
                                self.showError(error)
                            }
                        }
                    }
                )

            case .failure(let error):
                DispatchQueue.main.async {
                    self.navigationItem.prompt = nil
                    self.showError(error)
                }
            }
        }
    }

    private func removeDownload(_ chapter: Chapter) {
        guard let manga = manga,
              let manager = downloadManager else {
            return
        }

        do {
            try manager.remove(
                sourceID: sourceRecord.manifest.id,
                mangaID: manga.id,
                chapterID: chapter.id
            )
            reloadReadingStates()
            showMessage(
                title: "Download removido",
                message: "\(chapter.name) foi removido do armazenamento offline."
            )
        } catch {
            showError(error)
        }
    }

    override func tableView(
        _ tableView: UITableView,
        editActionsForRowAt indexPath: IndexPath
    ) -> [UITableViewRowAction]? {
        guard indexPath.section == 1,
              let manga = manga else {
            return nil
        }

        let chapter = visibleChapters[indexPath.row]
        let state = chapterStates[chapter.id]
        let read = state?.isRead ?? false

        let readAction = UITableViewRowAction(
            style: .normal,
            title: read ? "Não lido" : "Lido"
        ) { [weak self] _, _ in
            guard let self = self,
                  let repository = self.readingRepository else {
                return
            }

            do {
                try repository.markRead(
                    sourceID: self.sourceRecord.manifest.id,
                    manga: manga,
                    chapter: chapter,
                    isRead: !read
                )
                self.reloadReadingStates()
            } catch {
                self.showError(error)
            }
        }

        let downloaded = state?.downloaded ?? false
        let downloadAction = UITableViewRowAction(
            style: downloaded ? .destructive : .normal,
            title: downloaded ? "Remover offline" : "Download"
        ) { [weak self] _, _ in
            if downloaded {
                self?.removeDownload(chapter)
            } else {
                self?.downloadChapter(chapter)
            }
        }

        return [downloadAction, readAction]
    }

    private func format(_ number: Double) -> String {
        if floor(number) == number {
            return String(Int(number))
        }
        return String(number)
    }

    private func showError(_ error: Error) {
        showMessage(title: "Erro da source", message: error.localizedDescription)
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



// A deliberately bounded, user-selected chapter list. There is no implicit
// "download all" action, no background scraping, and no additional requests
// before tapping Enfileirar. Cap limit protects iOS12 memory and source limits.
private final class ChapterBatchPickerViewController: UITableViewController {
    private let chapters: [Chapter]
    private let offlineIDs: Set<String>
    private let onConfirm: ([Chapter]) -> Void
    private var selectedIDs: Set<String> = []

    init(
        chapters: [Chapter],
        offlineIDs: Set<String>,
        onConfirm: @escaping ([Chapter]) -> Void
    ) {
        self.chapters = chapters
        self.offlineIDs = offlineIDs
        self.onConfirm = onConfirm
        super.init(style: .plain)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Baixar capítulos"
        tableView.tableFooterView = UIView()
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "Enfileirar 0/5", style: .done,
            target: self, action: #selector(confirmTapped)
        )
        navigationItem.rightBarButtonItem?.isEnabled = false
        ThemeManager.shared.style(tableView: tableView)
    }

    override func tableView(
        _ tableView: UITableView, numberOfRowsInSection section: Int
    ) -> Int { return chapters.count }

    override func tableView(
        _ tableView: UITableView, cellForRowAt indexPath: IndexPath
    ) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "ChapterBatch")
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: "ChapterBatch")
        ThemeManager.shared.style(cell: cell)
        let chapter = chapters[indexPath.row]
        cell.textLabel?.text = chapter.name
        if offlineIDs.contains(chapter.id) {
            cell.detailTextLabel?.text = "Já disponível offline"
            cell.selectionStyle = .none
            cell.accessoryType = .checkmark
        } else {
            cell.detailTextLabel?.text = nil
            cell.selectionStyle = .default
            cell.accessoryType = selectedIDs.contains(chapter.id)
                ? .checkmark : .none
        }
        return cell
    }

    override func tableView(
        _ tableView: UITableView, didSelectRowAt indexPath: IndexPath
    ) {
        tableView.deselectRow(at: indexPath, animated: true)
        let id = chapters[indexPath.row].id
        guard !offlineIDs.contains(id) else { return }
        if selectedIDs.contains(id) {
            selectedIDs.remove(id)
        } else if selectedIDs.count < 5 {
            selectedIDs.insert(id)
        } else {
            let alert = UIAlertController(
                title: "Limite de 5 capítulos",
                message: "Inicie o lote selecionado antes de escolher mais.",
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "OK", style: .cancel))
            present(alert, animated: true)
        }
        navigationItem.rightBarButtonItem?.title =
            "Enfileirar \(selectedIDs.count)/5"
        navigationItem.rightBarButtonItem?.isEnabled = !selectedIDs.isEmpty
        tableView.reloadRows(at: [indexPath], with: .none)
    }

    @objc private func confirmTapped() {
        let selected = chapters.filter { selectedIDs.contains($0.id) }
        guard !selected.isEmpty, selected.count <= 5 else { return }
        navigationController?.popViewController(animated: true)
        onConfirm(selected)
    }
}

extension SourceBrowserViewController: ThemeApplicable {
    func applyTheme() {
        ThemeManager.shared.style(tableView: tableView)
        ThemeManager.shared.style(searchBar: sourceSearchController.searchBar)
        refreshControl?.tintColor = ThemeManager.shared.palette.secondaryText
        browseHeaderHint.textColor = ThemeManager.shared.palette.secondaryText
        browseHeaderButton.setTitleColor(ThemeManager.shared.palette.accent, for: .normal)
        tableView.reloadData()
        updateEmptyState()
    }
}

extension MangaDetailsViewController: ThemeApplicable {
    func applyTheme() {
        batchButton.backgroundColor = ThemeManager.shared.palette.secondaryBackground
        batchButton.setTitleColor(ThemeManager.shared.palette.accent, for: .normal)
        tableView.tableHeaderView?.backgroundColor = ThemeManager.shared.palette.background
        ThemeManager.shared.style(tableView: tableView)
        tableView.visibleCells.compactMap { $0 as? MangaDetailsHeaderCell }.forEach {
            $0.applyPalette()
        }
        tableView.reloadData()
    }
}
