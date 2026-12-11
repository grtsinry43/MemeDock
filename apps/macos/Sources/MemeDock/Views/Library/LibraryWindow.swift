import MemeDockBridge
import SwiftUI

/// The library window: sections on the left, the grid in the middle, and one
/// right column that is either the open sticker or the batch the picking is
/// building up.
struct LibraryWindow: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var searchFocused: Bool
    @State private var sidebarVisibility: NavigationSplitViewVisibility = .all
    @ObservedObject var model: LibraryModel
    /// Observed so a request from the settings window is answered as soon as it
    /// arrives, even while nothing else about the window changes.
    @ObservedObject var navigation: LibraryNavigation
    let telegram: TelegramCoordinator
    let sync: SyncCoordinator
    @ObservedObject private var browser: StickerBrowser
    @ObservedObject private var detail: StickerDetailModel
    @ObservedObject private var imports: ImportCoordinator
    @ObservedObject private var preferences = Preferences.shared
    @State private var showTelegram = false
    @StateObject private var hero = HeroFlight()

    init(model: LibraryModel, navigation: LibraryNavigation, telegram: TelegramCoordinator, sync: SyncCoordinator) {
        self.model = model
        self.navigation = navigation
        self.telegram = telegram
        self.sync = sync
        _browser = ObservedObject(wrappedValue: model.browser)
        _detail = ObservedObject(wrappedValue: model.detail)
        _imports = ObservedObject(wrappedValue: model.imports)
    }

    var body: some View {
        splitView
            .focusedSceneValue(\.librarySearchFocus, { model.creator.modeIsCreator = false; searchFocused = true })
            .focusedSceneValue(\.libraryFile, fileActions)
            .toolbar(removing: .sidebarToggle)
            .toolbarBackground(.hidden, for: .windowToolbar)
            // What makes ⌘C and ⌘A land on the library instead of nowhere.
            .background { if !model.creator.modeIsCreator { LibraryResponderInstaller(model: model) } }
            // Where the settings window finds this one when it has to bring it
            // forward, and what lets it ask for anything at all.
            .background { HostWindowReader(host: navigation.library) }
            .onChange(of: navigation.request) { _, request in
                guard let request, let target = navigation.consume(request) else { return }
                handle(target)
            }
            .sheet(isPresented: $showTelegram) {
                TelegramImportView(coordinator: telegram)
                    .presentationCornerRadius(MemeDockGeometry.dialog)
            }
            .onChange(of: preferences.hideRegionUnavailable) { _, hidden in
                if hidden { showTelegram = false }
            }
            .task {
                await model.start()
                if let request = navigation.request, let target = navigation.consume(request) { handle(target) }
            }
            .alert(L10n.text(.purge), isPresented: $model.confirmingPurge) {
                Button(L10n.text(.cancel), role: .cancel) { }
                Button(L10n.text(.purge), role: .destructive) { Task { await model.confirmPurge() } }
            } message: {
                Text(L10n.text(.purgeConfirmation, model.purgeTargets.count))
            }
            .onDisappear { model.shutdown() }
    }

    private func handle(_ target: LibraryNavigation.Target) {
        switch target {
        case let .section(section): model.select(section)
        case .telegramImport:
            guard !preferences.hideRegionUnavailable else { return }
            showTelegram = true
        case .importFiles: imports.presentPicker(collectionId: model.importCollectionId)
        case let .sticker(id):
            Task { await detail.load(id: id) }
        }
    }

    /// What the File menu offers for this window: the two ways in and the way
    /// out, shared with the + menu.
    private var fileActions: LibraryFileActions {
        LibraryFileActions(
            available: !imports.isRunning && !model.creator.modeIsCreator,
            files: { imports.presentPicker(collectionId: model.importCollectionId) },
            telegram: {
                guard !preferences.hideRegionUnavailable else { return }
                showTelegram = true
            },
            canDelete: !model.creator.modeIsCreator && model.canDeleteFocused,
            delete: { Task { await model.deleteFocused() } }
        )
    }

    private var splitView: some View {
        NavigationSplitView(columnVisibility: $sidebarVisibility) {
            LibrarySidebar(model: model, sync: sync)
                .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 300)
                .toolbar(removing: .sidebarToggle)
        } detail: {
            ZStack {
                if model.creator.modeIsCreator {
                    creatorColumn
                        .transition(workspaceTransition(forCreator: true))
                } else {
                    detailColumn
                        .transition(workspaceTransition(forCreator: false))
                }
            }
            .clipped()
            .animation(
                reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.88),
                value: model.creator.modeIsCreator
            )
            .background(MemeDockPalette(scheme).canvas)
            .toolbar(removing: .sidebarToggle)
        }
    }

    private func workspaceTransition(forCreator: Bool) -> AnyTransition {
        if reduceMotion { return .opacity }
        return AnyTransition(WorkspaceDepthTransition(isCreatorLayer: forCreator))
    }

    private var creatorColumn: some View {
        VStack(spacing: 0) {
            creatorHeader
            CreatorWorkspace(model: model.creator, collectionId: model.importCollectionId)
        }
        .background(MemeDockPalette(scheme).canvas)
    }

    private var creatorHeader: some View {
        let palette = MemeDockPalette(scheme)
        return HStack(spacing: 12) {
            sidebarToggle
            if sidebarVisibility == .detailOnly {
                MemeDockBrandSwitcher(
                    isCreator: Binding(
                        get: { model.creator.modeIsCreator },
                        set: { model.creator.modeIsCreator = $0 }
                    ),
                    compact: true
                )
            }
            if model.creator.source != nil {
                HStack(spacing: 8) {
                    Image(systemName: "film")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.secondary)
                    Text(model.creator.name)
                        .font(MemeDockTypography.control)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 260, alignment: .leading)
                }
                .padding(.horizontal, 10)
                .frame(height: MemeDockGeometry.controlHeight)
                .background(palette.input, in: RoundedRectangle(cornerRadius: MemeDockGeometry.control))
                Button(L10n.text(.change)) { model.creator.chooseVideo() }
                    .buttonStyle(MemeDockButtonStyle(kind: .quiet))
                    .disabled(model.creator.busy || model.creator.saving)
                    .fixedSize()
            }
            Spacer(minLength: 8)
            if model.creator.source != nil && model.creator.result != nil {
                MemeDockSegmentedControl(
                    selection: Binding(
                        get: { model.creator.showingResult },
                        set: { model.creator.showingResult = $0 }
                    ),
                    options: [
                        .init(value: false, title: L10n.text(.creatorEdit)),
                        .init(value: true, title: L10n.text(.creatorResult), dot: model.creator.stale),
                    ]
                )
                .fixedSize()
            }
            settingsButton
        }
        .padding(.horizontal, MemeDockGeometry.pageInset)
        .padding(.top, 2)
        .padding(.bottom, 12)
        .background(palette.canvas)
    }

    private var detailColumn: some View {
        VStack(spacing: 0) {
            header
            mainContent
        }
        .background(MemeDockPalette(scheme).canvas)
        .toolbar(removing: .sidebarToggle)
    }

    /// What the right column is showing, if anything.
    private enum Column: Equatable {
        case none
        case detail
        case batch
    }

    private var column: Column {
        // One column, one job: picking a batch takes it while it lasts, so an
        // action can never land on the single open sticker by mistake.
        if model.selecting { return .batch }
        if detail.id != nil || detail.loading || detail.failure != nil { return .detail }
        return .none
    }

    private var mainContent: some View {
        HStack(spacing: 0) {
            StickerGrid(model: model, hero: hero)
            if column != .none {
                // The column itself slides in and out; switching between its
                // two jobs only cross-fades in place.
                ZStack {
                    if column == .batch {
                        BatchPane(model: model)
                            .transition(.opacity)
                    } else {
                        StickerDetailPane(model: model, hero: hero)
                            .transition(.opacity)
                    }
                }
                .frame(width: 320)
                .transition(columnTransition)
            }
        }
        // The grid narrows and re-flows in the same animation the column
        // slides in with, so tiles move to their new places instead of jumping.
        .animation(reduceMotion ? nil : MemeDockMotion.panel, value: column)
        .coordinateSpace(name: HeroFlight.space)
        .overlay { HeroOverlay(hero: hero) }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var columnTransition: AnyTransition {
        reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity)
    }

    /// Settings is application-wide rather than about the sticker on screen, so
    /// it closes the header row instead of sitting among the search, sort and
    /// add controls. It keeps the row's plain icon treatment: `SettingsLink` is
    /// the system's own way to open the settings scene, so no action is needed
    /// and there is only ever one settings window.
    private var settingsButton: some View {
        SettingsLink {
            Label(L10n.text(.settings), systemImage: "gearshape")
                .labelStyle(.iconOnly)
                .frame(width: MemeDockGeometry.controlHeight, height: MemeDockGeometry.controlHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(MemeDockPalette(scheme).secondary)
        .fixedSize()
        .help(L10n.text(.settings))
        .accessibilityLabel(L10n.text(.settings))
    }

    private var search: Binding<String> {
        Binding(
            get: { browser.searchText },
            set: { browser.searchText = $0 }
        )
    }

    private var sidebarToggle: some View {
        let expanded = sidebarVisibility != .detailOnly
        return Button {
            withAnimation(reduceMotion ? nil : MemeDockMotion.panel) {
                sidebarVisibility = expanded ? .detailOnly : .all
            }
        } label: {
            Image(systemName: "sidebar.left")
                .foregroundStyle(expanded ? MemeDockPalette(scheme).text : MemeDockPalette(scheme).secondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L10n.text(expanded ? .hideSidebar : .showSidebar))
        .accessibilityLabel(L10n.text(expanded ? .hideSidebar : .showSidebar))
    }

    private var header: some View {
        HStack(spacing: 12) {
            // The window has no title bar, so the row that already holds the
            // search field is the one the traffic lights sit beside. Keeping the
            // toggle and the title here puts them on that line instead of on a
            // toolbar strip of their own above it.
            sidebarToggle
            if sidebarVisibility == .detailOnly {
                MemeDockBrandSwitcher(
                    isCreator: Binding(
                        get: { model.creator.modeIsCreator },
                        set: { model.creator.modeIsCreator = $0 }
                    ),
                    compact: true
                )
            }
            searchField
            if browser.filter == .deleted {
                Button(L10n.text(.emptyTrash), role: .destructive) { Task { await model.requestEmptyTrash() } }
                    .buttonStyle(.borderless)
                    .disabled(model.purging)
                    .fixedSize()
            }
            Menu {
                Picker(L10n.text(.sortHint), selection: $browser.sort) {
                    Text(L10n.text(.sortRecent)).tag(StickerSort.recent)
                    if browser.filter.allowsCollectionOrder {
                        Text(L10n.text(.sortCollectionOrder)).tag(StickerSort.collectionOrder)
                    }
                    Text(L10n.text(.sortLastUsed)).tag(StickerSort.lastUsed)
                }
                .pickerStyle(.inline)
            } label: {
                HStack(spacing: 6) {
                    Text(sortLabel)
                        .font(MemeDockTypography.control)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .medium))
                }
                .frame(height: MemeDockGeometry.controlHeight)
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .help(L10n.text(.sortHint))
            .fixedSize()
            Button { model.setSelecting(!model.selecting) } label: {
                Label(L10n.text(.selectItems), systemImage: "checkmark.circle")
                    .labelStyle(.iconOnly)
                    .frame(width: MemeDockGeometry.controlHeight, height: MemeDockGeometry.controlHeight)
            }
            .buttonStyle(.plain)
            .foregroundStyle(model.selecting ? MemeDockPalette(scheme).text : MemeDockPalette(scheme).secondary)
            .accessibilityAddTraits(model.selecting ? .isSelected : [])
            .font(MemeDockTypography.control)
            .fixedSize()
            .help(L10n.text(.selectItems))
            // Every import starts by saying where the stickers come from, so the
            // + is a menu of sources rather than a shortcut to one of them. The
            // File menu carries the same two with their keys.
            Menu {
                Button(L10n.text(.importFromFiles), action: fileActions.files)
                if !preferences.hideRegionUnavailable {
                    Button(L10n.text(.importFromTelegramPack), action: fileActions.telegram)
                }
                Divider()
                Button(L10n.text(.creatorTitle)) {
                    withAnimation(reduceMotion ? nil : MemeDockMotion.panel) {
                        model.creator.modeIsCreator = true
                    }
                }
            } label: {
                Label(L10n.text(.libraryAdd), systemImage: "plus")
                    .labelStyle(.iconOnly)
                    .frame(width: MemeDockGeometry.controlHeight, height: MemeDockGeometry.controlHeight)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(imports.isRunning)
            .help(L10n.text(.importAction))
            // Kept out of the toolbar: with no title bar, a lone primary action
            // there is laid out beside the sidebar toggle instead of at the
            // trailing edge, so the row that already ends on the right owns it.
            if sidebarVisibility == .detailOnly {
                SyncStatusBadge(sync: sync, compact: true)
            }
            settingsButton
        }
        .padding(.horizontal, MemeDockGeometry.pageInset)
        .padding(.top, 2)
        .padding(.bottom, 12)
        .background(MemeDockPalette(scheme).canvas)
    }

    private var searchField: some View {
        let palette = MemeDockPalette(scheme)
        return HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(palette.secondary)
            TextField(L10n.text(.search), text: search)
                .textFieldStyle(.plain)
                .font(MemeDockTypography.body)
                .focused($searchFocused)
                .tint(palette.accent)
                .onExitCommand {
                    if browser.searchText.isEmpty {
                        searchFocused = false
                    } else {
                        browser.searchText = ""
                    }
                }
            if !browser.searchText.isEmpty {
                Button { browser.searchText = "" } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .foregroundStyle(palette.secondary)
                .help(L10n.text(.clearSearch))
            }
        }
        .padding(.horizontal, 12)
        .frame(height: MemeDockGeometry.controlHeight)
        .background(palette.input,
                    in: RoundedRectangle(cornerRadius: MemeDockGeometry.control))
        .overlay {
            RoundedRectangle(cornerRadius: MemeDockGeometry.control)
                .strokeBorder(searchFocused ? palette.text.opacity(0.3) : .clear, lineWidth: 1)
        }
        .animation(reduceMotion ? nil : MemeDockMotion.feedback, value: searchFocused)
    }

    private var sortLabel: String {
        switch browser.effectiveSort {
        case .recent: return L10n.text(.sortRecent)
        case .collectionOrder: return L10n.text(.sortCollectionOrder)
        case .lastUsed: return L10n.text(.sortLastUsed)
        }
    }

}

/// Subtle depth-and-glide transition between the MemeDock library and the
/// Meme Creator studio: Creator glides in from slightly below with a soft
/// settle while the library recedes gently into the background, and reverses
/// cleanly on return.
private struct WorkspaceDepthTransition: Transition {
    let isCreatorLayer: Bool

    func body(content: Content, phase: TransitionPhase) -> some View {
        let offsetY: CGFloat
        let scale: CGFloat
        if phase.isIdentity {
            offsetY = 0
            scale = 1
        } else if isCreatorLayer {
            offsetY = 18
            scale = phase == .willAppear ? 1.018 : 0.985
        } else {
            offsetY = -12
            scale = 0.975
        }

        return content
            .scaleEffect(scale)
            .offset(y: offsetY)
            .blur(radius: phase.isIdentity ? 0 : 3)
            .opacity(phase.isIdentity ? 1 : 0)
    }
}
