import Foundation
import GlassRemoteCore
import GlassRemoteServices
import Observation
import SwiftUI

private struct TorrentListColumnWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct TorrentListView: View {
    let model: RemoteAppModel
    let platformIntegration: any GlassPlatformIntegrating
    let records: [TorrentRecord]
    let drafts: [TorrentAddDraft]
    let structureRevision: Int
    let pendingRenameNames: [String: String]
    let pendingRenameOldNames: [String: String]
    @Binding var selection: String?
    let presentation: TorrentListPresentationModel
    let revealSelectionToken: UUID
    var resumeDraft: (TorrentAddDraft) -> Void = { _ in }
    var discardDraft: (TorrentAddDraft) -> Void = { _ in }
    var commitRename: (TorrentSummary, UUID, String) -> Void = { _, _, _ in }
    let remove: (TorrentSummary, UUID, Bool) -> Void
    let removeSelected: (Bool) -> Void
    var reportCompletionVisibility: @MainActor (Set<String>, UUID, Bool) -> Void = {
        GlassCompletionNotificationCenter.shared.setVisible($0, owner: $1, visible: $2)
    }

    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.glassSampleArtwork) private var sampleArtwork
    @AppearanceStorage("GlassList.lowercaseTitles") private var lowercaseTitles = false
    @AppearanceStorage("GlassList.paddingIsPermanent") private var paddingIsPermanent = false
    @AppearanceStorage("GlassList.leftPadding") private var leftPadding = UserDefaults.standard.object(forKey: "GlassList.sidePadding") as? Double ?? 18
    @AppearanceStorage("GlassList.rightPadding") private var rightPadding = UserDefaults.standard.object(forKey: "GlassList.sidePadding") as? Double ?? 18
    @AppearanceStorage("GlassList.itemVerticalPadding") private var itemVerticalPadding = 0.0
    @AppearanceStorage("GlassList.sectionSpacing") private var sectionSpacing = 16.0
    @AppearanceStorage("GlassList.initialPadding") private var initialPadding = 16.0
    @AppearanceStorage("GlassList.endPadding") private var endPadding = 68.0
    @AppearanceStorage("GlassList.headerBottomPadding") private var headerBottomPadding = 0.0
    @AppearanceStorage("GlassList.stateGap") private var stateGap = 8.0
    @AppearanceStorage("GlassList.loadingSort") private var loadingSort = "priority"
    @AppearanceStorage("GlassList.completedSort") private var completedSort = "lastDownloaded"
    private var sorting: TorrentListSorting {
        TorrentListSorting(loading: .init(rawValue: loadingSort) ?? .priority,
                           completed: .init(rawValue: completedSort) ?? .lastDownloaded)
    }
    @AppStorage("GlassList.grid") private var storedGrid = false
    @AppStorage("GlassList.density") private var storedDensityLevel = 1
    @AppStorage("GlassList.enableIconView") private var enableIconView = false
    @AppStorage("GlassList.enableCompactView") private var enableCompactView = false
    @State private var displayedPresentation: TorrentViewPresentation?
    @State private var viewport = TorrentListViewport()
    private var requestedPresentation: TorrentViewPresentation {
        .requested(grid: storedGrid, iconsEnabled: enableIconView, compactEnabled: enableCompactView, size: storedDensityLevel)
    }
    private var currentPresentation: TorrentViewPresentation { displayedPresentation ?? requestedPresentation }
    private var currentMode: TorrentViewMode { currentPresentation.mode }
    private var grid: Bool { currentMode == .icons }
    private var densityLevel: Int { currentPresentation.sizeLevel }
    private struct RetryFailure {
        let id: UUID
        let message: String
        let isRemote: Bool
    }
    @State private var retryFailure: RetryFailure?
    @State private var columnWidth: CGFloat = 0
    @AppearanceStorage("GlassList.headerFadeStrengthLight") private var headerFadeStrengthLight = UserDefaults.standard.object(forKey: "GlassList.headerFadeStrength") as? Double ?? 0.75
    @AppearanceStorage("GlassList.headerFadeStrengthDark") private var headerFadeStrengthDark = UserDefaults.standard.object(forKey: "GlassList.headerFadeStrength") as? Double ?? 0.75
    @AppearanceStorage("GlassList.headerFadeReach") private var headerFadeReach = 48.0
    @AppearanceStorage("GlassList.headerBackgroundIn") private var headerBackgroundIn = 0.22
    @AppearanceStorage("GlassList.headerBackgroundOut") private var headerBackgroundOut = 0.28
    @AppearanceStorage("GlassList.headerTitleIn") private var headerTitleIn = 0.18
    @AppearanceStorage("GlassList.headerTitleOut") private var headerTitleOut = 0.22
    @AppearanceStorage("GlassList.headerPushLead") private var headerPushLead = 0.0
    @AppearanceStorage("GlassList.headerFadeColorLight") private var headerFadeColorLight = "FFFFFF"
    @AppearanceStorage("GlassList.headerFadeColorDark") private var headerFadeColorDark = "0C0C0C"
    private var headerAppearance: TorrentHeaderAppearance {
        TorrentHeaderAppearance(strength: colorScheme == .dark ? headerFadeStrengthDark : headerFadeStrengthLight, reach: headerFadeReach,
            backgroundIn: headerBackgroundIn, backgroundOut: headerBackgroundOut,
            titleIn: headerTitleIn, titleOut: headerTitleOut, pushLead: headerPushLead,
            color: HeaderFadeColor.decode(colorScheme == .dark ? headerFadeColorDark : headerFadeColorLight))
    }
    @State private var reorderingIDs: Set<String> = []
    @State private var swipingRowID: String?
    @State private var searchPresented = false
    @State private var searchText = ""
    @State private var gridHasScrolled = false
    @State private var updateButtonVisible = false

    private var visibleRecords: [TorrentRecord] {
        guard !searchText.isEmpty else { return records }
        return records.filter { ($0.displayName ?? $0.summary.name).localizedStandardContains(searchText) }
    }
    @AppearanceStorage("GlassList.selectionEaseIn") private var selectionEaseIn = 0.25
    @AppearanceStorage("GlassList.selectionEaseOut") private var selectionEaseOut = 0.30
    @AppearanceStorage("GlassList.highlightWidth") private var highlightWidth = 0.0
    @AppearanceStorage("GlassList.highlightColorLight") private var highlightColorLight = "FFFFFF"
    @AppearanceStorage("GlassList.highlightColorDark") private var highlightColorDark = "1F1F1F"
    @AppearanceStorage("GlassList.selectedHDRWhiteLight") private var selectedHDRWhiteLight = UserDefaults.standard.object(forKey: "GlassList.selectedHDRWhite") as? Double ?? 0.0
    @AppearanceStorage("GlassList.selectedHDRWhiteDark") private var selectedHDRWhiteDark = 0.0
    @AppearanceStorage("GlassList.selectedHDRSoftness") private var selectedHDRSoftness = 0.0
    @AppearanceStorage("GlassList.selectedHDRSpread") private var selectedHDRSpread = 0.0
    @AppearanceStorage("GlassList.columnLightBrightness") private var columnLightBrightness = 0.955
    @AppearanceStorage("GlassList.columnDarkBrightness") private var columnDarkBrightness = 0.105
    @AppearanceStorage("GlassList.shadowTopStrength") private var shadowTopStrength = 0.12
    @AppearanceStorage("GlassList.shadowTopSoftness") private var shadowTopSoftness = 8.0
    @AppearanceStorage("GlassList.shadowTopLift") private var shadowTopLift = 4.0
    @AppearanceStorage("GlassList.shadowBottomStrength") private var shadowBottomStrength = 0.22
    @AppearanceStorage("GlassList.shadowBottomSoftness") private var shadowBottomSoftness = 12.0
    @AppearanceStorage("GlassList.shadowBottomLift") private var shadowBottomLift = 7.0

    private var shadowSettings: TorrentShadowSettings {
        TorrentShadowSettings(topStrength: shadowTopStrength, topSoftness: shadowTopSoftness, topLift: shadowTopLift, bottomStrength: shadowBottomStrength, bottomSoftness: shadowBottomSoftness, bottomLift: shadowBottomLift, easeIn: selectionEaseIn, easeOut: selectionEaseOut, hdrWhite: colorScheme == .dark ? selectedHDRWhiteDark : selectedHDRWhiteLight, hdrSoftness: selectedHDRSoftness, hdrSpread: selectedHDRSpread, isDark: colorScheme == .dark, highlightColorLight: highlightColorLight, highlightColorDark: highlightColorDark, increasedContrast: colorContrast == .increased, highlightWidth: highlightWidth)
    }
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorContrast
    @Environment(\.displayScale) private var displayScale

    private var cardGeometry: TorrentCardGeometry {
        let overflow = density.showsIcon && !grid ? TorrentIconPose.leadingOverflow : 0
        return TorrentCardGeometry(leading: leftPadding + 2 - overflow, trailing: rightPadding + 2)
    }

    private var listSurface: Color {
        Color(white: colorScheme == .dark ? columnDarkBrightness : columnLightBrightness)
    }

    private var density: TorrentRowDensity {
        currentMode == .compact ? .compact : .regular
    }
    private var listRowHeight: CGFloat {
        let configuredHeight = max(0, (currentMode == .compact ? 28 : densityLevel == 2 ? 76 : 60) + 2 * itemVerticalPadding)
        return max(density.showsIcon ? 48 : 28, configuredHeight)
    }

    var body: some View {
        let layout = presentation.layout
        let sections = layout.titledSections(lowercase: lowercaseTitles)
        let entries = layout.entries(lowercase: lowercaseTitles)
        let headerPositions = layout.headerIndices
        let columns = TorrentRowColumns(showsArtwork: density.showsIcon, compact: density == .compact, stateGap: CGFloat(stateGap))
        let separatorLeading = CGFloat(leftPadding) + columns.textLeading
        let separatorTrailing = CGFloat(rightPadding) + columns.textTrailing
        ScrollViewReader { scrollProxy in
            ZStack(alignment: .topLeading) {
            if grid {
                ScrollView {
                    LazyVStack(spacing: 12, pinnedViews: .sectionHeaders) {
                        ForEach(sections) { section in
                            Section {
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: densityLevel == 0 ? 112 : densityLevel == 2 ? 160 : 136))], spacing: 8) {
                                    ForEach(section.drafts) { draft in
                                        draftRow(for: draft, columns: columns)
                            .environment(\.torrentArtworkTransition, TorrentArtworkTransitionContext(owner: viewport.transition, id: draft.listID, mode: currentMode))
                                    }
                                    ForEach(section.rows) { row in
                                        liveRow(for: row).onTapGesture { selection = row.id }.id(row.id)
                                            .environment(\.torrentArtworkTransition, TorrentArtworkTransitionContext(owner: viewport.transition, id: row.id, mode: currentMode))
                                            .moveDisabled(rowIsAdding(row) || !rowUsesManualOrder(row))
                                            .onScrollVisibilityChange(threshold: 0.1) { visible in
                                                guard visible,
                                                      let index = layout.rowIndices[row.id] else { return }
                                                viewport.artwork.prefetchAround(index)
                                            }
                                    }.reorderable(collectionID: section.id)
                                }
                                .glassContentMargins()
                            } header: {
                                Text(section.title).font(.largeTitle.bold()).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8)
                                    .glassContentMargins()
                                    .background(alignment: .top) { TorrentGridHeaderMaterial() }
                            }
                        }
                    }
                    .glassNativeScrollerStyle()
                }.background(listSurface)
                .coordinateSpace(name: TorrentGridHeaderMaterial.coordinateSpace)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentOffset.y + geometry.contentInsets.top > 0
                } action: { _, value in gridHasScrolled = value }
                .environment(\.torrentGridHasScrolled, gridHasScrolled)
                .glassScrollEdges(.sectionTitles)
                .reorderContainer(for: TorrentListRowPresentation.self, in: String.self) { difference in
                    let destination: TorrentListReorderPlan.Destination
                    switch difference.destination.position {
                    case let .before(id): destination = .before(id)
                    case .end: destination = .end
                    }
                    applyNativeMove(sources: difference.sources, destination: destination)
                }
            } else {
            List(selection: $selection) {
                GlassNativeReorderableRows(items: entries, move: { offsets, destination in
                    let sources = offsets.compactMap { entries.indices.contains($0) ? entries[$0].id : nil }
                    let target: TorrentListReorderPlan.Destination = destination < entries.count
                        ? .before(entries[destination].id) : .end
                    applyNativeMove(sources: sources, destination: target)
                }) { entry in
                    VStack(alignment: .leading, spacing: 0) {
                    switch entry {
                    case let .header(section):
                        TorrentStickyTitle(title: section.title, id: section.id, rowIndex: (headerPositions[section.id] ?? 0), inset: leftPadding + 16, controller: viewport.headers)
                            .overlay(alignment: .trailing) {
                                if (headerPositions[section.id] ?? 0) == 0 {
                                    GlassPillButton(iconOnly: true) {
                                        GlassUpdateAvailability.shared.checkForUpdates()
                                    } label: {
                                        Image(systemName: "arrow.down")
                                    }
                                    .accessibilityLabel(glassText("Update"))
                                    .help(glassText("Update Glass"))
                                    .opacity(updateButtonVisible ? 1 : 0)
                                    .scaleEffect(updateButtonVisible ? 1 : 0.7)
                                    .allowsHitTesting(updateButtonVisible)
                                    .accessibilityHidden(!updateButtonVisible)
                                    .padding(.trailing, rightPadding + 16)
                                }
                            }
                            .modifier(TorrentInlineHeaderSpacing(isFirst: (headerPositions[section.id] ?? 0) == 0,
                                beforeFirst: initialPadding, betweenSections: sectionSpacing, belowHeader: headerBottomPadding))
                    case let .draft(draft):
                        draftRow(for: draft, columns: columns)
                            .environment(\.torrentArtworkTransition, TorrentArtworkTransitionContext(owner: viewport.transition, id: draft.listID, mode: currentMode))
                            .listRowBackground(Color.clear)
                            .focusEffectDisabled()
                            .accessibilityElement(children: .contain)
                            .moveDisabled(true)
                    case let .torrent(row):
                        liveRow(for: row)
                            .environment(\.torrentArtworkTransition, TorrentArtworkTransitionContext(owner: viewport.transition, id: row.id, mode: currentMode))
                            .listRowBackground(Color.clear)
                            .listItemTint(.monochrome)
                            .tag(row.id)
                            .focusEffectDisabled()
                            .accessibilityElement(children: .contain)
                            .moveDisabled(rowIsAdding(row))
                    }
                    }
                    .tag(entry.selectionTag)
                    .selectionDisabled({ if case .header = entry { return true }; return false }())
                    .moveDisabled({
                        if case let .torrent(row) = entry { return rowIsAdding(row) }
                        return true
                    }())
                    .listRowInsets(EdgeInsets(top: {
                        if case let .header(section) = entry, (headerPositions[section.id] ?? 0) != 0 {
                            return TorrentInspectorLayout.listEdgePadding / 2
                        }
                        return 0
                    }(), leading: 0, bottom: 0, trailing: 0))
                    // Apply separator ownership to the complete List entry;
                    // an AppKit-backed header label cannot inherit a default rule.
                    .modifier(GlassListRowSeparator(
                        visible: {
                            if case .header = entry { return false }
                            return layout.showsSeparator(after: entry.id, selection: selection)
                        }(),
                        leading: separatorLeading, trailing: separatorTrailing))
                }
                    .listRowBackground(Color.clear)
            }
            .environment(viewport.artwork.activity)
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(listSurface)
            .contentMargins(.horizontal, 0, for: .scrollContent)
            .contentMargins(.top, 0, for: .scrollContent)
            .contentMargins(.bottom, endPadding, for: .scrollContent)
            .background(GeometryReader { proxy in
                Color.clear.preference(
                    key: TorrentListColumnWidthKey.self,
                    value: proxy.size.width
                )
            })
            .environment(\.defaultMinListRowHeight, 0)
            .focusEffectDisabled()
            .glassScrollEdges(.sectionTitles)
            .ignoresSafeArea(.container, edges: .top)
            .safeAreaBar(edge: .top, spacing: 0) {
                TorrentHeaderSurface(controller: viewport.headers)
                    .frame(height: viewport.headers.titleHeight)
                    .allowsHitTesting(false)
            }
            .glassSwipeActionsContainer()
            .onChange(of: revealSelectionToken) { _, _ in
                revealAndScrollToTorrent(selection, using: scrollProxy)
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .background(listSurface)
            }
            }
            .background { TorrentViewModeLayoutBarrier(owner: viewport.transition, mode: currentMode,
                revision: viewport.transition.generation, contentIDs: Set(layout.nativeRowIDs.compactMap { $0 })) }
            .overlay { TorrentViewModeViewport(owner: viewport.transition).allowsHitTesting(false) }
            .onAppear { if displayedPresentation == nil { displayedPresentation = requestedPresentation } }
            .onChange(of: requestedPresentation) { _, presentation in
                viewport.prepare(presentation.mode, selection: selection, reduceMotion: accessibilityReduceMotion,
                                 layout: layout)
                var transaction = Transaction(); transaction.disablesAnimations = true
                withTransaction(transaction) { displayedPresentation = presentation }
            }
            .task(id: currentPresentation) {
                guard viewport.transition.pending else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                if let anchor = viewport.transition.scrollAnchor { scrollProxy.scrollTo(anchor, anchor: .top) }
                await Task.yield()
                guard !Task.isCancelled else { return }
                viewport.transition.didSubmitScrollRestoration()
            }
        }
        .alert(glassText("Couldn’t Add Torrent"), isPresented: Binding(
            get: { retryFailure != nil }, set: { if !$0 { retryFailure = nil } }
        ), presenting: retryFailure) { failure in
            Button(glassText("OK"), role: .cancel) {}
            if failure.isRemote && model.canDownloadTorrentAdditionLocally(failure.id) {
                Button(glassText("Download Locally")) {
                    Task {
                        let succeeded = await model.downloadTorrentAdditionLocally(failure.id)
                        if !succeeded { presentRetryFailure(failure.id) }
                    }
                }
            }
        } message: { failure in
            Text(failure.message)
        }
        .onAppear {
            presentation.setDrafts(drafts, animated: false, reduceMotion: accessibilityReduceMotion)
            viewport.headers.configure(layout, lowercase: lowercaseTitles, inset: leftPadding + 16)
        }
        .task {
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            withAnimation(GlassMotion.animation(.control, reduceMotion: accessibilityReduceMotion)) {
                updateButtonVisible = GlassUpdateAvailability.shared.isAvailable
            }
        }
        .onChange(of: GlassUpdateAvailability.shared.isAvailable) { _, available in
            withAnimation(GlassMotion.animation(.control, reduceMotion: accessibilityReduceMotion)) {
                updateButtonVisible = available
            }
        }
        .background {
            TorrentArtworkPrefetchObserver(entries: entries, localSourceID: model.localSourceID, preloader: viewport.artwork)
        }
        .onChange(of: lowercaseTitles) { _, _ in viewport.headers.configure(layout, lowercase: lowercaseTitles, inset: leftPadding + 16) }
        .onChange(of: drafts) { _, drafts in
            presentation.setDrafts(drafts, animated: true, reduceMotion: accessibilityReduceMotion)
            viewport.headers.configure(presentation.layout, lowercase: lowercaseTitles, inset: leftPadding + 16)
            reconcileSelection()
        }
        .onChange(of: leftPadding) { _, _ in viewport.headers.configure(layout, lowercase: lowercaseTitles, inset: leftPadding + 16) }
        .onChange(of: headerAppearance, initial: true) { _, appearance in viewport.headers.configureAppearance(appearance) }
        .onChange(of: entries.map(\.id)) { _, _ in
            viewport.selection.scheduleRefresh()
            viewport.headers.configure(layout, lowercase: lowercaseTitles, inset: leftPadding + 16)
        }
        .task(id: columnWidth) {
            guard !paddingIsPermanent, columnWidth > 0 else { return }
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            guard !Task.isCancelled else { return }
            // Preserve the gap of the former centered 480-point list exactly once.
            leftPadding = max(leftPadding, (columnWidth - 480) / 2)
            rightPadding = max(rightPadding, (columnWidth - 480) / 2)
            paddingIsPermanent = true
        }
        .onAppear {
            for (key, value) in [("GlassList.leftPadding", leftPadding), ("GlassList.rightPadding", rightPadding)] where UserDefaults.standard.object(forKey: key) == nil {
                UserDefaults.standard.set(value, forKey: key)
            }
            synchronizePresentation(animated: false)
        }
        .focusedSceneValue(\.glassMainListSearchPresented, $searchPresented)
        .focusedValue(\.glassSearchDestination, .mainList)
        .overlay(alignment: .bottomTrailing) {
            if searchPresented && !sampleArtwork {
                GlassFloatingDock {
                    GlassSearchPill(text: $searchText, isPresented: $searchPresented,
                        expandedWidth: 260, prompt: "Search Torrents", inspectorFocus: false)
                }.glassTransition(.notification)
            }
        }
        .onChange(of: sampleArtwork) { _, isSample in
            if isSample { searchPresented = false; searchText = "" }
        }
        .glassMotion(.control, value: searchPresented)
        // SwiftUI propagates key handlers into the hosted sticky titles.
        // Keep the library and its viewport out of their environment.
        .onKeyPress(.escape) { [shown = $searchPresented, text = $searchText] in
            guard shown.wrappedValue else { return .ignored }
            shown.wrappedValue = false
            text.wrappedValue = ""
            return .handled
        }
        .onDragSessionUpdated { session in
            switch session.phase {
            case .initial, .active:
                let dragged = Set(session.draggedItemIDs(for: String.self))
                if reorderingIDs != dragged, !dragged.isEmpty { GlassHaptics.perform(.drag) }
                if !dragged.isEmpty { viewport.transition.cancel() }
                reorderingIDs = dragged
                viewport.selection.setReordering(!reorderingIDs.isEmpty)
                TorrentInternalDragState.active = !reorderingIDs.isEmpty
            case .ended, .dataTransferCompleted:
                reorderingIDs = []
                TorrentInternalDragState.active = false
                viewport.selection.setReordering(false)
            @unknown default: break
            }
        }
        .onDisappear { reorderingIDs = []; viewport.close() }
        .onChange(of: grid) { _, value in if value { viewport.detachTable() } }
        .onChange(of: shadowSettings, initial: true) { _, settings in
            viewport.selection.configure(settings)
        }
        .onChange(of: cardGeometry, initial: true) { _, geometry in viewport.selection.configureGeometry(geometry) }
        .onChange(of: swipingRowID) { _, id in
            if id != nil { viewport.transition.cancel() }
            viewport.selection.setSwiping(id)
        }
        .onChange(of: TorrentSelectionTarget(id: selection, row: selection.flatMap { layout.rowIndices[$0] },
            rowCount: layout.nativeRowIDs.count), initial: true) { _, target in
            viewport.selection.setSelection(target)
        }
        .onChange(of: [listRowHeight, initialPadding, sectionSpacing, headerBottomPadding]) {
            viewport.selection.scheduleRefresh()
        }
        .onPreferenceChange(TorrentListColumnWidthKey.self) { width in
            columnWidth = width
        }
        .onChange(of: structureInput) { oldInput, newInput in
            let hasRowIdentityChanges = oldInput.recordIDs != newInput.recordIDs
                || oldInput.pendingRenameNames != newInput.pendingRenameNames
                || oldInput.unfinishedIDs != newInput.unfinishedIDs
                || oldInput.queuedIDs != newInput.queuedIDs
            synchronizePresentation(
                animated: hasRowIdentityChanges
            )
        }
        .onKeyPress(.delete, phases: [.down]) { [selected = $selection, weak presentation, removeSelected] keyPress in
            guard let id = selected.wrappedValue, presentation?.layout.rowIndices[id] != nil else { return .ignored }
            removeSelected(keyPress.modifiers.contains(.command))
            return .handled
        }
        .overlay {
            if records.isEmpty, drafts.isEmpty {
                emptyState
            }
        }
    }

    private func rowUsesManualOrder(_ row: TorrentListRowPresentation) -> Bool {
        let unfinished: Bool
        switch row.kind {
        case let .torrent(record, _): unfinished = record.isUnfinished
        case let .group(records, _, _): unfinished = records.contains { $0.isUnfinished }
        }
        return (unfinished ? sorting.loading : sorting.completed) == .transmission
    }

    private func rowIsAdding(_ row: TorrentListRowPresentation) -> Bool {
        switch row.kind {
        case let .torrent(record, _): record.isAdding
        case let .group(records, _, _): records.contains { $0.isAdding }
        }
    }

    private func applyNativeMove(sources: [String], destination: TorrentListReorderPlan.Destination) {
        guard let plan = TorrentListReorderPlan(sources: sources, destination: destination, rows: presentation.rows) else { return }
        // SwiftUI already animates the move. Update the presentation immediately,
        // then send the same move to the server without another drag animation.
        let movedRows = presentation.rows.filter { sources.contains($0.id) }
        presentation.applyNativeMove(plan.orderedRows)
        Task {
            // A deliberate drag chooses manual ordering for that section.
            // Otherwise the automatic sort would snap the row back on refresh.
            for row in movedRows {
                let unfinished: Bool
                switch row.kind {
                case let .torrent(record, _): unfinished = record.isUnfinished
                case let .group(records, _, _): unfinished = records.contains { $0.isUnfinished }
                }
                if unfinished { loadingSort = "transmission" } else { completedSort = "transmission" }
            }
            await model.reorder(plan.hashes, before: plan.beforeHashes, sourceID: plan.sourceID)
        }
    }

    private func draftRow(for draft: TorrentAddDraft, columns: TorrentRowColumns) -> some View {
        TorrentNativeSwipeRow(enabled: !grid, kind: .draft, remove: { _ in discardDraft(draft) },
            presentationChanged: { shown in
                let update = { swipingRowID = shown ? draft.listID : (swipingRowID == draft.listID ? nil : swipingRowID) }
                if accessibilityReduceMotion { update() } else { withAnimation(GlassMotion.replacement, update) }
            }) {
            TorrentDraftRow(model: model, draft: draft, grid: grid, rowHeight: listRowHeight,
                leadingPadding: 0, trailingPadding: 0, columns: columns,
                resume: { resumeDraft(draft) }, discard: { discardDraft(draft) }, select: { selection = draft.listID })
                .modifier(TorrentListRowChrome(isSelected: selection == draft.listID,
                    isReordering: false, isSwiping: swipingRowID == draft.listID, grid: grid,
                    rowHeight: listRowHeight, artworkOverflow: columns.showsArtwork && !grid ? TorrentIconPose.leadingOverflow : 0,
                    elevationController: viewport.selection, select: { selection = draft.listID }))
                .padding(.leading, grid ? 0 : leftPadding + TorrentRowColumns.horizontalInset)
                .padding(.trailing, grid ? 0 : rightPadding + TorrentRowColumns.horizontalInset)
        }
    }

    private func liveRow(for row: TorrentListRowPresentation) -> some View {
        TorrentListLiveRow(
            row: row,
            iconPosition: presentation.iconPositions[row.id] ?? 0,
            isSelected: selection == row.id,
            isReordering: reorderingIDs.contains(row.id),
            leftPadding: grid ? 0 : leftPadding,
            rightPadding: grid ? 0 : rightPadding,
            grid: grid,
            rowHeight: listRowHeight,
            folderMotion: viewport.folders,
            folderIDs: row.groupMemberIDs.map { Array($0.prefix(4)) } ?? [],
            folderID: presentation.movingFolderIDs.contains(row.id) ? row.id : nil,
            elevationController: viewport.selection,
            fileAction: { performFileAction(for: row, action: $0) },
            density: density,
            model: model,
            platformIntegration: platformIntegration,
            pendingOldName: row.torrentRecord.flatMap { pendingRenameOldNames[$0.id] },
            select: { selection = row.id },
            swipePresentationChanged: { visible in
                let update = { swipingRowID = visible ? row.id : (swipingRowID == row.id ? nil : swipingRowID) }
                if accessibilityReduceMotion { update() } else { withAnimation(GlassMotion.replacement, update) }
            },
            toggleGroupExpansion: { toggleAutoGroup(row) },
            commitRename: commitRename,
            remove: remove,
            toggleTransfers: { await toggleTransfers(for: row) }
        ).modifier(CompletionVisibility(keys: completionKeys(for: row), report: reportCompletionVisibility))

    }

    private func completionKeys(for row: TorrentListRowPresentation) -> Set<String> {
        switch row.kind {
        case let .torrent(record, _): return ["\(record.sourceID.uuidString):\(record.hashString)"]
        case let .group(records, _, _): return Set(records.map { "\($0.sourceID.uuidString):\($0.hashString)" })
        }
    }

    private func performFileAction(for row: TorrentListRowPresentation, action: TorrentFileActions.Action) {
        switch row.kind {
        case let .torrent(record, _): if record.isAdding { return }
        case let .group(records, _, _): if records.contains(where: { $0.isAdding }) { return }
        }
        let directory: String
        let path: String
        switch row.kind {
        case let .torrent(record, _):
            guard let downloadDirectory = record.summary.downloadDir else {
                TorrentFileActions.shared.showEmptyPreview(); return
            }
            directory = downloadDirectory
            let torrent = record.summary
            let details = model.readyTorrentDetails(forHashString: torrent.hashString, sourceID: row.sourceID, including: [.files])
            path = details?.files.first?.name.split(separator: "/").first.map(String.init) ?? torrent.name
        case let .group(records, _, _):
            guard let common = TorrentFileActions.groupDirectory(records.map(\.summary)) else {
                TorrentFileActions.shared.showEmptyPreview(); return
            }
            directory = common
            path = "."
        }
        Task {
            do { try await TorrentFileActions.shared.perform(action, sourceID: row.sourceID, directory: directory, path: path, isLocal: row.sourceID == model.localSourceID) }
            catch { model.errorMessage = error.localizedDescription }
        }
    }

    private var structureInput: TorrentListStructureInput {
        let visible = visibleRecords
        return TorrentListStructureInput(
            revision: structureRevision,
            recordIDs: visible.map(\.id),
            pendingRenameNames: pendingRenameNames,
            unfinishedIDs: visible.filter { $0.isUnfinished }.map(\.id),
            queuedIDs: TorrentListSection.queueCandidateIDs(in: visible),
            sorting: sorting, sortInputs: visible.map { sorting.input(for: $0) }
        )
    }

    private var selectedTorrent: TorrentSummary? {
        guard let selection else { return nil }
        return records.first { $0.id == selection && !$0.isAdding }?.summary
    }

    private func toggleAutoGroup(_ row: TorrentListRowPresentation) {
        viewport.transition.cancel()
        guard let memberIDs = row.groupMemberIDs else { return }
        // Selection and expansion begin in the same event; neither waits for the other's animation.
        selection = row.id
        if row.groupIsExpanded == true, let selection, memberIDs.contains(selection) {
            self.selection = row.id
        }
        if !grid && density.showsIcon {
            viewport.folders.prepare(groupID: row.id, members: memberIDs,
                expanding: row.groupIsExpanded != true, inset: leftPadding + 16,
                indices: presentation.layout.rowIndices, reduceMotion: accessibilityReduceMotion)
        }
        _ = presentation.toggleGroup(
            row.id,
            records: visibleRecords,
            pendingRenameNames: pendingRenameNames,
            reduceMotion: accessibilityReduceMotion
        )
        viewport.folders.animateAfterLayout(indices: presentation.layout.rowIndices,
            expectedRows: presentation.layout.nativeRowIDs.count)
        reconcileSelection()
    }

    private func synchronizePresentation(animated: Bool) {
        _ = presentation.synchronize(
            records: visibleRecords,
            pendingRenameNames: pendingRenameNames,
            animated: animated,
            reduceMotion: accessibilityReduceMotion,
            sorting: sorting
        )
        reconcileSelection()
    }

    private func reconcileSelection() {
        guard let selection else { return }
        if presentation.layout.rowIndices[selection] == nil { self.selection = nil }
    }

    private func revealAndScrollToTorrent(_ selectedID: String?, using scrollProxy: ScrollViewProxy) {
        guard let selectedID else { return }
        _ = presentation.revealTorrent(
            selectedID,
            records: visibleRecords,
            pendingRenameNames: pendingRenameNames,
            reduceMotion: accessibilityReduceMotion
        )
        reconcileSelection()
        guard selection == selectedID else { return }

        Task { @MainActor in
            await Task.yield()
            if accessibilityReduceMotion {
                scrollProxy.scrollTo(selectedID, anchor: .center)
            } else {
                withAnimation(GlassMotion.control) {
                    scrollProxy.scrollTo(selectedID, anchor: .center)
                }
            }
        }
    }

    private func toggleTransfers(for row: TorrentListRowPresentation) async -> Bool {
        GlassHaptics.perform(.playPause)
        switch row.kind {
        case let .torrent(record, _):
            if let id = record.additionID {
                let succeeded = await model.retryTorrentAddition(id)
                if !succeeded { presentRetryFailure(id) }
                return succeeded
            }
            let torrent = record.summary
            if torrent.canStopTransfer {
                return await model.stop(torrent, sourceID: record.sourceID)
            } else {
                return await model.start(torrent, sourceID: record.sourceID)
            }
        case let .group(records, _, _):
            return await toggleGroupTransfers(records.filter { !$0.isAdding })
        }
    }

    private func presentRetryFailure(_ id: UUID) {
        guard let record = model.allTorrentRecords.first(where: { $0.additionID == id }) else { return }
        retryFailure = RetryFailure(id: id,
            message: record.additionError ?? "Transmission RPC is unavailable. Check your connection and try again.",
            isRemote: record.sourceID != model.localSourceID)
        model.errorMessage = nil
    }

    private func isUnavailable(_ record: TorrentRecord) -> Bool {
        record.summary.hasStorageError
    }

    private func toggleGroupTransfers(_ records: [TorrentRecord]) async -> Bool {
        let liveTorrents = records.filter { $0.summary.id >= 0 }
        let unfinished = liveTorrents.filter { $0.summary.isUnfinished && !isUnavailable($0) }
        let transfers = unfinished.isEmpty ? liveTorrents : unfinished
        guard !transfers.isEmpty else { return false }
        if transfers.contains(where: { $0.summary.canStopTransfer }) {
            return await model.stop(transfers.filter { $0.summary.canStopTransfer }.map(\.summary), sourceID: transfers[0].sourceID)
        } else {
            return await model.start(transfers.map(\.summary), sourceID: transfers[0].sourceID)
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if records.isEmpty, model.sources.allSatisfy({ !$0.isLoading }) {
            VStack(spacing: 14) {
                Image(nsImage: NSImage(named: NSImage.applicationIconName) ?? NSImage())
                    .resizable().frame(width: 64, height: 64)
                Text(glassText("Drop torrents here")).font(.title3.weight(.semibold))
                Text(glassText("Torrent files or magnet links")).font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(28)
            .allowsHitTesting(false)
        }

    }
}

private struct TorrentListLiveRow: View {
    @State private var confirmsDataRequeue = false
    @State private var resolvedArtwork: (request: FolderRequest, input: TorrentThumbnailInput)?
    @Environment(\.glassSampleArtwork) private var sampleArtwork

    private struct FolderRequest: Equatable {
        let source: UUID
        let hash: String
        let name: String
        let directory: String
        let revision: Int
    }

    @Environment(TorrentScrollActivity.self) private var scrollActivity: TorrentScrollActivity?

    private var folderRequest: FolderRequest? {
        guard !sampleArtwork, grid || density.showsIcon, folderID == nil,
              let record = row.torrentRecord, !record.isAdding, record.isCompleted,
              let directory = record.summary.downloadDir, !record.hashString.isEmpty,
              !TorrentThumbnailInput.isPreviewableVideo(record.name), scrollActivity?.fast != true,
              record.sourceID == model.localSourceID || TorrentThumbnailService.shared.link(for: record.sourceID) != nil
        else { return nil }
        return FolderRequest(source: record.sourceID, hash: record.hashString, name: record.name,
                             directory: directory, revision: TorrentThumbnailService.shared.revision)
    }
    @State private var isSwiping = false
    @AppStorage("GlassList.showExtensions") private var showExtensions = false
    let row: TorrentListRowPresentation
    let iconPosition: Int
    let isSelected: Bool
    let isReordering: Bool
    let leftPadding: CGFloat
    let rightPadding: CGFloat
    let grid: Bool
    let rowHeight: CGFloat
    let folderMotion: TorrentFolderMotion
    let folderIDs: [String]
    let folderID: String?
    let elevationController: TorrentListElevationController
    let fileAction: (TorrentFileActions.Action) -> Void
    let density: TorrentRowDensity
    let model: RemoteAppModel
    let platformIntegration: any GlassPlatformIntegrating
    let pendingOldName: String?
    let select: () -> Void
    let swipePresentationChanged: (Bool) -> Void
    let toggleGroupExpansion: () -> Void
    let commitRename: (TorrentSummary, UUID, String) -> Void
    let remove: (TorrentSummary, UUID, Bool) -> Void
    let toggleTransfers: () async -> Bool

    private var artworkOverflow: CGFloat { density.showsIcon && !grid ? TorrentIconPose.leadingOverflow : 0 }

    var body: some View {
        if scrollActivity?.defersInteractions == true && !isSelected && !isSwiping && !isReordering
            && !confirmsDataRequeue && !isAdding && row.torrentRecord != nil && folderID == nil {
            rowContent(artwork: nil)
                .padding(.leading, leftPadding + TorrentRowColumns.horizontalInset)
                .padding(.trailing, rightPadding + TorrentRowColumns.horizontalInset)
        } else {
            interactiveRow
        }
    }

    private var interactiveRow: some View {
        let request = folderRequest
        let direct = row.torrentRecord.flatMap {
            TorrentThumbnailInput.movie($0.summary, sourceID: $0.sourceID, isLocal: $0.sourceID == model.localSourceID)
        }
        let artwork = direct ?? (resolvedArtwork?.request == request ? resolvedArtwork?.input : nil)
        return TorrentNativeSwipeRow(enabled: !grid, kind: row.torrentRecord?.isAdding == true ? .draft : .torrent, remove: removeRow, presentationChanged: { shown in
            guard !TorrentScrollActivity.deferredInteractions || isSwiping != shown else { return }
            isSwiping = shown
            swipePresentationChanged(shown)
        }) {
        rowContent(artwork: artwork)
        .background {
            if let request, let record = row.torrentRecord {
                Color.clear.allowsHitTesting(false).accessibilityHidden(true)
                    .task(id: request) {
                        let service = TorrentThumbnailService.shared
                        let torrent = record.summary
                        await service.resolveFileList(for: torrent, sourceID: request.source)
                        guard !Task.isCancelled, let input = service.thumbnailInput(for: torrent, sourceID: request.source,
                            isLocal: request.source == model.localSourceID) else { return }
                        resolvedArtwork = (request, input)
                    }
            }
        }
        .glassContextMenu(select: select) { contextMenuContent }
        .confirmationDialog(glassText("Delete downloaded data and keep the torrent in Queue?"),
                            isPresented: $confirmsDataRequeue, titleVisibility: .visible) {
            Button(glassText("Delete Data + Queue"), role: .destructive) {
                Task {
                    let records: [TorrentRecord]
                    switch row.kind {
                    case let .torrent(record, _): records = [record]
                    case let .group(members, _, _): records = members
                    }
                    for (sourceID, members) in Dictionary(grouping: records, by: \.sourceID) {
                        _ = await model.deleteDataAndQueue(members.map(\.summary), sourceID: sourceID)
                    }
                }
            }
            Button(glassText("Cancel"), role: .cancel) {}
        } message: {
            Text(glassText("Downloaded files will be deleted. The torrent will stay paused with its file choices and destination preserved. Transfer statistics reset."))
        }
        .padding(.leading, grid ? 0 : leftPadding + TorrentRowColumns.horizontalInset)
        .padding(.trailing, grid ? 0 : rightPadding + TorrentRowColumns.horizontalInset)
        }
    }


    private func rowContent(artwork: TorrentThumbnailInput?) -> some View {
        TorrentRowView(
            torrent: summary,
            showsExtensions: showExtensions,
            density: density,
            grid: grid,
            folderMotion: folderMotion,
            folderIDs: folderIDs,
            folderID: folderID,
            iconPosition: iconPosition,
            torrentGroupLandingID: row.id,
            groupIsExpanded: row.groupIsExpanded,
            groupCount: row.groupCount,
            toggleGroupExpansion: toggleGroupExpansion,
            isSelected: isSelected,
            select: select,
            allowsInlineRename: allowsInlineRename,
            commitInlineRename: { commitRename(summary, row.sourceID, $0) },
            pendingOldName: pendingOldName,
            isAdding: isAdding,
            additionPhase: row.torrentRecord?.additionPhase,
            additionError: row.torrentRecord?.additionError,
            additionAccepted: row.torrentRecord?.additionAccepted ?? false,
            shareUnavailable: shareUnavailable,
            locateData: locateDataAction,
            thumbnailInput: artwork,
            fileAction: fileAction,
            toggleTransfer: toggleTransfers
        )
        .equatable()
        .modifier(TorrentListRowChrome(isSelected: isSelected, isReordering: isReordering,
            isSwiping: isSwiping, grid: grid, rowHeight: rowHeight, artworkOverflow: artworkOverflow,
            elevationController: elevationController, select: select))
    }

    @ViewBuilder
    var contextMenuContent: some View {
        if let record = row.torrentRecord, record.additionID != nil {
            if record.additionPhase == .failed {
                Button(glassText("Retry")) { Task { _ = await toggleTransfers() } }
            }
            TorrentRemovalActions(kind: record.additionAccepted ? .torrent : .draft, remove: removeRow)
        } else {
            TorrentInfoMenuRow(title: "Added", value: addedDateValue)
            if let locateDataAction {
                Button(glassText(summary.renameConflict == nil ? "Locate Existing Folder…" : "Resolve Folder Conflict…"), action: locateDataAction)
            }
            TorrentRemovalActions(remove: removeRow, deleteDataAndQueue: { confirmsDataRequeue = true })
        }
    }

    private var addedDateValue: String {
        let dates: [Int]
        switch row.kind {
        case let .torrent(record, _):
            dates = [record.summary.addedDate].compactMap { $0 }.filter { $0 > 0 }
        case let .group(records, _, _):
            dates = records.compactMap { $0.summary.addedDate }.filter { $0 > 0 }
        }
        guard let first = dates.min(), let last = dates.max() else { return glassText("Unavailable") }
        let firstDate = formatTimestamp(first)
        return first == last ? firstDate : "\(firstDate) – \(formatTimestamp(last))"
    }

    private func removeRow(deleteData: Bool) {
        switch row.kind {
        case let .torrent(record, _): remove(record.summary, record.sourceID, deleteData)
        case let .group(records, _, _):
            for record in records { remove(record.summary, record.sourceID, deleteData) }
        }
    }

    private var summary: TorrentSummary {
        switch row.kind {
        case let .torrent(record, displayName):
            return displayName.map { record.summary.renamedForPresentation(to: $0) } ?? record.summary
        case let .group(records, displayName, _):
            return TorrentNameSequenceGroup(
                id: row.id,
                displayName: displayName,
                torrents: records.filter { !$0.isAdding }.map(\.summary)
            ).summary
        }
    }

    private var isAdding: Bool {
        switch row.kind {
        case let .torrent(record, _): return record.isAdding
        case .group: return false
        }
    }

    private var locateDataAction: (() -> Void)? {
        guard row.sourceID == model.localSourceID, let record = row.torrentRecord,
              record.summary.renameConflict != nil || (record.summary.fileCount ?? 0) > 1 else { return nil }
        if let conflict = record.summary.renameConflict {
            let conflictedTorrent = record.summary
            return {
                Task {
                    if await platformIntegration.confirmFolderConflict(conflict) {
                        _ = await model.resolveRenameConflict(conflictedTorrent, sourceID: row.sourceID)
                    }
                }
            }
        }
        return { chooseExistingData() }
    }

    private func chooseExistingData() {
        Task {
            do {
                if let folder = try await platformIntegration.chooseLocalDownloadDirectory(startingAt: summary.downloadDir) {
                    _ = await model.locateData(summary, at: folder, sourceID: row.sourceID)
                }
            } catch { model.errorMessage = error.localizedDescription }
        }
    }

    private var shareUnavailable: Bool {
        func isUnavailable(_ record: TorrentRecord) -> Bool {
            if record.isAdding { return false }
            // Finder mount reachability affects previews/reveal, not Transmission RPC.
            return record.summary.hasStorageError
        }
        switch row.kind {
        case let .torrent(record, _):
            return isUnavailable(record)
        case let .group(members, _, _):
            return !members.isEmpty && members.allSatisfy(isUnavailable)
        }
    }

    private var allowsInlineRename: Bool {
        guard !isAdding else { return false }
        if case .torrent = row.kind { return true }
        return false
    }
}

extension TorrentSummary {
    func renamedForPresentation(to name: String) -> TorrentSummary {
        TorrentSummary(
            id: id,
            hashString: hashString,
            name: name,
            status: status,
            percentDone: percentDone,
            metadataPercentComplete: metadataPercentComplete,
            rateDownload: rateDownload,
            rateUpload: rateUpload,
            sizeWhenDone: sizeWhenDone,
            leftUntilDone: leftUntilDone,
            eta: eta,
            uploadRatio: uploadRatio,
            peersConnected: peersConnected,
            downloadDir: downloadDir,
            bandwidthPriority: bandwidthPriority,
            queuePosition: queuePosition,
            fileCount: fileCount,
            addedDate: addedDate,
            error: error,
            errorString: errorString,
            doneDate: doneDate,
            renameConflict: renameConflict
        )
    }
}

/// Keep only stable record references here. Reading every summary would rebuild the
/// entire prefetch array on each progress change, even far outside the viewport.
private struct TorrentArtworkPrefetchObserver: View {
    let entries: [TorrentListEntry]
    let localSourceID: UUID
    let preloader: TorrentArtworkPreloader

    var body: some View {
        let inputs = entries.map { entry -> TorrentArtworkPreloader.Source? in
            guard case let .torrent(row) = entry, let record = row.torrentRecord else { return nil }
            return TorrentArtworkPreloader.Source(record: record, isLocal: record.sourceID == localSourceID)
        }
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: inputs, initial: true) { _, inputs in preloader.setInputs(inputs) }
    }
}
