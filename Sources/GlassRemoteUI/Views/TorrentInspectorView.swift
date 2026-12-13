import GlassRemoteCore
import GlassRemoteServices
import SwiftUI

struct TorrentInspectorView: View {
    let model: RemoteAppModel
    let platformIntegration: any GlassPlatformIntegrating
    let sourceID: UUID
    let selectedRecord: TorrentRecord?
    let selectedTorrentGroup: TorrentNameSequenceGroup?
    var isVisible = true
    @State private var fileSearchText = ""
    @State private var snapshot: TorrentInspectorSnapshot?
    @State private var editSession = TorrentFileEditSession()
    @State private var groupDetailsError: String?
    @State private var snapshots = TorrentInspectorHistory()
    @State private var waitingExpired = false
    @AppearanceStorage("GlassInspector.blurEnabled") private var blurEnabled = false
    @AppearanceStorage("GlassInspector.blurRadius") private var blurRadius = 6.0
    @AppearanceStorage("GlassInspector.blurEaseIn") private var blurEaseIn = 0.25
    @AppearanceStorage("GlassInspector.blurEaseOut") private var blurEaseOut = 0.35
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var selectedTorrentHash: String? { selectedRecord?.hashString }
    private var requestKey: String { sourceID.uuidString + ":" + (selectionKey ?? "none") }
    private var waitingRequestID: String {
        requestKey + ":" + (selectedTorrentGroup?.torrents.map(\.hashString).sorted().joined(separator: ",") ?? "")
    }
    private func isWaiting(for displayed: TorrentInspectorSnapshot?) -> Bool {
        selectionKey != nil && (displayed?.sourceID != sourceID || displayed?.selectionKey != selectionKey)
    }

    private func presentation(waiting: Bool) -> TorrentInspectorWaitingPresentation {
        guard waiting && waitingExpired else { return .hidden }
        return TorrentInspectorWaitingPresentation.resolve(
            isWaiting: waiting, didWait: waitingExpired, hasError: selectionError != nil,
            shareName: TorrentDownloadLocation.shareName(
                link: TorrentThumbnailService.shared.link(for: sourceID),
                fallback: model.sourceName(for: sourceID)
            )
        )
    }

    private var selectionKey: String? {
        selectedTorrentGroup.map { "group:" + $0.id } ?? selectedTorrentHash.map { "torrent:" + $0 }
    }

    private var readyDetails: TorrentDetails? {
        guard selectedTorrentGroup == nil, let selectedTorrentHash else { return nil }
        return model.readyTorrentDetails(forHashString: selectedTorrentHash, sourceID: sourceID, including: [.files])
    }

    private var displaySnapshot: TorrentInspectorSnapshot? {
        guard let snapshot else { return nil }
        guard let group = selectedTorrentGroup, snapshot.group?.id == group.id else { return snapshot }
        // Group IDs outlive their membership. Never resurrect seasons that a
        // fresh list has removed just because an older inspector was cached.
        return snapshot.projected(onto: group)
    }

    @ViewBuilder
    private func selectionContent(_ displayed: TorrentInspectorSnapshot?, waiting: Bool,
                                  status: TorrentInspectorWaitingPresentation) -> some View {
        if case let .connectionFailure(shareName) = status {
            connectionFailureView(shareName: shareName)
        } else if let displayed, !waiting || (blurEnabled && blurRadius > 0 && !reduceMotion) {
            let current = displayed.sourceID == sourceID && displayed.selectionKey == selectionKey
            let single = current ? selectedRecord?.summary : displayed.details?.summaryFallback
            let members = displayed.group?.torrents ?? single.map { [$0] } ?? []
            TorrentInspectorContent(model: model, platformIntegration: platformIntegration, snapshot: displayed,
                members: members, fileSearchText: $fileSearchText, editSession: editSession,
                commandsEnabled: isVisible && current,
                onApply: { wanted in Task { await applyFileEdits(selectionWanted: wanted) } })
                .allowsHitTesting(current)
                .accessibilityHidden(!current)
                .blur(radius: waiting ? max(0, blurRadius) : 0)
        } else {
            Color.clear.accessibilityHidden(true)
        }
    }

    private var pendingContent: some View {
        let members = selectedTorrentGroup?.torrents ?? selectedRecord.map { [$0.summary] } ?? []
        return TorrentInspectorContent(model: model, platformIntegration: platformIntegration,
            snapshot: TorrentInspectorSnapshot(sourceID: sourceID, group: selectedTorrentGroup),
            members: members, fileSearchText: .constant(""), editSession: editSession,
            commandsEnabled: false, onApply: { _ in })
            .allowsHitTesting(false)
    }

    var body: some View {
        let displayed = displaySnapshot
        let waiting = isWaiting(for: displayed)
        let status = presentation(waiting: waiting)
        selectionContent(displayed, waiting: waiting, status: status)
        .overlay {
            if waiting && !status.isFailure {
                pendingContent
                    .id(requestKey)
                    .overlay {
                        if status == .loading {
                            GlassActivityIndicator(label: LocalizedStringKey(glassText("Loading torrent details")), presentation: .alreadyDelayed)
                                .allowsHitTesting(false)
                        }
                    }
            }
        }
        .animation(GlassMotion.inspectorBlur(enabled: blurEnabled, waiting: waiting, easeIn: blurEaseIn, easeOut: blurEaseOut, reduceMotion: reduceMotion), value: waiting)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea(.container, edges: .top)
        .onChange(of: snapshot?.selectionKey) { _, _ in editSession.reset() }
        .task(id: detailLoadInput) {
            guard isVisible, selectedTorrentGroup == nil, let selectedTorrentHash,
                  !model.isLoadingTorrentDetails,
                  model.selectedTorrentDetails?.hashString == selectedTorrentHash else { return }
            model.setVisibleTorrentDetailSections([.files], forHashString: selectedTorrentHash, sourceID: sourceID)
            await model.loadDetailSection(.files, forHashString: selectedTorrentHash, sourceID: sourceID)
        }
        .task(id: isVisible) {
            guard selectedTorrentGroup == nil, let selectedTorrentHash else { return }
            model.setVisibleTorrentDetailSections(isVisible ? [.files] : [], forHashString: selectedTorrentHash, sourceID: sourceID)
            if isVisible { await model.loadDetailSection(.files, forHashString: selectedTorrentHash, sourceID: sourceID) }
        }
        .onChange(of: requestKey, initial: true) { _, key in
            waitingExpired = false
            if let cached = snapshots.lookup(key) { snapshot = cached }
        }
        .onChange(of: readyDetails, initial: true) { _, details in
            guard let details, model.torrentDetailSectionErrors[.files] == nil else { return }
            confirmFileEdits(details)
            present(TorrentInspectorSnapshot(sourceID: sourceID, details: details, filesError: model.torrentDetailSectionErrors[.files]))
        }
        .task(id: groupDetailLoadInput) {
            groupDetailsError = nil
            guard isVisible, model.isApplicationActive, let group = selectedTorrentGroup else { return }
            // Live summary changes update the progress labels, not the lifetime
            // of this request. Fetch file telemetry on a deliberate cadence.
            while !Task.isCancelled {
                do {
                    let details = try await model.fetchDetails(for: group.torrents, including: [.files], sourceID: sourceID)
                    guard !Task.isCancelled else { return }
                    for detail in details { confirmFileEdits(detail) }
                    groupDetailsError = nil
                    let byHash = Dictionary(uniqueKeysWithValues: details.map { ($0.hashString, $0) })
                    if snapshot?.sourceID != sourceID || snapshot?.group?.id != group.id
                        || snapshot?.group?.displayName != group.displayName || snapshot?.groupDetails != byHash {
                        if group.torrents.allSatisfy({ byHash[$0.hashString] != nil }) {
                            present(TorrentInspectorSnapshot(sourceID: sourceID, group: group, groupDetails: byHash))
                        }
                    }
                } catch {
                    guard !Task.isCancelled, !(error is CancellationError) else { return }
                    groupDetailsError = error.localizedDescription
                    // Keep the last complete content while the selected item is unavailable.
                }
                do { try await Task.sleep(for: model.currentAutoRefreshInterval) }
                catch { return }
            }
        }
        .task(id: waitingRequestID) {
            waitingExpired = false
            if selectionKey == nil {
                // Ignore the brief deselection produced by a native row change.
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard !Task.isCancelled else { return }
                fileSearchText = ""
                snapshot = nil
            } else {
                do { try await Task.sleep(for: GlassLoadingFeedback.delay) } catch { return }
                guard !Task.isCancelled, isWaiting(for: displaySnapshot) else { return }
                waitingExpired = true
            }
        }
        .onDisappear { fileSearchText = "" }
    }

    private func present(_ next: TorrentInspectorSnapshot) {
        guard next.sourceID == sourceID, next.selectionKey == selectionKey else { return }
        snapshots.insert(next, for: requestKey)
        snapshot = next
        waitingExpired = false
    }

    private func applyFileEdits(selectionWanted: Bool? = nil) async {
        guard !editSession.isApplying, let snapshot = displaySnapshot, snapshot.selectionKey == selectionKey else { return }
        let appliedSelection = editSession.selections
        let changes: [String: [Int: Bool]]
        if let selectionWanted {
            changes = editSession.selections.mapValues { indices in
                Dictionary(uniqueKeysWithValues: indices.map { ($0, selectionWanted) })
            }
        } else { changes = editSession.wanted }
        let details = snapshot.details.map { [$0] } ?? Array(snapshot.groupDetails.values)
        editSession.isApplying = true
        defer { editSession.isApplying = false }
        for detail in details {
            guard let pending = changes[detail.hashString] else { continue }
            for value in [true, false] {
                let indices = pending.filter { $0.value == value && !TorrentFileCompletion.isComplete(detail, index: $0.key) }.map(\.key)
                guard !indices.isEmpty else { continue }
                await model.setFileWanted(detail.summaryFallback, fileIndices: indices, wanted: value, sourceID: snapshot.sourceID)
                guard model.errorMessage == nil else { return }
                guard snapshot.selectionKey == selectionKey else { return }
                for index in indices where editSession.wanted[detail.hashString]?[index] == value {
                    editSession.wanted[detail.hashString]?[index] = nil
                }
            }
        }
        if selectionWanted != nil, snapshot.selectionKey == selectionKey {
            for (hash, indices) in appliedSelection {
                editSession.selections[hash]?.subtract(indices)
            }
        }
    }

    private func confirmFileEdits(_ details: TorrentDetails) {
        let values = Dictionary(uniqueKeysWithValues: details.fileStats.enumerated().compactMap { index, stats in
            stats.wanted.map { (index, $0) }
        })
        editSession.confirm(values, for: details.hashString)
        for index in details.files.indices where TorrentFileCompletion.isComplete(details, index: index) {
            editSession.wanted[details.hashString]?[index] = nil
            editSession.selections[details.hashString]?.remove(index)
        }
    }

    private var selectionError: String? {
        selectedTorrentGroup == nil ? model.torrentDetailsError : groupDetailsError
    }

    private func connectionFailureView(shareName: String) -> some View {
        ContentUnavailableView {
            Label(glassText("cant connect to \(shareName)"), systemImage: "exclamationmark.triangle")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var detailLoadInput: TorrentInspectorDetailLoadInput {
        TorrentInspectorDetailLoadInput(sourceID: sourceID, hashString: selectedTorrentHash,
            detailsHash: model.selectedTorrentDetails?.hashString, isLoading: model.isLoadingTorrentDetails)
    }

    private var groupDetailLoadInput: TorrentGroupInspectorLoadInput {
        TorrentGroupInspectorLoadInput(sourceID: sourceID, group: selectedTorrentGroup,
            revision: model.fileMutationRevision, isActive: model.isApplicationActive && isVisible)
    }
}

struct TorrentInspectorSnapshot {
    let sourceID: UUID
    var details: TorrentDetails? = nil
    var filesError: String? = nil
    var group: TorrentNameSequenceGroup? = nil
    var groupDetails: [String: TorrentDetails] = [:]

    func projected(onto currentGroup: TorrentNameSequenceGroup) -> Self? {
        let members = Set(currentGroup.torrents.map(\.hashString))
        let currentDetails = groupDetails.filter { members.contains($0.key) }
        guard members.allSatisfy({ currentDetails[$0] != nil }) else { return nil }
        return Self(sourceID: sourceID, group: currentGroup, groupDetails: currentDetails)
    }

    var selectionKey: String {
        if let group { return "group:" + group.id }
        return "torrent:" + (details?.hashString ?? "")
    }
}

enum TorrentInspectorWaitingPresentation: Equatable {
    case hidden
    case loading
    case connectionFailure(shareName: String)

    static func resolve(isWaiting: Bool, didWait: Bool, hasError: Bool, shareName: String) -> Self {
        guard isWaiting, didWait else { return .hidden }
        return hasError ? .connectionFailure(shareName: shareName) : .loading
    }

    var shareName: String? {
        guard case let .connectionFailure(name) = self else { return nil }
        return name
    }

    var isFailure: Bool { shareName != nil }
}

private struct TorrentInspectorContent: View {
    let model: RemoteAppModel
    let platformIntegration: any GlassPlatformIntegrating
    let snapshot: TorrentInspectorSnapshot
    let members: [TorrentSummary]
    @State private var sizeColumn = TorrentSizeColumn()
    @Binding var fileSearchText: String
    let editSession: TorrentFileEditSession
    let commandsEnabled: Bool
    let onApply: (Bool?) -> Void
    @AppearanceStorage("GlassInspector.permanentSearch") private var permanentSearch = true
    @State private var searchPresented = false
    @State private var keyboardPreviewGeneration = 0
    @FocusState private var searchFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let fileLayout = TorrentFileListLayout.shared
    private var sourceID: UUID { snapshot.sourceID }
    private var groupDetails: [String: TorrentDetails] { snapshot.groupDetails }

    private func thumbnailInput(for entry: TorrentFileBrowserEntry, details: TorrentDetails) -> TorrentThumbnailInput? {
        guard let directory = details.downloadDir,
              TorrentThumbnailInput.isPreviewableVideo(entry.originalPath) else { return nil }
        return TorrentThumbnailInput(sourceID: sourceID, hashString: details.hashString,
            downloadDirectory: directory, filePath: entry.originalPath, length: entry.size,
            isComplete: entry.completedBytes >= entry.size, isLocal: sourceID == model.localSourceID)
    }

    private var selectedDetails: [TorrentDetails] {
        if let group = snapshot.group { return group.torrents.compactMap { groupDetails[$0.hashString] } }
        return snapshot.details.map { [$0] } ?? []
    }

    var body: some View {
        Group {
            if awaitingFiles, let first = members.first {
                TorrentSingleFilePreview.pending(first, sourceID: sourceID, isLocal: sourceID == model.localSourceID,
                                                 grouped: snapshot.group != nil)
                    .accessibilityLabel(Text(verbatim: snapshot.group?.displayName ?? first.name))
            } else if let details = snapshot.details, snapshot.group == nil,
               details.files.count == 1, let entry = fileEntries(for: details).first {
                    TorrentSingleFilePreview(name: entry.displayName, size: entry.size, input: thumbnailInput(for: entry, details: details), onOpen: entry.isComplete ? {
                        let row = TorrentFileTreeRow(id: entry.originalPath, name: entry.displayName, depth: 0, indices: [entry.index], size: entry.size, entry: entry)
                        performFileAction(row, details: details, action: .open)
                    } : nil)
                .focusedSceneValue(\.glassInspectorQuickLookAction, singleFileQuickLookAction(entry, details: details))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                filesScrollView
            }
        }
        .glassFloatingChrome(top: { topDock }, bottom: { bottomDock })
        .glassMotion(.control, value: snapshot.selectionKey)
        .glassMotion(.control, value: allCompleted)
        .focusedSceneValue(\.glassInspectorSearchPresented, commandsEnabled ? $searchPresented : nil)
        .onChange(of: supportsSearch) { _, supported in
            if !supported { searchPresented = false; fileSearchText = "" }
        }
        .onChange(of: snapshot.selectionKey) { _, _ in keyboardPreviewGeneration += 1 }
        .onChange(of: commandsEnabled) { _, _ in keyboardPreviewGeneration += 1 }
        .onDisappear { keyboardPreviewGeneration += 1 }
        .onChange(of: searchPresented) { _, presented in
            searchFocused = presented
            if !presented { fileSearchText = "" }
        }
    }

    private var filesScrollView: some View {
        let widest = sizeColumn.widest(selectedDetails.flatMap { $0.files.map(\.length) })
        return ScrollViewReader { scroll in
        GlassChromeScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Color.clear.frame(height: 0).id("inspector-top")
                if let group = snapshot.group {
                    ForEach(group.torrents, id: \.hashString) { torrent in
                        if let details = groupDetails[torrent.hashString] {
                            Section {
                                filesBrowser(details, widest: widest, showsControls: false)
                                    .padding(.bottom, 16)
                            } header: {
                                HStack {
                                    Text(groupMemberName(torrent, group: group)).textCase(nil).font(.subheadline.weight(.semibold))
                                    Spacer()
                                    Text(formatPercent(torrent.percentDone)).font(.caption).foregroundStyle(.secondary)
                                }
                                .padding(.leading, fileLayout.textLeadingInset(hierarchical:
                                    hasHierarchy(details)))
                                .padding(.horizontal, fileLayout.selectionInterior)
                                .glassContentMargins()
                                .padding(.vertical, 8)
                                .frame(maxWidth: .infinity)
                                .glassTextStyle()
                                .zIndex(1)
                            }
                        }
                    }
                    if groupDetails.isEmpty {
                        if let error = snapshot.filesError { detailErrorView(error) }
                        else { GlassActivityIndicator(label: "Loading files") }
                    }
                } else if let details = snapshot.details {
                    if let error = snapshot.filesError, details.files.isEmpty { detailErrorView(error) }
                    else { filesBrowser(details, widest: widest, showsControls: false) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 20)
        }
        .onChange(of: snapshot.selectionKey) { _, _ in
            withAnimation(GlassMotion.animation(.control, reduceMotion: reduceMotion)) {
                scroll.scrollTo("inspector-top", anchor: .top)
            }
        }
        }
    }

    @Namespace private var footerGlassNamespace

    private var topDock: some View {
            HStack(alignment: .center, spacing: 8) {
                if let first = members.first {
                    TorrentDownloadLocationView(directory: first.downloadDir, itemPath: selectedDetails.first?.files.first?.name ?? first.name,
                        sourceID: sourceID, isLocal: sourceID == model.localSourceID,
                        localName: model.localSourceName, serverName: model.sourceName(for: sourceID),
                        availableBytes: model.serverFreeSpace[sourceID]?.availableBytes,
                        torrentErrors: snapshot.group.map { group in
                            TorrentNameSequenceGroup(id: group.id, displayName: group.displayName, torrents: members).locationErrors
                        } ?? members.compactMap { $0.errorString }.filter { !$0.isEmpty },
                        platformIntegration: platformIntegration, glassPills: true, showsCapacity: false)
                }
                Spacer(minLength: 8)
                if permanentSearch && supportsSearch && !allCompleted {
                    TorrentInspectorProgressView(progress: TorrentInspectorProgress(torrents: members))
                        .modifier(InspectorGlassPill())
                        .glassTransition()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var awaitingFiles: Bool { snapshot.details == nil && snapshot.groupDetails.isEmpty && snapshot.filesError == nil }
    private var supportsSearch: Bool { !awaitingFiles && (snapshot.group != nil || (snapshot.details?.files.count ?? 0) > 1) }

    private var allCompleted: Bool { !members.isEmpty && members.allSatisfy(\.isCompleted) }

    private var footerHeight: CGFloat { InspectorGlassPill.height + 38 }

    private var bottomDock: some View {
            HStack(spacing: 8) {
                if !awaitingFiles && editSession.hasSelection {
                    GlassPillButton { onApply(true) } label: { Text(glassText("Download")).frame(maxWidth: .infinity) }
                        .glassEffectID("primary", in: footerGlassNamespace)
                        .glassEffectTransition(.matchedGeometry)
                    GlassPillButton(tint: .red) { onApply(false) } label: { Text(glassText("Skip")).frame(maxWidth: .infinity) }
                        .tint(.red)
                        .glassEffectID("secondary", in: footerGlassNamespace)
                        .glassEffectTransition(.matchedGeometry)
                } else if !awaitingFiles && editSession.hasChanges {
                    GlassPillButton { onApply(nil) } label: { Text(glassText("Apply")).frame(maxWidth: .infinity) }
                } else {
                    if !allCompleted && (!permanentSearch || !supportsSearch) && (!searchPresented || !supportsSearch) {
                        TorrentInspectorProgressView(progress: TorrentInspectorProgress(torrents: members))
                            .modifier(InspectorGlassPill())
                            .glassEffectID("primary", in: footerGlassNamespace)
                            .glassEffectTransition(.matchedGeometry)
                            .glassTransition(.leading)
                    }
                    if supportsSearch {
                        GlassSearchPill(text: $fileSearchText, isPresented: $searchPresented, transitionNamespace: footerGlassNamespace, transitionID: searchPresented || permanentSearch ? "primary" : "secondary", permanentlyExpanded: permanentSearch || allCompleted)
                            .glassTransition(.trailing)
                    }
                }
            }
            .controlSize(.large)

            .glassMotion(.control, value: searchPresented)
            .glassMotion(.control, value: editSession.hasSelection)
            .glassMotion(.replacement, value: editSession.hasChanges)
            .glassMotion(.control, value: allCompleted)
    }

    private func selectAllFiles() {
        for details in selectedDetails {
            editSession.selections[details.hashString] = Set(fileEntries(for: details).filter {
                !$0.isComplete && (fileSearchText.isEmpty || $0.displayName.localizedCaseInsensitiveContains(fileSearchText) || $0.originalPath.localizedCaseInsensitiveContains(fileSearchText))
            }.map(\.index))
        }
    }

    private func filesBrowser(_ details: TorrentDetails, widest: String, showsControls: Bool = true) -> some View {
        TorrentFilesBrowser(
            entries: fileEntries(for: details),
            searchText: $fileSearchText,
            onSetWanted: { index, wanted in setFileWanted(in: details, index: index, wanted: wanted) },
            onSetPriority: { index, priority in setFilePriority(in: details, index: index, priority: priority) },
            onSetAllWanted: { wanted in setAllFiles(in: details, wanted: wanted) },
            onFileAction: { row, action in performFileAction(row, details: details, action: action) },
            onKeyboardQuickLook: { row, originatingWindow, browserEligibility in
                guard let entry = row.entry else { return }
                previewFileFromKeyboard(entry, details: details, originatingWindow: originatingWindow,
                    browserEligibility: browserEligibility)
            },
            keyboardContext: .inspectorQuickLook,
            keyboardCommandsEnabled: commandsEnabled,
            showsControls: showsControls,
            isCompact: true,

            stagesChanges: true,
            onApplyWanted: { changes in
                Task {
                    for wanted in [true, false] {
                        let indices = changes.filter { $0.value == wanted }.map(\.key)
                        if !indices.isEmpty {
                            await model.setFileWanted(details.summaryFallback, fileIndices: indices, wanted: wanted, sourceID: sourceID)
                        }
                    }
                }
            },
            onSmartRename: { Task { await model.smartRename(details, sourceID: sourceID) } },
            editSession: editSession,
            editID: details.hashString,
            showsActionBar: false,
            onSelectAll: { if commandsEnabled { selectAllFiles() } },
            onSetPriorities: { indices, priority in
                await model.setFilePriority(details.summaryFallback, fileIndices: indices, priority: priority, sourceID: sourceID)
            },
            sizeColumnText: widest,
            onSetWantedAsync: { index, wanted in
                await model.setFileWanted(details.summaryFallback, fileIndices: [index], wanted: wanted, sourceID: sourceID)
            }
        )
        .id(details.hashString)
    }

    private func performFileAction(_ row: TorrentFileTreeRow, details: TorrentDetails, action: TorrentFileActions.Action) {
        guard let directory = details.downloadDir else { return }
        let entries = fileEntries(for: details)
        guard let entry = row.entry ?? entries.first(where: { row.indices.contains($0.index) }) else { return }
        let path: String
        if row.isFolder {
            // Smart names are presentation-only; preserve the original disk path.
            let displayDepth = entry.displayName.split(separator: "/").count
            let original = entry.originalPath.split(separator: "/")
            let hiddenParents = max(0, original.count - displayDepth)
            path = original.prefix(hiddenParents + row.depth + 1).joined(separator: "/")
        } else { path = entry.originalPath }
        Task {
            do { try await TorrentFileActions.shared.perform(action, sourceID: sourceID, directory: directory, path: path, isLocal: sourceID == model.localSourceID) }
            catch { model.errorMessage = error.localizedDescription }
        }
    }

    private func singleFileQuickLookAction(_ entry: TorrentFileBrowserEntry, details: TorrentDetails) -> (@MainActor (NSWindow) -> Void)? {
        guard commandsEnabled, snapshot.group == nil,
              TorrentKeyboardQuickLookPolicy.acceptsSpace(context: .inspectorQuickLook,
                callbackAvailable: true, commandsEnabled: commandsEnabled, selectionCount: 1,
                path: entry.originalPath, isComplete: entry.isComplete, expectedSize: entry.size,
                firstResponder: nil) else { return nil }
        let generation = keyboardPreviewGeneration
        let selectionKey = snapshot.selectionKey
        return { originatingWindow in
            guard TorrentKeyboardQuickLookPolicy.acceptsSpace(context: .inspectorQuickLook,
                callbackAvailable: true, commandsEnabled: self.commandsEnabled, selectionCount: 1,
                path: entry.originalPath, isComplete: entry.isComplete, expectedSize: entry.size,
                firstResponder: originatingWindow.firstResponder) else { return }
            self.previewFileFromKeyboard(entry, details: details, originatingWindow: originatingWindow) {
                generation == self.keyboardPreviewGeneration
                    && self.commandsEnabled
                    && self.snapshot.selectionKey == selectionKey
            }
        }
    }

    private func previewFileFromKeyboard(_ entry: TorrentFileBrowserEntry, details: TorrentDetails,
                                        originatingWindow: NSWindow,
                                        browserEligibility: @escaping @MainActor () -> Bool = { true }) {
        guard entry.isComplete, TorrentThumbnailInput.isPreviewableVideo(entry.originalPath),
              let directory = details.downloadDir else { return }
        let generation = keyboardPreviewGeneration
        let selectionKey = snapshot.selectionKey
        Task {
            await TorrentFileActions.shared.previewIfAvailable(sourceID: sourceID,
                directory: directory, path: entry.originalPath, isLocal: sourceID == model.localSourceID,
                expectedSize: entry.size, originatingWindow: originatingWindow) {
                    generation == keyboardPreviewGeneration
                        && commandsEnabled
                        && snapshot.selectionKey == selectionKey
                        && browserEligibility()
                }
        }
    }

    private func groupMemberName(_ torrent: TorrentSummary, group: TorrentNameSequenceGroup) -> String {
        if let season = TorrentNameCleaner.seasonDescriptor(for: TorrentBatchNamingInput(rootName: torrent.name, files: groupDetails[torrent.hashString]?.files ?? []))?.season {
            return "Season \(season)"
        }
        let suffix = torrent.name.replacingOccurrences(of: group.displayName, with: "").trimmingCharacters(in: .whitespaces)
        if let season = Int(suffix) { return "Season \(season)" }
        return torrent.name
    }

    private func detailErrorView(_ error: String) -> some View {
        Text(error)
            .foregroundStyle(.secondary)
    }

    private func setAllFiles(in details: TorrentDetails, wanted: Bool) {
        let indices = Array(details.files.indices)
        guard !indices.isEmpty else { return }
        Task {
            await model.setFileWanted(details.summaryFallback, fileIndices: indices, wanted: wanted, sourceID: sourceID)
        }
    }

    private func setFileWanted(in details: TorrentDetails, index: Int, wanted: Bool) {
        Task {
            await model.setFileWanted(
                details.summaryFallback,
                fileIndices: [index],
                wanted: wanted,
                sourceID: sourceID
            )
        }
    }

    private func setFilePriority(in details: TorrentDetails, index: Int, priority: Int) {
        Task {
            await model.setFilePriority(
                details.summaryFallback,
                fileIndices: [index],
                priority: priority,
                sourceID: sourceID
            )
        }
    }

    private func hasHierarchy(_ details: TorrentDetails) -> Bool {
        let root = TorrentFileBrowserEntry.commonRoot(paths: details.files.map(\.name)) ?? details.name
        return details.files.contains { TorrentFileBrowserEntry(index: 0, file: $0, rootName: root).displayName.contains("/") }
    }

    private func fileEntries(for details: TorrentDetails) -> [TorrentFileBrowserEntry] {
        let root = TorrentFileBrowserEntry.commonRoot(paths: details.files.map(\.name)) ?? details.name
        return details.files.enumerated().map { index, file in
            let stats = details.fileStats.indices.contains(index) ? details.fileStats[index] : nil
            return TorrentFileBrowserEntry(
                index: index,
                file: file,
                rootName: root,
                completedBytes: stats?.bytesCompleted,
                isWanted: stats?.wanted ?? true,
                priority: stats?.priority ?? 0
            )
        }
    }
}

private struct TorrentInspectorDetailLoadInput: Equatable {
    let sourceID: UUID
    let hashString: String?
    let detailsHash: String?
    let isLoading: Bool
}

struct TorrentGroupInspectorLoadInput: Equatable {
    struct Member: Equatable {
        let hashString: String
        let name: String
        let directory: String?
    }
    let sourceID: UUID
    let groupID: String?
    let displayName: String?
    let members: [Member]
    let revision: Int
    let isActive: Bool

    init(sourceID: UUID, group: TorrentNameSequenceGroup?, revision: Int, isActive: Bool) {
        self.sourceID = sourceID
        groupID = group?.id
        displayName = group?.displayName
        members = group?.torrents.map { Member(hashString: $0.hashString, name: $0.name, directory: $0.downloadDir) } ?? []
        self.revision = revision
        self.isActive = isActive
    }
}

extension TorrentDetails {
    fileprivate var summaryFallback: TorrentSummary {
        TorrentSummary(
            id: id,
            hashString: hashString,
            name: name,
            status: status ?? TransmissionTorrentStatus.stopped.rawValue,
            percentDone: percentDone ?? 0,
            metadataPercentComplete: 1,
            rateDownload: 0,
            rateUpload: 0,
            sizeWhenDone: sizeWhenDone ?? totalSize ?? 0,
            leftUntilDone: leftUntilDone ?? 0,
            eta: eta ?? -1,
            uploadRatio: uploadRatio ?? -1,
            peersConnected: nil,
            downloadDir: downloadDir,
            bandwidthPriority: bandwidthPriority,
            queuePosition: queuePosition
        )
    }
}
