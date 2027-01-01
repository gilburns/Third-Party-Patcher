//
//  CatalogView.swift
//  Available Software
//
//  Created by Gil Burns on 4/24/26.
//

import AppKit
import SwiftUI

// MARK: - Image cache

private final class ImageCache {
    static let shared = ImageCache()
    private let cache = NSCache<NSString, NSImage>()

    func image(for url: URL) -> NSImage? {
        cache.object(forKey: url.absoluteString as NSString)
    }

    func store(_ image: NSImage, for url: URL) {
        cache.setObject(image, forKey: url.absoluteString as NSString)
    }
}

private struct CachedAsyncImage<Content: View, Placeholder: View>: View {
    let url: URL?
    let content: (Image) -> Content
    let placeholder: () -> Placeholder

    @State private var nsImage: NSImage?

    init(url: URL?,
         @ViewBuilder content: @escaping (Image) -> Content,
         @ViewBuilder placeholder: @escaping () -> Placeholder) {
        self.url = url
        self.content = content
        self.placeholder = placeholder
        if let url, let cached = ImageCache.shared.image(for: url) {
            _nsImage = State(initialValue: cached)
        }
    }

    var body: some View {
        Group {
            if let nsImage {
                content(Image(nsImage: nsImage))
            } else {
                placeholder()
            }
        }
        // Runs again whenever `url` changes — the Activity pane's row keeps its identity
        // while the item under way changes — so the image must follow the new URL
        // rather than keep whatever was loaded first.
        .task(id: url) {
            guard let url else { nsImage = nil; return }
            if let cached = ImageCache.shared.image(for: url) {
                nsImage = cached
                return
            }
            nsImage = nil
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  let img = NSImage(data: data) else { return }
            ImageCache.shared.store(img, for: url)
            // A newer URL replaced this one while it loaded.
            guard !Task.isCancelled else { return }
            nsImage = img
        }
    }
}

private struct ColoredSymbol: NSViewRepresentable {
    let systemName: String
    let color:      Color

    func makeNSView(context: Context) -> NSImageView {
        let iv = NSImageView()
        iv.image            = NSImage(systemSymbolName: systemName, accessibilityDescription: nil)
        iv.contentTintColor = NSColor(color)
        iv.imageScaling     = .scaleProportionallyUpOrDown
        return iv
    }

    func updateNSView(_ nsView: NSImageView, context: Context) {
        nsView.contentTintColor = NSColor(color)
    }
}

private struct ToolbarTitleLabel: NSViewRepresentable {
    let text:       String
    let color:      Color
    let background: Color

    func makeNSView(context: Context) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font             = .boldSystemFont(ofSize: 24)
        label.textColor        = NSColor(color)
        label.drawsBackground  = true
        label.backgroundColor  = NSColor(background)
        label.isBordered       = false
        label.alignment        = .left
        label.lineBreakMode    = .byTruncatingTail
        label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        // Let the title give up width before the Run Now… button does, so a long
        // (or translated) title truncates instead of squeezing the button's text away.
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        nsView.stringValue = text
        nsView.textColor   = NSColor(color)
    }

    /// Ask for the full title width, and accept less only when the toolbar truly has
    /// no more room. Without this, the low compression resistance made SwiftUI treat
    /// the label as freely shrinkable, so it split the free space with the Spacer and
    /// truncated even with room to spare.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextField, context: Context) -> CGSize? {
        let ideal = nsView.intrinsicContentSize
        let width = min(ideal.width, proposal.width ?? ideal.width)
        return CGSize(width: width, height: ideal.height)
    }
}

private func genericAppIcon() -> NSImage {
//    Bundle(path: "/System/Library/CoreServices/CoreTypes.bundle")?
//        .image(forResource: "GenericApplicationIcon")
//    ??
    NSImage(contentsOfFile:
        "/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/GenericApplicationIcon.icns")
    ?? NSImage(named: NSImage.applicationIconName)
    ?? NSImage()
}

struct CatalogView: View {
    @EnvironmentObject var vm: AvailableSoftwareViewModel
    @StateObject private var catalog = CatalogViewModel()
    @State private var showingHelp    = false
    @State private var searchText     = ""
    @State private var sortOrder      = SortOrder.arrayOrder
    @State private var filterMode     = FilterMode.all
    @State private var selectedItem: CatalogViewModel.CatalogItem? = nil
    @State private var selectedStagedPatch: AvailableSoftwareViewModel.StagedPatch? = nil
    @State private var selectedManagedApp: AvailableSoftwareViewModel.ManagedApp? = nil
    @State private var selectedHistoryLabel: String? = nil
    @State private var columnVisibility      = NavigationSplitViewVisibility.all
    @State private var categoriesExpanded    = false
    /// A tpp:// link that needs the catalog, held until the catalog finishes loading.
    @State private var pendingLink: DeepLink? = nil
    /// Set once a link has chosen the pane, so the empty-catalog fallback leaves it alone.
    @State private var openedFromLink = false

    enum SortOrder  { case arrayOrder, alphabetical }
    enum FilterMode: Hashable {
        case all, installed, notInstalled, category(String)
        case pendingUpdates, pendingDownloads, managedSoftware, updateHistory, about
        case activity, logs
    }

    private var filteredItems: [CatalogViewModel.CatalogItem] {
        var result = catalog.items

        switch filterMode {
        case .all:               break
        case .installed:         result = result.filter { $0.installedVersion != nil }
        case .notInstalled:      result = result.filter { $0.installedVersion == nil }
        case .category(let cat): result = result.filter { $0.category == cat }
        default:                 result = []   // My Software modes use their own data sources
        }

        if !searchText.isEmpty {
            let q = searchText.lowercased()
            result = result.filter { item in
                item.displayName.lowercased().contains(q)
                || item.id.lowercased().contains(q)
                || item.publisher?.lowercased().contains(q) == true
                || item.description?.lowercased().contains(q) == true
                || item.keywords.contains { $0.lowercased().contains(q) }
                || item.category?.lowercased().contains(q) == true
            }
        }

        if sortOrder == .alphabetical {
            result.sort {
                $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
            }
        }

        return result
    }

    private var installedCount:        Int { catalog.items.filter { $0.installedVersion != nil }.count }
    private var notInstalledCount:     Int { catalog.items.filter { $0.installedVersion == nil }.count }
    private var pendingDownloadsCount: Int {
        let stagedIDs = Set(vm.stagedPatches.map { $0.id })
        return vm.managedApps.filter { $0.updateStatus == "updateRequired" && !stagedIDs.contains($0.id) && !$0.isStageSkipped }.count
    }

    private var sortedCategories: [(name: String, count: Int)] {
        var counts: [String: Int] = [:]
        for item in catalog.items {
            if let cat = item.category { counts[cat, default: 0] += 1 }
        }
        return counts.map { (name: $0.key, count: $0.value) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var isInCatalogMode: Bool {
        switch filterMode {
        case .all, .installed, .notInstalled, .category: return true
        default: return false
        }
    }

    private var hasDetectedUpdates: Bool { !vm.pendingDownloadApps.isEmpty }

    private var runNowMenu: some View {
        Menu {
            Button("Apply pending updates") {
                vm.triggerApply()
            }
            .disabled(vm.stagedPatches.isEmpty || vm.installsBlockedByDisk)
            .help(vm.stagedPatches.isEmpty
                  ? Text("No staged updates — run Download first")
                  : vm.installsBlockedByDisk
                    ? Text("Not enough storage to install updates — free up space first",
                                   comment: "Tooltip on a disabled Apply item or button while the Mac is too low on storage to install updates.")
                    : Text("Apply any staged pending updates"))

            if vm.preferences.showMenuDownloadAction
                || vm.preferences.showMenuCheckAction
                || vm.preferences.showMenuScanAction {
                Divider()
            }
            if vm.preferences.showMenuDownloadAction {
                Button("Download new Updates") {
                    vm.triggerStage()
                }
                .disabled(!hasDetectedUpdates || vm.downloadsBlockedByDisk)
                .help(!hasDetectedUpdates
                      ? Text("No new updates detected — run Check or Scan first")
                      : vm.downloadsBlockedByDisk
                        ? Text("Not enough storage to download updates — free up space first",
                               comment: "Tooltip on the disabled Download new Updates item in the Run Now menu while the Mac is too low on storage to download.")
                        : Text("Download and verify any available updates"))
            }
            if vm.preferences.showMenuCheckAction {
                Button("Check for Updates") {
                    vm.triggerCheck()
                }
                .disabled(!vm.hasDiscoveredApps)
                .help(vm.hasDiscoveredApps
                      ? "Check for any available updates for previously discovered apps"
                      : "No apps discovered yet — run Full Discovery Scan first")
            }
            if vm.preferences.showMenuScanAction {
                Button("Full Discovery Scan") {
                    vm.triggerScan()
                }
                .help("Runs a full discovery scan for installed applications. This can take a while.")
            }
        } label: {
//            Image(systemName: "play.circle")
            Text("Run Now…")
                .foregroundColor(vm.preferences.brandFontColor)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(vm.preferences.brandFontColor, lineWidth: 1.5)
        )
        .help("Available Run Actions…")
        .padding(.horizontal, 6)
    }

    // MARK: - Header toolbar

    /// Title, help and Run Now share the title bar row of the detail column, so the
    /// header is a single band instead of an empty title bar above a second bar.
    /// Real toolbar items keep clicks and window dragging native, and `.navigation`
    /// placement moves the title clear of the sidebar toggle when the sidebar collapses.
    @ToolbarContentBuilder
    private func headerToolbar(bgColor: Color, fontColor: Color) -> some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            HStack(spacing: 8) {
                ToolbarTitleLabel(text: String(localized: "Available Software",
                                               comment: "Window title. Name of the app listing optional software the user can install."),
                                  color: fontColor, background: bgColor)

                if vm.preferences.showHelpButton {
                    Button { showingHelp.toggle() } label: {
                        ColoredSymbol(systemName: "questionmark.circle", color: fontColor)
                            .frame(width: 16, height: 16)
                    }
                    .buttonStyle(.plain)
                    .help("Help Info…")
                    .popover(isPresented: $showingHelp, arrowEdge: .bottom) {
                        SupportInfoView(preferences: vm.preferences)
                    }
                }
            }
            .padding(.leading, 6)
        }
        .hidingSharedBackground()

        // macOS 26 packs toolbar items together; a flexible spacer pushes Run Now to
        // the trailing edge. Earlier systems already place .primaryAction trailing.
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.flexible)
        }

        ToolbarItem(placement: .primaryAction) {
            runNowMenu
                .fixedSize()
        }
        .hidingSharedBackground()
    }

    // MARK: - Body

    var body: some View {
        let bgColor   = vm.preferences.brandBackgroundColor
        let fontColor = vm.preferences.brandFontColor

        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebarContent
                .navigationSplitViewColumnWidth(min: 230, ideal: 270, max: 270)
        } detail: {
            GeometryReader { geo in
                let barHeight = geo.safeAreaInsets.top
                VStack(spacing: 0) {
                    Divider()
                    // Above every pane and details page, so it stays in view while the
                    // user moves around.
                    if let pause = vm.diskPause {
                        DiskSpaceBanner(pause: pause, heldApps: vm.diskPauseAppNames(pause.heldLabels))
                        Divider()
                    }
                    if catalog.items.isEmpty && isInCatalogMode {
                        if catalog.isLoading { loadingState } else { emptyState }
                    } else {
                        mainContent
                    }
                }
                // Brand band: painted into the title bar region of the detail column
                // only (the top safe-area inset), so the sidebar keeps its own
                // material all the way to the top of the window.
                .background(alignment: .top) {
                    bgColor
                        .frame(height: barHeight)
                        .offset(y: -barHeight)
                }
            }
            .toolbar { headerToolbar(bgColor: bgColor, fontColor: fontColor) }
        }
        .navigationTitle(Text(verbatim: ""))
        .removingToolbarTitleOnModernOS()
        // Transparent window toolbar: the band above shows through in the detail
        // column, the sidebar material shows through above the sidebar.
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .frame(minWidth: 850, minHeight: 680)
        .task {
            await catalog.loadItems(preferences: vm.preferences).value
            if catalog.items.isEmpty && !openedFromLink {
                filterMode = .managedSoftware
            }
        }
        .onChange(of: catalog.isLoading) { _, loading in
            if !loading, let link = pendingLink {
                pendingLink = nil
                open(link)
            }
        }
        // ShowLogViewer turned off while the Logs pane was open.
        .onChange(of: vm.preferences.showLogViewer) { _, shown in
            if !shown && filterMode == .logs { filterMode = .activity }
        }
        .onReceive(NotificationCenter.default.publisher(for: .reloadAvailableSoftware)) { _ in
            catalog.loadItems(preferences: vm.preferences)
        }
        .onOpenURL { url in
            guard let link = DeepLink(url: url) else {
                NSLog("Available Software: ignoring unrecognized link %@", url.absoluteString)
                return
            }
            open(link)
        }
        // Route links to this window rather than letting the WindowGroup open a new one.
        .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        .onChange(of: vm.activeLabel) { oldLabel, newLabel in
            // Queued installs run back to back, so the label can change without
            // passing through nil.
            if oldLabel != nil && oldLabel != newLabel {
                Task {
                    await catalog.loadItems(preferences: vm.preferences).value
                    if let selected = selectedItem,
                       let refreshed = catalog.items.first(where: { $0.id == selected.id }) {
                        selectedItem = refreshed
                    }
                }
            }
        }
    }


    // MARK: - Links

    /// Shows the pane or item a tpp:// link names. A label that is not found falls back
    /// to the pane's list. Links never start an install or change any state.
    private func open(_ link: DeepLink) {
        openedFromLink = true

        let needsCatalog: Bool = switch link {
        case .all, .installed, .notInstalled, .category, .app: true
        default: false
        }
        if needsCatalog && catalog.isLoading {
            pendingLink = link
            return
        }

        // Pick up anything that changed on disk since the window last refreshed.
        vm.loadMySoftwareData()

        selectedItem = nil
        selectedStagedPatch = nil
        selectedManagedApp = nil
        selectedHistoryLabel = nil
        if needsCatalog { searchText = "" }

        switch link {
        case .all:
            filterMode = .all
        case .installed:
            filterMode = .installed
        case .notInstalled:
            filterMode = .notInstalled
        case .category(let name):
            if let match = sortedCategories.first(where: {
                $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
            }) {
                filterMode = .category(match.name)
                categoriesExpanded = true
            } else {
                filterMode = .all
            }
        case .app(let label):
            filterMode = .all
            selectedItem = catalog.items.first { $0.id == label }
        case .details(let label):
            filterMode = .managedSoftware
            selectedManagedApp = label.flatMap { l in vm.managedApps.first { $0.id == l } }
        case .pendingUpdates(let label):
            filterMode = .pendingUpdates
            selectedStagedPatch = label.flatMap { l in vm.stagedPatches.first { $0.id == l } }
        case .pendingDownloads(let label):
            filterMode = .pendingDownloads
            let stagedIDs = Set(vm.stagedPatches.map { $0.id })
            selectedManagedApp = label.flatMap { l in
                vm.managedApps.first {
                    $0.id == l && $0.updateStatus == "updateRequired"
                        && !stagedIDs.contains($0.id) && !$0.isStageSkipped
                }
            }
        case .history(let label):
            filterMode = .updateHistory
            selectedHistoryLabel = label.flatMap { l in
                vm.updateHistory.contains { $0.label == l } ? l : nil
            }
        case .activity:
            filterMode = .activity
        case .logs:
            filterMode = vm.preferences.showLogViewer ? .logs : .activity
        case .about:
            filterMode = .about
        }
    }

    // MARK: - Sidebar

    private var sidebarContent: some View {
        VStack(spacing: 0) {
            VStack(alignment: .center, spacing: 8) {
                // The sidebar now runs up under the title bar, so the safe area already
                // clears the window buttons; only a small gap is needed above the logo.
                CatalogHeaderIcon(preferences: vm.preferences, size: 80)
                    .padding(.top, 6)

                if !vm.preferences.companyName.isEmpty {
                    Text(vm.preferences.companyName)
                        .font(.title3)
                        .fontWeight(.semibold)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 8)
                }

                Text(vm.preferences.appTitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
            }

            Divider()
                .padding(.bottom, 8)

            // Using explicit Button rows instead of List(selection:) so that
            // tapping the already-selected item still fires an action and can
            // dismiss the detail view, returning to the grid.
            List {
                Section("Available Software") {
                    sidebarRow(.all,          label: Text("All Applications"), icon: "square.grid.2x2.fill",       badge: catalog.items.count)
                    sidebarRow(.installed,    label: Text("Installed"),        icon: "arrow.down.app.fill",  badge: installedCount)
                    sidebarRow(.notInstalled, label: Text("Not Installed"),    icon: "arrow.down.app.dashed",      badge: notInstalledCount)
                }

                if !sortedCategories.isEmpty {
                    Section(header:
                        Button {
                            withAnimation(.easeInOut(duration: 0.3)) { categoriesExpanded.toggle() }
                        } label: {
                            HStack(spacing: 4) {
                                Text("Categories")
                                    .lineLimit(1)
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .rotationEffect(.degrees(categoriesExpanded ? 90 : 0))
                                Spacer(minLength: 4)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    ) {
                        if categoriesExpanded {
                            ForEach(sortedCategories, id: \.name) { cat in
                                // Category names come from the catalog metadata, not the app.
                                sidebarRow(.category(cat.name), label: Text(verbatim: cat.name), icon: "tag.fill", badge: cat.count)
                            }
                        }
                    }
                }

                Section {
                    sidebarRow(.managedSoftware,  label: Text("Software Details"),  icon: "desktopcomputer",         badge: vm.managedApps.count)
                    sidebarRow(.pendingUpdates,   label: Text("Pending Updates"),   icon: "arrow.down.circle.fill",  badge: vm.stagedPatches.count)
                    sidebarRow(.pendingDownloads, label: Text("Pending Downloads"), icon: "arrow.down.circle",       badge: pendingDownloadsCount)
                    sidebarRow(.updateHistory,    label: Text("Software History"),  icon: "clock.arrow.circlepath",  badge: 0)
                    sidebarRow(.about,            label: Text("About"),             icon: "info.circle.fill",        badge: 0)
                } header: {
                    dividedHeader(Text("Managed Software"))
                }

                Section {
                    activityRow
                    if vm.preferences.showLogViewer {
                        sidebarRow(.logs,
                                   label: Text("Logs", comment: "Sidebar row under Activity: Patcher's log files, with search."),
                                   icon: "doc.text.magnifyingglass", badge: 0)
                    }
                } header: {
                    dividedHeader(Text("Activity"))
                }
            }
            .listStyle(.sidebar)
        }
    }

    /// A section title with the separator line above it, as close to the title as the
    /// line above "Available Software". A Divider on its own was a list row, and the
    /// row plus the section's header spacing left a wide gap.
    private func dividedHeader(_ title: Text) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            Divider()
            title
        }
    }

    /// `label` is a Text so fixed rows translate (`Text("Installed")`) while category
    /// rows show the catalog's own name as-is (`Text(verbatim:)`).
    private func sidebarRow(_ mode: FilterMode, label: Text, icon: String, badge: Int) -> some View {
        Button {
            filterMode = mode
            selectedItem = nil
            selectedStagedPatch = nil
            selectedManagedApp = nil
            selectedHistoryLabel = nil
        } label: {
            Label { label } icon: { Image(systemName: icon) }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .badge(badge)
        .listRowBackground(
            filterMode == mode
                ? RoundedRectangle(cornerRadius: 6)
                    .fill(Color.accentColor.opacity(0.18))
                : nil
        )
    }

    /// Sidebar row for the Activity pane: a spinner while work runs, and a badge with
    /// the number of installs running or waiting.
    private var activityRow: some View {
        let count = vm.queuedLabels.count + (vm.installingLabel == nil ? 0 : 1)
        return Button {
            filterMode = .activity
            selectedItem = nil
            selectedStagedPatch = nil
            selectedManagedApp = nil
            selectedHistoryLabel = nil
        } label: {
            Label {
                Text("Installs & Tasks", comment: "Sidebar row under Activity: installs and background work that are running, waiting, or recently finished.")
            } icon: {
                if vm.activePhase != nil {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.7)
                        .frame(width: 16, height: 16)
                } else {
                    Image(systemName: "clock")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .badge(count)
        .listRowBackground(
            filterMode == .activity
                ? RoundedRectangle(cornerRadius: 6)
                    .fill(Color.accentColor.opacity(0.18))
                : nil
        )
    }

    // MARK: - Main content

    private var mainContent: some View {
        VStack(spacing: 0) {
            switch filterMode {
            case .pendingUpdates:
                if let patch = selectedStagedPatch {
                    SoftwareDetailView(label: patch.id, backLabel: "Pending Updates", staged: patch,
                                       onBack: { selectedStagedPatch = nil })
                        .environmentObject(vm)
                } else {
                    PendingUpdatesGrid(patches: vm.stagedPatches, onSelect: { selectedStagedPatch = $0 })
                        .environmentObject(vm)
                }
            case .pendingDownloads:
                if let app = selectedManagedApp {
                    SoftwareDetailView(label: app.id, backLabel: "Pending Downloads", managed: app,
                                       onBack: { selectedManagedApp = nil })
                        .environmentObject(vm)
                } else {
                    PendingDownloadsGrid(apps: vm.pendingDownloadApps, onSelect: { selectedManagedApp = $0 })
                        .environmentObject(vm)
                }
            case .managedSoftware:
                if let app = selectedManagedApp {
                    SoftwareDetailView(label: app.id, managed: app, onBack: { selectedManagedApp = nil })
                        .environmentObject(vm)
                } else {
                    ManagedSoftwareGrid(apps: vm.managedApps, onSelect: { selectedManagedApp = $0 })
                        .environmentObject(vm)
                }
            case .updateHistory:
                if let label = selectedHistoryLabel {
                    AppHistoryDetailView(
                        label: label,
                        displayName: vm.updateHistory.first(where: { $0.label == label })?.displayName ?? label,
                        iconURL: vm.updateHistory.first(where: { $0.label == label })?.iconURL,
                        entries: vm.updateHistory.filter { $0.label == label },
                        onBack: { selectedHistoryLabel = nil }
                    )
                } else {
                    UpdateHistoryList(history: vm.updateHistory, onSelectLabel: { selectedHistoryLabel = $0 })
                        .environmentObject(vm)
                }
            case .about:
                AboutPanelView(catalog: catalog)
                    .environmentObject(vm)
            case .activity:
                ActivityView(catalog: catalog)
                    .environmentObject(vm)
            case .logs:
                LogViewerView()
            default:
                // Catalog modes: all, installed, notInstalled, category
                if let item = selectedItem {
                    ItemDetailView(item: item, onBack: { selectedItem = nil })
                        .environmentObject(vm)
                } else {
                    controlsBar
                    Divider()
                    if filteredItems.isEmpty {
                        noResults
                    } else {
                        gridView
                    }
                }
            }
        }
    }

    private var controlsBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.tertiary)
                TextField("Search apps, publishers, keywords…", text: $searchText)
                    .textFieldStyle(.plain)
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.secondary.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 7))

            Picker("Sort", selection: $sortOrder) {
                Text("Default").tag(SortOrder.arrayOrder)
                Text("A–Z").tag(SortOrder.alphabetical)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            // Natural width rather than a 120 pt cap: a capped segmented control with
            // longer labels draws past its frame, over the search field.
            .fixedSize()
            .controlSize(.small)

            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var gridView: some View {
        let columns = [GridItem(.adaptive(minimum: 220, maximum: 380), spacing: 10)]
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(filteredItems) { item in
                        CatalogGridItem(item: item, onSelect: { selectedItem = item })
                            .environmentObject(vm)
                    }
                }
                .padding(12)
            }
            .onChange(of: filterMode) { _, _ in
                if let first = filteredItems.first { proxy.scrollTo(first.id, anchor: .top) }
            }
            .onChange(of: sortOrder) { _, _ in
                if let first = filteredItems.first { proxy.scrollTo(first.id, anchor: .top) }
            }
        }
    }

    // MARK: - Empty / no-results states

    private var loadingState: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.large)
            Text("Loading Software…")
                .font(.headline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "tray")
                .font(.system(size: 36))
                .foregroundStyle(.tertiary)
            Text("No Software Available")
                .font(.headline)
            Text("Your IT team hasn't configured any optional software titles.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 260)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }

    private var noResults: some View {
        VStack(spacing: 8) {
            Image(systemName: searchText.isEmpty ? "checkmark.circle" : "magnifyingglass")
                .font(.system(size: 28))
                .foregroundStyle(.tertiary)
            if searchText.isEmpty {
                switch filterMode {
                case .installed:
                    Text("No Apps Installed")
                        .font(.headline)
                    Text("None of the available software titles are currently installed.")
                        .font(.subheadline).foregroundStyle(.secondary)
                case .notInstalled:
                    Text("All Apps Installed")
                        .font(.headline)
                    Text("Every available software title is already installed.")
                        .font(.subheadline).foregroundStyle(.secondary)
                case .category(let cat):
                    Text("No Apps in \"\(cat)\"")
                        .font(.headline)
                    Text("No available software titles are assigned to this category.")
                        .font(.subheadline).foregroundStyle(.secondary)
                case .all:
                    Text("No Software Available")
                        .font(.headline)
                    Text("Your IT team hasn't configured any optional software titles.")
                        .font(.subheadline).foregroundStyle(.secondary)
                default:
                    EmptyView()
                }
            } else {
                Text("No Results for \"\(searchText)\"")
                    .font(.headline)
                Text(filterMode == .all
                     ? "Try a different search term."
                     : "Try a different search term, or select \"All Applications\".")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }
}

// MARK: - Catalog tile container

/// Tappable tile used by the grids. macOS 26+ keeps the original accessoryBar
/// button; macOS 14/15 collapsed that layout (nested button + Spacer in a
/// LazyVGrid cell) to a sliver, so they get a plain container with a fixed height.
private struct CatalogTile<Content: View>: View {
    let height: CGFloat
    let minHeight: CGFloat
    let onSelect: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(macOS 26, *) {
            Button(action: onSelect) {
                content()
                    .padding(10)
                    .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .topLeading)
            }
            .buttonStyle(.accessoryBar)
            .background(Color.secondary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        } else {
            content()
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .frame(height: height)
                .background(Color.secondary.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .contentShape(RoundedRectangle(cornerRadius: 10))
                .onTapGesture { onSelect() }
        }
    }
}

// MARK: - Catalog Grid item

private struct CatalogGridItem: View {
    let item: CatalogViewModel.CatalogItem
    let onSelect: () -> Void
    @EnvironmentObject var vm: AvailableSoftwareViewModel

    private var isInstalling: Bool { vm.installingLabel == item.id }
    private var isQueued: Bool     { vm.isQueued(item.id) }

    var body: some View {
        CatalogTile(height: 110, minHeight: 82, onSelect: { onSelect() }) {
            HStack(alignment: .top, spacing: 12) {
                appIcon

                VStack(alignment: .leading, spacing: 5) {
                    Text(item.displayName)
                        .font(.subheadline)
                        .fontWeight(.semibold)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)

                    if let desc = item.description {
                        Text(desc)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }

                    Spacer(minLength: 0)

                    HStack {
                        Spacer()
                        installControl
                            .padding(.top, 2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var appIcon: some View {
        CachedAsyncImage(url: item.iconURL) { image in
            image.resizable().scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: 11))
        } placeholder: {
            iconPlaceholder
        }
        .frame(width: 52, height: 52)
    }

    private var iconPlaceholder: some View {
        Image(nsImage: genericAppIcon())
            .resizable()
            .scaledToFit()
            .clipShape(RoundedRectangle(cornerRadius: 11))
    }

    @ViewBuilder
    private var installControl: some View {
        if isInstalling {
            HStack(spacing: 5) {
                ProgressView().scaleEffect(0.65).frame(width: 14, height: 14)
                Text(vm.activeStatus ?? String(localized: "Installing…")).font(.caption).foregroundStyle(.secondary)
            }
        } else if isQueued {
            Text("Queued…")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            let diskBlocked = item.installedVersion == nil && vm.updateBlockedByDisk(item.id)
            Button(item.installedVersion != nil ? "Installed" : "Install") {
                vm.installLabel(item.id)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .foregroundStyle(.blue, .blue)
            .disabled(item.installedVersion != nil || diskBlocked)
            .help(diskBlocked ? Text("Not enough storage to install this app — free up space first",
                                           comment: "Tooltip on a disabled catalog Install button while the Mac is too low on storage to download and install it.") : Text(verbatim: ""))
        }
    }
}

// MARK: - Catalog Item detail view (inline, replaces grid)

private struct ItemDetailView: View {
    let item: CatalogViewModel.CatalogItem
    let onBack: () -> Void
    @EnvironmentObject var vm: AvailableSoftwareViewModel

    private var isInstalling: Bool { vm.installingLabel == item.id }
    private var isQueued: Bool     { vm.isQueued(item.id) }

    var body: some View {
        VStack(spacing: 0) {
            // Back navigation bar
            HStack {
                Button(action: onBack) {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left.circle")
                            .imageScale(.large)

                        Text("Back")
                    }
                    .font(.body)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.tint)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // Header row: icon + name/publisher/status + install button
                    HStack(alignment: .top, spacing: 16) {
                        appIcon
                        VStack(alignment: .leading, spacing: 5) {
                            Text(item.displayName)
                                .font(.title)
                                .fontWeight(.bold)
                                .fixedSize(horizontal: false, vertical: true)
                            if let publisher = item.publisher {
                                Label(publisher, systemImage: "building.columns")
                                    .font(.caption)
                                    .fontWeight(.bold)
                                    .foregroundStyle(.secondary)
                            }
                            if let category = item.category {
                                Label(category, systemImage: "tag")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            statusText
                        }
                        Spacer(minLength: 12)
                        installControl
                    }
                    .padding(.bottom, 16)

                    if let desc = item.description {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("About")
                                .font(.headline)
                            Divider()
                            Text(desc)
                                .font(.body)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.bottom, 16)
                        .textSelection(.enabled)
                    }

                    let links = resolvedLinks
                    if !links.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Links")
                                .font(.headline)
                            Divider()
                            ForEach(links, id: \.title) { entry in
                                Link(destination: entry.url) {
                                    Label(entry.title, systemImage: entry.icon)
                                        .font(.subheadline)
                                }
                            }
                        }
                        .padding(.bottom, 16)
                    }

                    if item.installedVersion != nil {
                        let events = loadHistoryEvents(for: item.id)
                        if !events.isEmpty {
                            historySection(events)
                        }
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func historySection(_ events: [HistoryEvent]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("History")
                .font(.headline)
            Divider()
            ForEach(events) { event in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: event.icon)
                        .frame(width: 16)
                        .foregroundStyle(event.iconColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(event.title)
                            .font(.subheadline)
                        Text(event.date, format: .dateTime.year().month(.abbreviated).day().hour().minute())
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .textSelection(.enabled)
            }
        }
        .padding(.top, 4)
    }

    private struct HistoryEvent: Identifiable {
        let id = UUID()
        let date: Date
        let title: String
        let icon: String
        let iconColor: Color
    }

    private func loadHistoryEvents(for label: String) -> [HistoryEvent] {
        let url = AppConstants.patcherCacheFolderURL
            .appendingPathComponent(label)
            .appendingPathComponent("history.json")
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawEvents = json["events"] as? [[String: Any]]
        else { return [] }

        let iso = ISO8601DateFormatter()
        var events: [HistoryEvent] = []
        var pendingSelfService = false

        for raw in rawEvents {
            guard let type = raw["type"] as? String,
                  let dateStr = raw["date"] as? String,
                  let date = iso.date(from: dateStr)
            else { continue }

            switch type {
            case "selfServiceInstall":
                pendingSelfService = true
            case "discovered":
                let version = raw["installedVersion"] as? String ?? String(localized: "unknown", comment: "Version number could not be determined.")
                events.append(HistoryEvent(
                    date: date,
                    title: String(localized: "Discovered: v\(version)", comment: "History event. %@ = the version found installed."),
                    icon: "magnifyingglass.circle.fill",
                    iconColor: .secondary
                ))
            case "applied":
                let from = raw["fromVersion"] as? String ?? ""
                let to   = raw["toVersion"]   as? String ?? "?"
                if pendingSelfService {
                    events.append(HistoryEvent(
                        date: date,
                        title: String(localized: "Self-service install: v\(to)", comment: "History event: the user installed the app from Available Software. %@ = version."),
                        icon: "arrow.down.circle.fill",
                        iconColor: .blue
                    ))
                    pendingSelfService = false
                } else {
                    events.append(HistoryEvent(
                        date: date,
                        title: String(localized: "Updated: v\(from) → v\(to)", comment: "History event. First %@ = old version, second = new version."),
                        icon: "arrow.up.circle.fill",
                        iconColor: .green
                    ))
                }
            case "rolledBack":
                let from = raw["fromVersion"] as? String ?? "?"
                let to   = raw["toVersion"]   as? String ?? "?"
                events.append(HistoryEvent(
                    date: date,
                    title: String(localized: "Rolled back: v\(from) → v\(to)", comment: "History event: the IT team rolled the app back to an earlier version. First %@ = version before, second = version after."),
                    icon: "arrow.uturn.backward.circle.fill",
                    iconColor: .indigo
                ))
            default:
                break
            }
        }

        return events
    }

    private struct AppLink { let title: String; let icon: String; let url: URL }

    private var resolvedLinks: [AppLink] {
        var links: [AppLink] = []
        if let s = item.homepage,      !s.isEmpty, let u = URL(string: s) {
            links.append(.init(title: String(localized: "Homepage"),       icon: "globe",       url: u))
        }
        if let s = item.documentation, !s.isEmpty, let u = URL(string: s) {
            links.append(.init(title: String(localized: "Documentation"),  icon: "doc.text",    url: u))
        }
        if let s = item.privacy,       !s.isEmpty, let u = URL(string: s) {
            links.append(.init(title: String(localized: "Privacy Policy"), icon: "lock.shield", url: u))
        }
        return links
    }

    private var appIcon: some View {
        CachedAsyncImage(url: item.iconURL) { image in
            image.resizable()
                .scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: 14))
        } placeholder: {
            iconPlaceholder
        }
        .frame(width: 80, height: 80)
    }

    private var iconPlaceholder: some View {
        Image(nsImage: genericAppIcon())
            .resizable()
            .scaledToFit()
            .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    @ViewBuilder
    private var statusText: some View {
        if isInstalling {
            Label(vm.activeStatus ?? String(localized: "Installing…"), systemImage: "arrow.down.circle")
                .font(.caption).foregroundStyle(.secondary)
        } else if isQueued {
            Label("Queued — waiting for another operation to complete…", systemImage: "clock")
                .font(.caption).foregroundStyle(.secondary)
        } else if let version = item.installedVersion {
            Label("Version \(version) installed", systemImage: "checkmark.circle.fill")
                .font(.caption).foregroundStyle(.green)
        } else {
            Label("Not installed", systemImage: "circle.dashed")
                .font(.caption).foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder
    private var installControl: some View {
        if isInstalling {
            HStack(spacing: 6) {
                if let fraction = vm.activeFraction {
                    ProgressView(value: min(max(fraction, 0), 1))
                        .progressViewStyle(.circular)
                        .scaleEffect(0.8)
                } else {
                    ProgressView().scaleEffect(0.8)
                }
                Text(vm.activeStatus ?? String(localized: "Installing…")).font(.callout).foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        } else if isQueued {
            Label("Queued…", systemImage: "clock")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else {
            let diskBlocked = item.installedVersion == nil && vm.updateBlockedByDisk(item.id)
            Button(item.installedVersion != nil ? "Installed" : "Install") {
                vm.installLabel(item.id)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(item.installedVersion != nil || diskBlocked)
            .help(diskBlocked ? Text("Not enough storage to install this app — free up space first",
                                           comment: "Tooltip on a disabled catalog Install button while the Mac is too low on storage to download and install it.") : Text(verbatim: ""))
            .keyboardShortcut(.init("i", modifiers: [.command]))
        }
    }
}

// MARK: - Catalog header icon

private struct CatalogHeaderIcon: View {
    let preferences: Preferences
    let size: CGFloat

    init(preferences: Preferences, size: CGFloat = 48) {
        self.preferences = preferences
        self.size = size
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            mainImage
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)

            if preferences.useOverlayIcon, let overlay = overlayImage {
                overlay
                    .resizable()
                    .scaledToFit()
                    .frame(width: size * 0.40, height: size * 0.40)
                    .offset(x: 4, y: 4)
            }
        }
        .frame(width: size + 4, height: size + 4)
    }

    private var mainImage: Image {
        let iconStr = preferences.dialogIcon

        if iconStr.isEmpty {
            let cached = AppConstants.composedDialogIconURL
            if let img = NSImage(contentsOf: cached) { return Image(nsImage: img) }
            if let img = NSImage(named: NSImage.computerName) { return Image(nsImage: img) }
            return Image(systemName: "desktopcomputer")
        }
        if iconStr.hasPrefix("/") || iconStr.hasPrefix("~") {
            let path = (iconStr as NSString).expandingTildeInPath
            if let img = NSImage(contentsOfFile: path) { return Image(nsImage: img) }
            return Image(systemName: "desktopcomputer")
        }
        if iconStr.hasPrefix("SF=") {
            let symbolName = String(iconStr.dropFirst(3).split(separator: ",").first ?? "desktopcomputer")
            return Image(systemName: symbolName)
        }
        return Image(systemName: iconStr)
    }

    private var overlayImage: Image? {
        let explicit = preferences.overlayIcon
        if !explicit.isEmpty {
            let path = (explicit as NSString).expandingTildeInPath
            if let img = NSImage(contentsOfFile: path) { return Image(nsImage: img) }
        }
        let candidates = [
            "/Library/Application Support/JAMF/Jamf.app/Contents/Resources/AppIcon.icns",
            "/Applications/Self Service.app/Contents/Resources/AppIcon.icns",
            "/Applications/Self-Service.app/Contents/Resources/AppIcon.icns",
            "/Applications/Manager.app/Contents/Resources/AppIcon.icns",
            "/Library/Addigy/macmanage/MacManage.app/Contents/Resources/atom.icns",
            "/Library/Intune/Microsoft Intune Agent.app/Contents/Resources/AppIcon.icns",
            "/Applications/Company Portal.app/Contents/Resources/AppIcon.icns",
            "/Applications/Workspace ONE Intelligent Hub.app/Contents/Resources/AppIcon.icns",
            "/Applications/Kandji Self Service.app/Contents/Resources/AppIcon.icns",
            "/usr/local/sbin/FileWave.app/Contents/Resources/fwGUI.app/Contents/Resources/kiosk.icns",
            "/System/Applications/App Store.app/Contents/Resources/AppIcon.icns",
            "/Applications/App Store.app/Contents/Resources/AppIcon.icns",
        ]
        return candidates.first(where: { FileManager.default.fileExists(atPath: $0) })
            .flatMap { NSImage(contentsOfFile: $0) }
            .map { Image(nsImage: $0) }
    }
}

// MARK: - Pending Updates

private struct PendingUpdatesGrid: View {
    let patches: [AvailableSoftwareViewModel.StagedPatch]
    let onSelect: (AvailableSoftwareViewModel.StagedPatch) -> Void
    @EnvironmentObject var vm: AvailableSoftwareViewModel

    var body: some View {
        if patches.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 36)).foregroundStyle(.green)
                Text("No Pending Updates").font(.headline)
                Text("All managed software is up to date.")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .frame(maxWidth: 280)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            
            HStack (alignment: .center) {
                Text("\(patches.count) Pending Updates", comment: "Count above the pending updates grid. Singular form is in the catalog.")
                    .font(.body)
                    .padding(.leading, 20)
             Spacer()
                Button("Apply All Updates") { vm.triggerApply() }
                    .buttonStyle(.borderedProminent).controlSize(.regular)
                    .disabled(patches.count == 0 || vm.installsBlockedByDisk)
                    .help(vm.installsBlockedByDisk ? Text("Not enough storage to install updates — free up space first",
                                   comment: "Tooltip on a disabled Apply item or button while the Mac is too low on storage to install updates.") : Text(verbatim: ""))
                    .padding(9)
                Spacer()
                    .frame(width: 10)
            }
            Divider()
            let columns = [GridItem(.adaptive(minimum: 220, maximum: 380), spacing: 10)]
            ScrollView {
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(patches) { patch in
                        CatalogTile(height: 96, minHeight: 76, onSelect: { onSelect(patch) }) {
                            HStack(alignment: .top, spacing: 12) {
                                CachedAsyncImage(url: patch.iconURL) { img in
                                    img.resizable().scaledToFit()
                                        .clipShape(RoundedRectangle(cornerRadius: 11))
                                } placeholder: {
                                    Image(nsImage: genericAppIcon()).resizable().scaledToFit()
                                        .clipShape(RoundedRectangle(cornerRadius: 11))
                                }
                                .frame(width: 52, height: 52)

                                VStack(alignment: .leading, spacing: 4) {
                                    Text(patch.displayName)
                                        .font(.subheadline).fontWeight(.semibold).lineLimit(2)
                                    PendingVersionLabel(installedVersion: patch.installedVersion,
                                                        newVersion: patch.newVersion)
                                        .font(.caption).foregroundStyle(.orange)
                                    if let date = patch.stagedDate {
                                        Text("Staged \(date, format: .relative(presentation: .named))")
                                            .font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
                .padding(12)
            }
        }
    }
}

// MARK: - Software Details

private struct ManagedSoftwareGrid: View {
    let apps: [AvailableSoftwareViewModel.ManagedApp]
    let onSelect: (AvailableSoftwareViewModel.ManagedApp) -> Void
    @EnvironmentObject var vm: AvailableSoftwareViewModel
    @State private var searchText = ""

    private var filteredApps: [AvailableSoftwareViewModel.ManagedApp] {
        guard !searchText.isEmpty else { return apps }
        let q = searchText.lowercased()
        return apps.filter { app in
            app.displayName.lowercased().contains(q)
            || app.id.lowercased().contains(q)
            || app.publisher?.lowercased().contains(q) == true
            || app.appDescription?.lowercased().contains(q) == true
            || app.keywords.contains { $0.lowercased().contains(q) }
            || app.category?.lowercased().contains(q) == true
        }
    }

    var body: some View {
        if apps.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "tray").font(.system(size: 36)).foregroundStyle(.tertiary)
                Text("No Software Details").font(.headline)
                Text("No applications have been discovered yet. Run a scan to get started.")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .frame(maxWidth: 280)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 0) {
                // Search bar
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.tertiary)
                    TextField("Search apps, publishers, keywords…", text: $searchText)
                        .textFieldStyle(.plain)
                    if !searchText.isEmpty {
                        Button { searchText = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.secondary.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                Divider()

                if filteredApps.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").font(.system(size: 28)).foregroundStyle(.tertiary)
                        Text("No Results for \"\(searchText)\"").font(.headline)
                        Text("Try a different search term.").font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    let columns = [GridItem(.adaptive(minimum: 220, maximum: 380), spacing: 10)]
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 10) {
                            ForEach(filteredApps) { app in
                                CatalogTile(height: 96, minHeight: 82, onSelect: { onSelect(app) }) {
                                    HStack(alignment: .top, spacing: 12) {
                                        CachedAsyncImage(url: app.iconURL) { img in
                                            img.resizable().scaledToFit()
                                                .clipShape(RoundedRectangle(cornerRadius: 11))
                                        } placeholder: {
                                            Image(nsImage: genericAppIcon()).resizable().scaledToFit()
                                                .clipShape(RoundedRectangle(cornerRadius: 11))
                                        }
                                        .frame(width: 52, height: 52)

                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(app.displayName)
                                                .font(.subheadline).fontWeight(.semibold).lineLimit(2)
                                            managedStatusLabel(app.updateStatus)
                                            Spacer(minLength: 0)
                                            if let appPath = app.primaryAppPath {
                                                HStack {
                                                    Spacer()
                                                    Button("Open") {
                                                        NSWorkspace.shared.open(URL(fileURLWithPath: appPath))
                                                    }
                                                    .buttonStyle(.borderedProminent)
                                                    .foregroundStyle(.blue, .blue)
                                                    .controlSize(.small)
                                                }
                                                .padding(.top, 2)
                                            }
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }
                            }
                        }
                        .padding(12)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func managedStatusLabel(_ status: String) -> some View {
        switch status {
        case "upToDate":
            Label("Up to Date", systemImage: "checkmark.circle.fill")
                .font(.caption).foregroundStyle(.green)
        case "updateRequired":
            Label("Update Available", systemImage: "arrow.up.circle.fill")
                .font(.caption).foregroundStyle(.orange)
        case "userSpace":
            Label("Out of Scope", systemImage: "house.circle")
                .font(.caption).foregroundStyle(.secondary)
        case "held":
            Label("Held by Your IT Team", systemImage: "pause.circle.fill")
                .font(.caption).foregroundStyle(.indigo)
        default:
            Label("Status Unknown", systemImage: "questionmark.circle")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Pending Downloads

private struct PendingDownloadsGrid: View {
    let apps: [AvailableSoftwareViewModel.ManagedApp]
    let onSelect: (AvailableSoftwareViewModel.ManagedApp) -> Void
    @EnvironmentObject var vm: AvailableSoftwareViewModel

    var body: some View {
        if apps.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 36)).foregroundStyle(.green)
                Text("No Pending Downloads").font(.headline)
                Text("Nothing to download at the moment.")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .frame(maxWidth: 280)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            HStack(alignment: .center) {
                Text("\(apps.count) Pending Downloads", comment: "Count above the pending downloads grid. Singular form is in the catalog.")
                    .font(.body)
                    .padding(.leading, 20)
                Spacer()
                Button("Download Now") { vm.triggerStage() }
                    .buttonStyle(.borderedProminent).controlSize(.regular)
                    .disabled(vm.downloadsBlockedByDisk)
                    .help(vm.downloadsBlockedByDisk ? Text("Not enough storage to download updates — free up space first",
                               comment: "Tooltip on the disabled Download new Updates item in the Run Now menu while the Mac is too low on storage to download.") : Text(verbatim: ""))
                    .padding(9)
                Spacer()
                    .frame(width: 10)
            }
            Divider()
            let columns = [GridItem(.adaptive(minimum: 220, maximum: 380), spacing: 10)]
            ScrollView {
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(apps) { app in
                        CatalogTile(height: 96, minHeight: 76, onSelect: { onSelect(app) }) {
                            HStack(alignment: .top, spacing: 12) {
                                CachedAsyncImage(url: app.iconURL) { img in
                                    img.resizable().scaledToFit()
                                        .clipShape(RoundedRectangle(cornerRadius: 11))
                                } placeholder: {
                                    Image(nsImage: genericAppIcon()).resizable().scaledToFit()
                                        .clipShape(RoundedRectangle(cornerRadius: 11))
                                }
                                .frame(width: 52, height: 52)

                                VStack(alignment: .leading, spacing: 4) {
                                    Text(app.displayName)
                                        .font(.subheadline).fontWeight(.semibold).lineLimit(2)
                                    PendingVersionLabel(installedVersion: app.installedVersion,
                                                        newVersion: app.availableVersion)
                                        .font(.caption).foregroundStyle(.orange)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
                .padding(12)
            }
        }
    }
}

/// The version line on a Pending Updates or Pending Downloads tile: “1.0.0 → 1.0.1” when
/// both versions are known, falling back to “→ 1.0.1” (with both in the tooltip) when the
/// pair doesn't fit, and to “Update Available” when the new version is unknown.
private struct PendingVersionLabel: View {
    let installedVersion: String?
    let newVersion: String?

    var body: some View {
        if let newVersion, !newVersion.isEmpty {
            if let installed = installedVersion, !installed.isEmpty, installed != newVersion {
                ViewThatFits(in: .horizontal) {
                    Label {
                        Text("\(installed) → \(newVersion)", comment: "Pending update or download tile. First %@ = installed version, second = the version it updates to.")
                            .lineLimit(1)
                    } icon: {
                        Image(systemName: "arrow.down.circle")
                    }
                    Label("→ \(newVersion)", systemImage: "arrow.down.circle")
                        .lineLimit(1)
                        .help(Text(verbatim: "\(installed) → \(newVersion)"))
                }
            } else {
                Label("→ \(newVersion)", systemImage: "arrow.down.circle")
                    .lineLimit(1)
            }
        } else {
            Label("Update Available", systemImage: "arrow.down.circle")
        }
    }
}

/// The “Update” section on a pending update's or pending download's detail page: the
/// installed version, when known, beside the version it updates to.
private struct UpdateVersionSection: View {
    let installedVersion: String?
    let availableVersion: String

    private var installed: String? {
        guard let installedVersion, !installedVersion.isEmpty,
              installedVersion != availableVersion else { return nil }
        return installedVersion
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Update").font(.headline)
            Divider()
            HStack(alignment: .bottom, spacing: 24) {
                if let installed {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Installed Version").font(.caption).foregroundStyle(.secondary)
                        Text(installed).font(.title3).fontWeight(.semibold)
                    }
                    Image(systemName: "arrow.right")
                        .font(.title3).foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Available Version").font(.caption).foregroundStyle(.secondary)
                    Text(availableVersion).font(.title3).fontWeight(.semibold)
                        .foregroundStyle(.orange)
                }
            }
        }
    }
}

/// The details page for an installed app, shared by Software Details, Pending Updates and
/// Pending Downloads so all three show the same things. What appears follows the app's
/// state, looked up live by label, not the pane it was opened from: a staged update adds
/// the staged date, a pending update adds the Update section and Install Update.
private struct SoftwareDetailView: View {
    let label: String
    var backLabel: LocalizedStringKey = "Software Details"
    /// Snapshots from the pane that opened the page, used only when the live lists no
    /// longer have the app (e.g. a staged update applied while the page is open).
    var staged: AvailableSoftwareViewModel.StagedPatch? = nil
    var managed: AvailableSoftwareViewModel.ManagedApp? = nil
    let onBack: () -> Void
    @EnvironmentObject var vm: AvailableSoftwareViewModel
    @State private var metadata: LabelMetadata?
    /// The version that was pending when the page opened, so the page can report the
    /// update as installed after it is applied (here or by a scheduled run).
    @State private var pendingVersionAtOpen: String?

    private var stagedPatch: AvailableSoftwareViewModel.StagedPatch? {
        vm.stagedPatches.first { $0.id == label }
    }
    private var managedApp: AvailableSoftwareViewModel.ManagedApp? {
        vm.managedApps.first { $0.id == label } ?? managed
    }

    private var displayName: String {
        managedApp?.displayName ?? stagedPatch?.displayName ?? staged?.displayName ?? label
    }
    private var iconURL: URL? {
        managedApp?.iconURL ?? stagedPatch?.iconURL ?? staged?.iconURL
    }
    private var updateStatus: String { managedApp?.updateStatus ?? "unknown" }

    /// Staged, or waiting to download and not skipped by the stage phase.
    private var hasPendingUpdate: Bool {
        if stagedPatch != nil { return true }
        guard let app = managedApp else { return false }
        return app.updateStatus == "updateRequired" && !app.isStageSkipped
    }
    private var availableVersion: String? {
        stagedPatch?.newVersion ?? managedApp?.availableVersion
    }
    private var installedVersion: String? {
        managedApp?.installedVersion ?? stagedPatch?.installedVersion
    }
    /// Pending when the page opened and no longer pending now.
    private var wasApplied: Bool { pendingVersionAtOpen != nil && !hasPendingUpdate }

    private var isInstalling: Bool { vm.installingLabel == label }
    private var isQueued: Bool     { vm.isQueued(label) }
    private var offersInstallItem: Bool { vm.preferences.showMenuInstallItemAction }
    /// Install Update (or, for a staged update with the per-item button turned off,
    /// Apply All Updates) is shown while an update is pending, and stays as a disabled
    /// "Installed" after it's applied until the user leaves the page.
    private var showsInstallControl: Bool {
        if !offersInstallItem { return stagedPatch != nil }
        return hasPendingUpdate || wasApplied || isInstalling || isQueued
    }

    private var appHistory: [AvailableSoftwareViewModel.HistoryEntry] {
        vm.updateHistory.filter { $0.label == label }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button(action: onBack) {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left.circle").imageScale(.large)
                        Text(backLabel)
                    }.font(.body)
                        .padding(.top, 1)
                }
                .buttonStyle(.borderless).foregroundStyle(.tint)
                Spacer()
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(alignment: .top, spacing: 16) {
                        CachedAsyncImage(url: iconURL) { img in
                            img.resizable().scaledToFit()
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                        } placeholder: {
                            Image(nsImage: genericAppIcon()).resizable().scaledToFit()
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                        .frame(width: 80, height: 80)

                        VStack(alignment: .leading, spacing: 5) {
                            Text(displayName).font(.title).fontWeight(.bold)
                                .fixedSize(horizontal: false, vertical: true)
                            if let publisher = metadata?.publisher, !publisher.isEmpty {
                                Label(publisher, systemImage: "building.columns")
                                    .font(.caption).fontWeight(.bold).foregroundStyle(.secondary)
                            }
                            Label(label, systemImage: "tag")
                                .font(.caption).foregroundStyle(.secondary)
                            if let date = stagedPatch?.stagedDate {
                                Label("Staged \(date, format: .relative(presentation: .named))", systemImage: "clock")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            statusLabel
                        }
                        Spacer(minLength: 12)
                        if showsInstallControl {
                            installControl
                        }
                        if let appPath = managedApp?.primaryAppPath {
                            openButton(appPath)
                        }
                    }
                    .padding(.bottom, 8)

                    if stagedPatch != nil || updateStatus == "updateRequired",
                       let availableVersion {
                        UpdateVersionSection(installedVersion: installedVersion,
                                             availableVersion: availableVersion)
                    }

                    MetadataInfoSections(metadata: metadata)

                    if let paths = managedApp?.installPaths, !paths.isEmpty {
                        locationSection(paths)
                    }

                    if !appHistory.isEmpty {
                        historySection
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task(id: label) {
            metadata = loadLabelMetadata(for: label)
            pendingVersionAtOpen = hasPendingUpdate ? availableVersion : nil
        }
    }

    @ViewBuilder
    private var statusLabel: some View {
        if isInstalling {
            Label(vm.activeStatus ?? String(localized: "Installing…"), systemImage: "arrow.down.circle")
                .font(.caption).foregroundStyle(.secondary)
        } else if isQueued {
            Label("Queued — waiting for another operation to complete…", systemImage: "clock")
                .font(.caption).foregroundStyle(.secondary)
        } else if wasApplied, let version = pendingVersionAtOpen {
            Label {
                Text("Version \(version) installed")
            } icon: {
                Image(systemName: "checkmark.circle.fill")
            }
            .font(.caption).foregroundStyle(.green)
        } else if stagedPatch != nil {
            Label("Ready to install", systemImage: "arrow.down.circle.fill")
                .font(.caption).foregroundStyle(.orange)
        } else {
            switch updateStatus {
            case "upToDate":
                Label("Up to Date", systemImage: "checkmark.circle.fill")
                    .font(.caption).foregroundStyle(.green)
            case "updateRequired":
                Label("Update Available", systemImage: "arrow.up.circle.fill")
                    .font(.caption).foregroundStyle(.orange)
            case "userSpace":
                Label("Out of Scope — installed in user space", systemImage: "house.circle")
                    .font(.caption).foregroundStyle(.secondary)
            case "held":
                Label("Held at this version by your IT team", systemImage: "pause.circle.fill")
                    .font(.caption).foregroundStyle(.indigo)
            default:
                Label("Status Unknown", systemImage: "questionmark.circle")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// Installs just this update, like PatcherMenu's per-row button. When an admin has
    /// turned that button off (ShowMenuInstallItemAction), a staged update keeps the
    /// apply-everything button instead.
    @ViewBuilder
    private var installControl: some View {
        if !offersInstallItem {
            Button("Apply All Updates") { vm.triggerApply() }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(vm.activeLabel != nil || vm.installsBlockedByDisk)
                .help(vm.installsBlockedByDisk ? Text("Not enough storage to install updates — free up space first",
                                   comment: "Tooltip on a disabled Apply item or button while the Mac is too low on storage to install updates.") : Text(verbatim: ""))
        } else if isInstalling {
            HStack(spacing: 6) {
                if let fraction = vm.activeFraction {
                    ProgressView(value: min(max(fraction, 0), 1))
                        .progressViewStyle(.circular)
                        .scaleEffect(0.8)
                } else {
                    ProgressView().scaleEffect(0.8)
                }
                Text(vm.activeStatus ?? String(localized: "Installing…")).font(.callout).foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        } else if isQueued {
            Label("Queued…", systemImage: "clock")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else {
            let applied = !hasPendingUpdate
            let diskBlocked = !applied && vm.updateBlockedByDisk(label)
            Button {
                vm.updateLabelNow(label)
            } label: {
                if applied {
                    Text("Installed")
                } else {
                    Text("Install Update", comment: "Button on a pending update's details page in Available Software that installs just that update now.")
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(applied || diskBlocked)
            .keyboardShortcut(.init("i", modifiers: [.command]))
            .help(applied ? Text(verbatim: "")
                  : diskBlocked ? Text("Not enough storage for this update — free up space first",
                                       comment: "Tooltip on a disabled install button while the Mac is too low on storage for that update.")
                          : Text("Download and install this update now",
                                 comment: "Tooltip on the Install Update button on a pending download's details page in Available Software."))
        }
    }

    /// Prominent on its own; a plain bordered button next to Install Update.
    @ViewBuilder
    private func openButton(_ appPath: String) -> some View {
        let button = Button("Open") {
            NSWorkspace.shared.open(URL(fileURLWithPath: appPath))
        }
        .controlSize(.large)
        .disabled(!pathIsAvailable(appPath))
        .help(pathIsAvailable(appPath) ? Text(verbatim: "") : Text("Volume not mounted"))
        if showsInstallControl {
            button.buttonStyle(.bordered)
        } else {
            button.buttonStyle(.borderedProminent)
        }
    }

    private func locationSection(_ paths: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Location").font(.headline)
            Divider()
            ForEach(paths, id: \.self) { path in
                let available = pathIsAvailable(path)
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: path.hasSuffix(".app") ? "app.badge" : "folder")
                        .frame(width: 16).foregroundStyle(available ? .secondary : .tertiary)
                    Text(path)
                        .font(.caption)
                        .foregroundStyle(available ? .primary : .secondary)
                        .textSelection(.enabled)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                        .frame(width: 2)
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting(
                            [URL(fileURLWithPath: path)]
                        )
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(available ? .secondary : .tertiary)
                    .disabled(!available)
                    .help(available ? "Reveal in Finder" : "Volume not mounted")
                }
            }
        }
    }

    /// Returns false when `path` starts with /Volumes/<name>/ and that volume is not mounted.
    private func pathIsAvailable(_ path: String) -> Bool {
        guard path.hasPrefix("/Volumes/") else { return true }
        let parts = path.dropFirst("/Volumes/".count).components(separatedBy: "/")
        guard let volName = parts.first, !volName.isEmpty else { return true }
        return FileManager.default.fileExists(atPath: "/Volumes/\(volName)")
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("History").font(.headline)
            Divider()
            ForEach(appHistory) { entry in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: historyIcon(entry))
                        .frame(width: 16).foregroundStyle(historyColor(entry))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(historyTitle(entry)).font(.subheadline)
                        Text(entry.date, format: .dateTime.year().month(.abbreviated).day().hour().minute())
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .textSelection(.enabled)
            }
        }
    }
}

// MARK: - Software History

private struct UpdateHistoryList: View {
    let history: [AvailableSoftwareViewModel.HistoryEntry]
    let onSelectLabel: (String) -> Void
    @EnvironmentObject var vm: AvailableSoftwareViewModel
    @State private var filterType = "all"

    private var filteredHistory: [AvailableSoftwareViewModel.HistoryEntry] {
        switch filterType {
        case "applied":     return history.filter { $0.eventType == "applied" }
        case "selfService": return history.filter { $0.eventType == "selfService" }
        case "discovered":  return history.filter { $0.eventType == "discovered" }
        default:            return history
        }
    }

    private var filterPicker: some View {
        Picker("Filter", selection: $filterType) {
            Text("All").tag("all")
            Text("Updates").tag("applied")
            Text("Self-Service").tag("selfService")
            Text("Discovered").tag("discovered")
        }
    }

    private var grouped: [(key: String, entries: [AvailableSoftwareViewModel.HistoryEntry])] {
        let fmt = DateFormatter()
        // Template, not a fixed format, so each locale gets its own month/year order and wording.
        fmt.setLocalizedDateFormatFromTemplate("MMMMyyyy")
        var groups: [(key: String, entries: [AvailableSoftwareViewModel.HistoryEntry])] = []
        var seen: [String: Int] = [:]
        for entry in filteredHistory {
            let key = fmt.string(from: entry.date)
            if let idx = seen[key] {
                groups[idx].entries.append(entry)
            } else {
                seen[key] = groups.count
                groups.append((key: key, entries: [entry]))
            }
        }
        return groups
    }

    var body: some View {
        if history.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "clock").font(.system(size: 36)).foregroundStyle(.tertiary)
                Text("No Software History").font(.headline)
                Text("Patcher hasn't applied any updates yet.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 0) {
                // Segmented when the four filters fit; otherwise a pop-up menu, so long
                // labels can't force the detail pane wider and squeeze the sidebar.
                ViewThatFits(in: .horizontal) {
                    filterPicker
                        .pickerStyle(.segmented)
                        .fixedSize()
                    filterPicker
                        .pickerStyle(.menu)
                        .fixedSize()
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                Divider()

                if filteredHistory.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                            .font(.system(size: 28)).foregroundStyle(.tertiary)
                        Text("No Matching Events").font(.headline)
                        Text("No history entries match the selected filter.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(grouped, id: \.key) { group in
                            Section(group.key) {
                                ForEach(group.entries) { entry in
                                    Button { onSelectLabel(entry.label) } label: {
                                        HStack(spacing: 12) {
                                            CachedAsyncImage(url: entry.iconURL) { img in
                                                img.resizable().scaledToFit()
                                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                            } placeholder: {
                                                Image(nsImage: genericAppIcon()).resizable().scaledToFit()
                                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                            }
                                            .frame(width: 32, height: 32)

                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(entry.displayName).font(.subheadline).fontWeight(.medium)
                                                Text(historyTitle(entry)).font(.caption).foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                            Text(entry.date, format: .relative(presentation: .named))
                                                .font(.caption2).foregroundStyle(.tertiary)
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Activity pane

/// What the daemon is doing now, the installs waiting behind it, and the ones that
/// finished this session. Fed by active_phase.json and install_queue.json.
private struct ActivityView: View {
    @ObservedObject var catalog: CatalogViewModel
    @EnvironmentObject var vm: AvailableSoftwareViewModel

    private func catalogItem(_ label: String) -> CatalogViewModel.CatalogItem? {
        catalog.items.first { $0.id == label }
    }

    private func displayName(_ label: String) -> String {
        catalogItem(label)?.displayName ?? resolveDisplayName(for: label)
    }

    /// Background phases, named for the user. Self-service installs show the app instead.
    private func phaseDescription(_ phase: String) -> String {
        switch phase {
        case "scan":
            return String(localized: "Scanning for installed apps", comment: "Activity pane: the full discovery scan is running.")
        case "lightScan":
            return String(localized: "Checking installed app versions", comment: "Activity pane: a quick rescan of known apps is running.")
        case "check":
            return String(localized: "Checking for updates", comment: "Activity pane: the update check is running.")
        case "stage":
            return String(localized: "Downloading updates", comment: "Activity pane: updates are being downloaded.")
        case "apply", "applyQuiet":
            return String(localized: "Installing updates", comment: "Activity pane: downloaded updates are being installed.")
        case "metadata":
            return String(localized: "Downloading app information", comment: "Activity pane: app catalog details are being downloaded.")
        default:
            return String(localized: "Working…", comment: "Activity pane: an unnamed background task is running.")
        }
    }

    var body: some View {
        let queued = vm.queuedLabels
        let outcomes = vm.recentOutcomes
        if vm.activePhase == nil && queued.isEmpty && outcomes.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "checkmark.circle").font(.system(size: 36)).foregroundStyle(.tertiary)
                Text("Nothing Running").font(.headline)
                Text("Installs you request, and the updates Patcher runs in the background, appear here while they wait and run.")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(40)
        } else {
            // A ScrollView of stacks rather than a List: List on macOS caches row
            // heights, so a row whose layout changed in place (check → install, one
            // install → the next) kept its old height and clipped.
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let phase = vm.activePhase {
                        section(Text("Now")) {
                            currentRow(phase: phase, hasQueue: !queued.isEmpty)
                        }
                    }
                    if !queued.isEmpty {
                        section(Text("Up Next"),
                                action: Text("Remove All", comment: "Button: remove every install that hasn't started yet."),
                                enabled: !vm.installQueue.queued.isEmpty,
                                perform: { vm.cancelAllQueuedInstalls() }) {
                            ForEach(Array(queued.enumerated()), id: \.element) { index, label in
                                if index > 0 { Divider() }
                                queuedRow(label, position: index + 1)
                            }
                        }
                    }
                    if !outcomes.isEmpty {
                        section(Text("Finished"),
                                action: Text("Clear", comment: "Button: clear the list of finished installs."),
                                enabled: true,
                                perform: { vm.clearRecentOutcomes() }) {
                            ForEach(Array(outcomes.enumerated()), id: \.element.label) { index, outcome in
                                if index > 0 { Divider() }
                                outcomeRow(outcome)
                            }
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: Rows

    @ViewBuilder
    private func currentRow(phase: String, hasQueue: Bool) -> some View {
        if phase == "install" || phase == "update", let label = vm.activeLabel {
            HStack(spacing: 12) {
                appIcon(label)
                VStack(alignment: .leading, spacing: 4) {
                    Text(displayName(label)).font(.subheadline).fontWeight(.medium)
                    if let fraction = vm.activeFraction {
                        ProgressView(value: min(max(fraction, 0), 1))
                            .progressViewStyle(.linear)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                    Text(vm.activeStatus ?? String(localized: "Installing…"))
                        .font(.caption).foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .padding(.vertical, 2)
        } else {
            let item = vm.activeItemProgress
            HStack(spacing: 12) {
                if let item {
                    appIcon(item.label)
                } else {
                    Image(systemName: "gearshape.2")
                        .font(.system(size: 20))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(phaseDescription(phase)).font(.subheadline).fontWeight(.medium)
                    if let item {
                        ProgressView(value: item.overall(itemFraction: vm.activeFraction))
                            .progressViewStyle(.linear)
                        HStack(spacing: 6) {
                            Text(verbatim: item.name ?? displayName(item.label))
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text("\(item.current) of \(item.total)",
                                 comment: "Activity pane: position in a scan, check, download or install run. First %lld = this item, second = all items.")
                                .monospacedDigit()
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                    if hasQueue {
                        Text("Queued installs start when this finishes.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func queuedRow(_ label: String, position: Int) -> some View {
        // Not yet confirmed by the daemon, so there is nothing to remove yet.
        let confirmed = vm.installQueue.contains(label)
        return HStack(spacing: 12) {
            appIcon(label)
            VStack(alignment: .leading, spacing: 2) {
                Text(displayName(label)).font(.subheadline).fontWeight(.medium)
                Text("Waiting · \(position) in line",
                     comment: "Activity pane: a queued install. %lld = its position in the queue (1 runs next).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button { vm.cancelQueuedInstall(label) } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .disabled(!confirmed)
            .help(Text("Remove from queue", comment: "Tooltip: remove this install from the queue before it starts."))
            .accessibilityLabel(Text("Remove from queue"))
        }
        .padding(.vertical, 2)
    }

    private func outcomeRow(_ outcome: InstallQueue.Outcome) -> some View {
        HStack(spacing: 12) {
            appIcon(outcome.label)
            VStack(alignment: .leading, spacing: 2) {
                Text(displayName(outcome.label)).font(.subheadline).fontWeight(.medium)
                if outcome.succeeded {
                    Label("Installed", systemImage: "checkmark.circle.fill")
                        .font(.caption).foregroundStyle(.green)
                } else if outcome.lowDiskSpace == true {
                    Label {
                        Text("Not enough storage", comment: "Activity pane: an install the user asked for wasn't started or finished because the Mac is too low on storage.")
                    } icon: {
                        Image(systemName: "internaldrive")
                    }
                    .font(.caption).foregroundStyle(.secondary)
                } else if outcome.skipped == true {
                    Label {
                        Text("Skipped — the app was open", comment: "Activity pane: an update the user asked for wasn't installed because the app was open and wasn't quit.")
                    } icon: {
                        Image(systemName: "forward.circle.fill")
                    }
                    .font(.caption).foregroundStyle(.secondary)
                } else {
                    Label {
                        Text("Couldn't install", comment: "Activity pane: a queued install finished without installing the app.")
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                    }
                    .font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer()
            Text(outcome.finishedAt, format: .relative(presentation: .named))
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
    }

    // MARK: Pieces

    /// A titled group of rows on a rounded background, with an optional trailing
    /// header button.
    private func section<Rows: View>(_ title: Text,
                                     action: Text? = nil,
                                     enabled: Bool = true,
                                     perform: @escaping () -> Void = {},
                                     @ViewBuilder rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                title.font(.headline)
                Spacer()
                if let action {
                    Button(action: perform) { action }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .disabled(!enabled)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                rows()
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }

    /// The catalog only holds OptionalLabels, so scans, checks and updates of other labels
    /// fall back to the icon the rest of the app uses.
    private func appIcon(_ label: String) -> some View {
        CachedAsyncImage(url: catalogItem(label)?.iconURL ?? resolveIconURL(for: label)) { img in
            img.resizable().scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: 8))
        } placeholder: {
            Image(nsImage: genericAppIcon()).resizable().scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .frame(width: 32, height: 32)
    }
}

private struct AppHistoryDetailView: View {
    let label: String
    let displayName: String
    let iconURL: URL?
    let entries: [AvailableSoftwareViewModel.HistoryEntry]
    let onBack: () -> Void
    @State private var metadata: LabelMetadata?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button(action: onBack) {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left.circle").imageScale(.large)
                        Text("Software History")
                    }.font(.body)
                }
                .buttonStyle(.borderless).foregroundStyle(.tint)
                Spacer()
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(alignment: .top, spacing: 16) {
                        CachedAsyncImage(url: iconURL) { img in
                            img.resizable().scaledToFit()
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                        } placeholder: {
                            Image(nsImage: genericAppIcon()).resizable().scaledToFit()
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                        .frame(width: 80, height: 80)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(displayName).font(.title).fontWeight(.bold)
                                .fixedSize(horizontal: false, vertical: true)
                            if let publisher = metadata?.publisher, !publisher.isEmpty {
                                Label(publisher, systemImage: "building.columns")
                                    .font(.caption).fontWeight(.bold).foregroundStyle(.secondary)
                            }
                            Label(label, systemImage: "tag")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 12)
                    }
                    .padding(.bottom, 8)

                    MetadataInfoSections(metadata: metadata)

                    VStack(alignment: .leading, spacing: 8) {
                        Text("History").font(.headline)
                        Divider()
                        ForEach(entries) { entry in
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: historyIcon(entry))
                                    .frame(width: 16).foregroundStyle(historyColor(entry))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(historyTitle(entry)).font(.subheadline)
                                    Text(entry.date, format: .dateTime.year().month(.abbreviated).day().hour().minute())
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .textSelection(.enabled)
                        }
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task(id: label) { metadata = loadLabelMetadata(for: label) }
    }
}

// MARK: - Label metadata helpers (shared by My Software detail views)

private struct LabelMetadata {
    var publisher:     String?
    var description:   String?
    var homepage:      String?
    var documentation: String?
    var privacy:       String?
}

/// Loads plist metadata for a label, checking admin-managed then synced repo.
/// Respects the user's preferred language with an English fallback.
/// Returns nil when no metadata file exists in either location.
private func loadLabelMetadata(for label: String) -> LabelMetadata? {
    let langCode = (Locale.preferredLanguages.first ?? "en")
        .components(separatedBy: "-").first ?? "en"
    let managed = AppConstants.managedMetadataFolderURL
    let synced  = AppConstants.installomatorMetadataFolderURL.appendingPathComponent("Metadata")

    var candidates: [URL] = []
    if langCode != "en" {
        candidates.append(managed.appendingPathComponent("\(langCode)/\(label).plist"))
        candidates.append(managed.appendingPathComponent("\(label).plist"))
        candidates.append(synced.appendingPathComponent("\(langCode)/\(label).plist"))
    } else {
        candidates.append(managed.appendingPathComponent("\(label).plist"))
    }
    candidates.append(synced.appendingPathComponent("\(label).plist"))

    for url in candidates {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { continue }
        return LabelMetadata(
            publisher:     dict["Publisher"]     as? String,
            description:   dict["Description"]   as? String,
            homepage:      dict["Homepage"]       as? String,
            documentation: dict["Documentation"]  as? String,
            privacy:       dict["Privacy"]        as? String
        )
    }
    return nil
}

/// Renders the About (description) and Links (homepage/docs/privacy) sections
/// from synced label metadata, matching the style used in the catalog detail view.
private struct MetadataInfoSections: View {
    let metadata: LabelMetadata?

    private struct AppLink { let title: String; let icon: String; let url: URL }

    private var links: [AppLink] {
        guard let m = metadata else { return [] }
        var result: [AppLink] = []
        if let s = m.homepage,      !s.isEmpty, let u = URL(string: s) {
            result.append(.init(title: String(localized: "Homepage"),       icon: "globe",       url: u))
        }
        if let s = m.documentation, !s.isEmpty, let u = URL(string: s) {
            result.append(.init(title: String(localized: "Documentation"),  icon: "doc.text",    url: u))
        }
        if let s = m.privacy,       !s.isEmpty, let u = URL(string: s) {
            result.append(.init(title: String(localized: "Privacy Policy"), icon: "lock.shield", url: u))
        }
        return result
    }

    var body: some View {
        if let desc = metadata?.description, !desc.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("About").font(.headline)
                Divider()
                Text(desc).font(.body).fixedSize(horizontal: false, vertical: true)
            }
            .textSelection(.enabled)
        }
        if !links.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Links").font(.headline)
                Divider()
                ForEach(links, id: \.title) { entry in
                    Link(destination: entry.url) {
                        Label(entry.title, systemImage: entry.icon).font(.subheadline)
                    }
                }
            }
        }
    }
}

// MARK: - History helpers (shared by Managed and History detail views)

private func historyIcon(_ entry: AvailableSoftwareViewModel.HistoryEntry) -> String {
    switch entry.eventType {
    case "applied":      return "arrow.up.circle.fill"
    case "selfService":  return "arrow.down.circle.fill"
    case "discovered":   return "magnifyingglass.circle.fill"
    case "rolledBack":   return "arrow.uturn.backward.circle.fill"
    default:             return "circle.fill"
    }
}

private func historyColor(_ entry: AvailableSoftwareViewModel.HistoryEntry) -> Color {
    switch entry.eventType {
    case "applied":      return .green
    case "selfService":  return .blue
    case "discovered":   return .secondary
    case "rolledBack":   return .indigo
    default:             return .secondary
    }
}

private func historyTitle(_ entry: AvailableSoftwareViewModel.HistoryEntry) -> String {
    switch entry.eventType {
    case "applied":
        let from = entry.fromVersion ?? "?"
        let to   = entry.toVersion   ?? "?"
        return String(localized: "Updated: v\(from) → v\(to)", comment: "History event. First %@ = old version, second = new version.")
    case "selfService":
        let to = entry.toVersion ?? "?"
        return String(localized: "Self-service install: v\(to)", comment: "History event: the user installed the app from Available Software. %@ = version.")
    case "discovered":
        let version = entry.toVersion ?? String(localized: "unknown", comment: "Version number could not be determined.")
        return String(localized: "Discovered: v\(version)", comment: "History event. %@ = the version found installed.")
    case "rolledBack":
        let from = entry.fromVersion ?? "?"
        let to   = entry.toVersion   ?? "?"
        return String(localized: "Rolled back: v\(from) → v\(to)", comment: "History event: the IT team rolled the app back to an earlier version. First %@ = version before, second = version after.")
    default:
        return entry.eventType
    }
}

// MARK: - Support info panel

struct SupportInfoView: View {
    let preferences: Preferences

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Get Help")
                .font(.headline)
            Divider()
            Text(preferences.supportTeamName)
                .font(.subheadline)
                .fontWeight(.medium)
            VStack(alignment: .leading, spacing: 6) {
                contactRow(
                    icon: "envelope.fill",
                    text: preferences.supportTeamEmail,
                    url: URL(string: "mailto:\(preferences.supportTeamEmail)")
                )
                if preferences.supportTeamPhone != "None" {
                    contactRow(icon: "phone.fill", text: preferences.supportTeamPhone, url: nil)
                }
                if preferences.supportTeamWebsite != "None" {
                    let raw = preferences.supportTeamWebsite
                    let urlStr = raw.hasPrefix("http") ? raw : "https://\(raw)"
                    contactRow(icon: "globe", text: raw, url: URL(string: urlStr))
                }
            }
        }
        .padding(14)
        .frame(width: 250)
    }

    private func contactRow(icon: String, text: String, url: URL?) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .frame(width: 14)
                .foregroundStyle(.secondary)
                .padding(.top, 1)
            if let url {
                Link(text, destination: url)
                    .font(.subheadline)
                    .lineLimit(2)
            } else {
                Text(text)
                    .font(.subheadline)
                    .textSelection(.enabled)
                    .lineLimit(2)
            }
        }
    }
}

// MARK: - About Panel

private struct AboutPanelView: View {
    let catalog: CatalogViewModel
    @EnvironmentObject var vm: AvailableSoftwareViewModel
    @State private var showDiagnostics = false

    private var installedCount: Int {
        catalog.items.filter { $0.installedVersion != nil }.count
    }

    private var appliedCount: Int {
        vm.updateHistory.filter { $0.eventType == "applied" || $0.eventType == "selfService" }.count
    }

    private var uniqueAppsUpdated: Int {
        Set(vm.updateHistory
            .filter { $0.eventType == "applied" || $0.eventType == "selfService" }
            .map { $0.label }
        ).count
    }

    /// Set by INFOPLIST_KEY_NSHumanReadableCopyright in the build settings.
    private var copyright: String? {
        (Bundle.main.object(forInfoDictionaryKey: "NSHumanReadableCopyright") as? String)?.nilIfEmpty
    }

    private var installomatorVersion: String {
        (try? String(contentsOf: AppConstants.installomatorVersionFileURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty ?? String(localized: "Not installed")
    }

    private var managedLabelsVersion: String {
        (try? String(contentsOf: AppConstants.managedLabelsVersionFileURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty ?? String(localized: "Not configured", comment: "About panel: no managed labels source is set up.")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {

                // App identity
                HStack(spacing: 16) {
                    // Control+Option+Shift+click reveals the preferences diagnostic sheet.
                    Button {
                        let flags = NSEvent.modifierFlags
                        if flags.contains(.control) && flags.contains(.option) && flags.contains(.shift) {
                            showDiagnostics = true
                        }
                    } label: {
                        Image(nsImage: NSApp.applicationIconImage)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 100, height: 100)
                    }
                    .buttonStyle(.plain)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(AppConstants.patcherFullName)
                            .font(.title2).fontWeight(.semibold)
                        Text("Version \(AppConstants.patcherVersion)")
                            .font(.subheadline).foregroundStyle(.secondary)
                        if let copyright {
                            Text(verbatim: copyright)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.top, -20)
                .padding(.bottom, 0)

                // Label Library
                aboutSection("Label Library") {
                    infoRow("Installomator Labels",  value: installomatorVersion)
                    infoRow("Managed Labels",        value: managedLabelsVersion)
                    infoRow("Available in Catalog",  value: appCount(catalog.items.count))
                    infoRow("Currently Installed",   value: appCount(installedCount))
                }

                // Update Statistics
                aboutSection("Update Statistics") {
                    infoRow("Apps Under Management",      value: "\(vm.managedApps.count)")
                    infoRow("Updates Applied (All Time)", value: "\(appliedCount)")
                    infoRow("Unique Apps Updated",        value: "\(uniqueAppsUpdated)")
                    infoRow("Pending Updates",            value: "\(vm.stagedPatches.count)")
                }

                // Last Activity
                if let snap = vm.schedulerSnapshot {
                    aboutSection("Last Activity") {
                        activityRow("Scan",          date: snap.lastScanDate)
                        activityRow("Check",         date: snap.lastCheckDate)
                        activityRow("Stage",         date: snap.lastStageDate)
                        activityRow("Apply",         date: snap.lastApplyDate)
//                        activityRow("Metadata Sync", date: snap.lastMetaSyncDate)
                    }
                }

                // System
                aboutSection("System") {
                    infoRow("macOS", value: ProcessInfo.processInfo.operatingSystemVersionString)
                    if let host = Host.current().localizedName, !host.isEmpty {
                        infoRow("Computer", value: host)
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .sheet(isPresented: $showDiagnostics) {
            PreferencesDebugSheet(preferences: vm.preferences)
        }
    }

    private func appCount(_ n: Int) -> String {
        String(localized: "\(n) apps", comment: "About panel value: a number of apps. Singular form is in the catalog.")
    }

    private func aboutSection<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            Divider()
            content()
        }
    }

    private func infoRow(_ label: LocalizedStringKey, value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }

    private func activityRow(_ label: LocalizedStringKey, date: Date?) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            if let d = date {
                Text(d, format: .relative(presentation: .named, unitsStyle: .wide))
                    .multilineTextAlignment(.trailing)
            } else {
                Text("Never").foregroundStyle(.tertiary)
            }
        }
        .font(.subheadline)
    }
}

// MARK: - Preferences diagnostic sheet

private struct PreferencesDebugSheet: View {
    let preferences: Preferences
    @State private var expandedKeys: Set<String> = []
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Preferences Diagnostic")
                        .font(.headline)
                    Text("Source: \(preferences.source)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding()

            Divider()

            let entries = preferences.rawEntries
            if entries.isEmpty {
                Text("No preferences configured — all defaults in use.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(entries, id: \.key) { entry in
                            prefRow(key: entry.key, value: entry.value)
                            Divider()
                        }
                    }
                    .padding(.horizontal)
                }
            }
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 600, idealHeight: 630)
    }

    @ViewBuilder
    private func prefRow(key: String, value: Any) -> some View {
        let fv = formatted(value)
        let isExpanded = expandedKeys.contains(key)

        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center) {
                Text(key)
                    .font(.system(.subheadline, design: .monospaced))
                    .fontWeight(.medium)
                Spacer()
                if fv.isLong {
                    Button {
                        if isExpanded { expandedKeys.remove(key) }
                        else { expandedKeys.insert(key) }
                    } label: {
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            Text(isExpanded || !fv.isLong ? fv.full : fv.preview)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 8)
    }

    private struct FormattedValue {
        let preview: String
        let full: String
        var isLong: Bool { preview != full }
    }

    private func formatted(_ value: Any) -> FormattedValue {
        let full: String
        switch value {
        case let n as NSNumber where CFGetTypeID(n as CFTypeRef) == CFBooleanGetTypeID():
            full = n.boolValue ? "true" : "false"
        case let arr as [Any]:
            full = arr.map { "\($0)" }.joined(separator: "\n")
        case let dict as [String: Any]:
            if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]),
               let str = String(data: data, encoding: .utf8) {
                full = str
            } else {
                full = "\(dict)"
            }
        default:
            full = "\(value)"
        }

        let lines = full.components(separatedBy: "\n")
        if lines.count > 3 {
            let preview = lines.prefix(3).joined(separator: "\n") + "\n  … +\(lines.count - 3) more"
            return FormattedValue(preview: preview, full: full)
        }
        if full.count > 120 {
            return FormattedValue(preview: String(full.prefix(120)) + "…", full: full)
        }
        return FormattedValue(preview: full, full: full)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - Toolbar helpers

private extension ToolbarContent {
    /// macOS 26 wraps toolbar items in a shared glass capsule; the header draws its
    /// own brand styling, so drop it there. Earlier systems have no capsule.
    @ToolbarContentBuilder
    func hidingSharedBackground() -> some ToolbarContent {
        if #available(macOS 26.0, *) {
            sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }
}

private extension View {
    /// macOS 26+ drops the (empty) title so ToolbarSpacer alone controls layout. On
    /// macOS 15 the empty title area is what pushes .primaryAction to the trailing
    /// edge, so it stays.
    @ViewBuilder
    func removingToolbarTitleOnModernOS() -> some View {
        if #available(macOS 26.0, *) {
            toolbar(removing: .title)
        } else {
            self
        }
    }
}
