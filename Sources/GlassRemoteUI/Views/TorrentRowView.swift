import AppKit
import GlassRemoteCore
import SwiftUI
import UniformTypeIdentifiers

struct TorrentRowView: View, Equatable {
    let torrent: TorrentSummary
    @Environment(TorrentScrollActivity.self) private var scrollActivity: TorrentScrollActivity?
    var showsExtensions = false
    var density: TorrentRowDensity = .regular
    var grid = false
    var folderMotion: TorrentFolderMotion?
    var folderIDs: [String] = []
    var folderID: String?
    var iconPosition = 0
    var torrentGroupLandingID: String = ""
    @State private var delayedActivityVisible = false
    @State private var clickRevision = 0
    @State private var pendingRunning: Bool?
    @State private var commandTask: Task<Void, Never>?
    @State private var isEditingTitle = false
    @State private var renameDraft = ""
    @State private var renameTask: Task<Void, Never>?
    @State private var ignoreTitleRenameUntil = Date.distantPast
    @FocusState private var renameFieldFocused: Bool
    @AppearanceStorage("GlassList.funMode") private var funMode = false
    @AppearanceStorage("GlassList.stateGap") private var stateGap = 8.0
    @AppearanceStorage("GlassList.progressGlowBlur") private var progressGlowBlur = 3.0
    @AppearanceStorage("GlassList.progressGlowStrength") private var progressGlowStrength = 0.8
    @AppearanceStorage("GlassList.progressLineWidth") private var progressLineWidth = 2.0
    @AppearanceStorage("GlassList.stateGlass") private var stateGlass = true
    @AppearanceStorage("GlassList.progressFilled") private var progressFilled = false
    var groupIsExpanded: Bool?
    var groupCount = 0
    var toggleGroupExpansion: (() -> Void)?
    var isSelected = false
    var select: (() -> Void)?
    var allowsInlineRename = false
    var commitInlineRename: ((String) -> Void)?
    var pendingOldName: String?
    var isAdding = false
    var additionPhase: TorrentAdditionPhase?
    var additionError: String?
    var additionAccepted = false
    var shareUnavailable = false
    var locateData: (() -> Void)?
    var thumbnailInput: TorrentThumbnailInput?
    var fileAction: ((TorrentFileActions.Action) -> Void)?
    let toggleTransfer: () async -> Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if grid {
                VStack(spacing: TorrentIconGridMetrics.spacing) {
                    leadingIcon.modifier(TorrentIconPersonality(role: iconRole, position: iconPosition, enabled: groupIsExpanded == nil, grid: true)).scaleEffect(1.4).torrentArtworkFrame(.grid)
                        .modifier(TorrentArtworkSurface(slot: .grid))
                    Text(displayName(torrent.name)).textCase(nil).font(.body).lineLimit(2).multilineTextAlignment(.center)
                        .frame(height: TorrentIconGridMetrics.titleHeight, alignment: .top)
                        .modifier(TorrentViewModeLabelFade())
                    HStack { sizeLabel; Spacer(); transferButton }.frame(height: TorrentIconGridMetrics.footerHeight).modifier(TorrentViewModeLabelFade())
                }.padding(TorrentIconGridMetrics.padding).frame(maxWidth: .infinity).frame(height: TorrentIconGridMetrics.height)
            } else { row }
        }
        .task(id: activityIdentity) {
            delayedActivityVisible = false
            guard activityIdentity != nil else { return }
            do { try await Task.sleep(for: GlassLoadingFeedback.delay) } catch { return }
            guard !Task.isCancelled else { return }
            delayedActivityVisible = true
        }
        .opacity(isAdding ? 0.45 : 1)
        .background {
            if !TorrentScrollActivity.deferredInteractions || (funMode && !grid) {
                TorrentArtworkOverflow(enabled: funMode && !grid, order: iconPosition)
            }
        }
        .contentShape(Rectangle())
        .onChange(of: torrent.canStopTransfer) { _, running in
            if pendingRunning == running { pendingRunning = nil; commandTask?.cancel() }
        }
        .onChange(of: torrent.isCompleted) { _, completed in
            if completed { pendingRunning = nil; commandTask?.cancel() }
        }
        .onChange(of: isSelected) { _, selected in
            if !selected { cancelPendingTitleRename() }
        }
        .onDisappear {
            commandTask?.cancel()
            pendingRunning = nil
            cancelPendingTitleRename()
            isEditingTitle = false
        }
    }

    var iconRole: TorrentIconRole {
        if groupIsExpanded != nil { return .fan }
        if isFolderLike { return .folder }
        return thumbnailInput == nil ? .document : .artwork
    }

    private var row: some View {
        HStack(alignment: .center, spacing: 0) {
            if density == .compact {
                compactIcon.modifier(TorrentArtworkSurface(slot: .compact)).padding(.trailing, TorrentRowColumns.compactArtworkGap)
            } else if density.showsIcon {
                interactiveLeadingIcon
                    .frame(width: TorrentRowColumns.artworkWidth)
                    .modifier(TorrentIconPersonality(role: iconRole, position: iconPosition, enabled: groupIsExpanded == nil))
                    .modifier(TorrentArtworkSurface(slot: groupIsExpanded == nil ? .regular : .group))
                    .background {
                        if let folderMotion, groupIsExpanded != nil || folderID != nil {
                            TorrentFolderLandingAnchor(controller: folderMotion, id: folderID ?? torrentGroupLandingID, pose: TorrentIconPose.forRole(iconRole, position: iconPosition))
                        }
                    }
                    .padding(.trailing, TorrentRowColumns.artworkGap)
            }

            torrentContent
                .modifier(TorrentViewModeLabelFade())
                .contentShape(Rectangle())
                .simultaneousGesture(TapGesture().onEnded {
                    if !isEditingTitle, NSEvent.modifierFlags.contains(.command) { fileAction?(.reveal) }
                })
            transferButton
                .modifier(TorrentViewModeLabelFade())
                .padding(.leading, stateGap)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    @ViewBuilder private var compactIcon: some View {
        if let groupIsExpanded {
            Button { toggleGroupExpansion?() } label: {
                Image(systemName: groupIsExpanded ? "chevron.down" : "folder.fill")
                    .frame(width: TorrentRowColumns.compactArtworkWidth, height: TorrentRowColumns.compactArtworkWidth)
            }.buttonStyle(.plain)
                .accessibilityLabel(groupIsExpanded ? "Collapse Group" : "Expand Group")
        } else {
            TorrentCompactIcon(name: torrent.name, folder: isFolderLike)
                .onTapGesture(count: 2) { fileAction?(.open) }
                .simultaneousGesture(TapGesture().onEnded {
                    if NSEvent.modifierFlags.contains(.command) { fileAction?(.reveal) }
                })
        }
    }

    nonisolated static func == (lhs: TorrentRowView, rhs: TorrentRowView) -> Bool {
        TorrentRowDisplayState(lhs.torrent, shareUnavailable: lhs.shareUnavailable)
            == TorrentRowDisplayState(rhs.torrent, shareUnavailable: rhs.shareUnavailable)
            && lhs.showsExtensions == rhs.showsExtensions
            && lhs.density == rhs.density
            && lhs.grid == rhs.grid
            && lhs.folderIDs == rhs.folderIDs
            && lhs.iconPosition == rhs.iconPosition
            && lhs.torrentGroupLandingID == rhs.torrentGroupLandingID
            && lhs.folderID == rhs.folderID
            && lhs.groupIsExpanded == rhs.groupIsExpanded
            && lhs.groupCount == rhs.groupCount
            && lhs.isSelected == rhs.isSelected
            && lhs.allowsInlineRename == rhs.allowsInlineRename
            && lhs.pendingOldName == rhs.pendingOldName
            && lhs.isAdding == rhs.isAdding
            && lhs.additionPhase == rhs.additionPhase
            && lhs.additionError == rhs.additionError
            && lhs.additionAccepted == rhs.additionAccepted
            && lhs.shareUnavailable == rhs.shareUnavailable
            && lhs.thumbnailInput == rhs.thumbnailInput
    }

    @ViewBuilder
    private var interactiveLeadingIcon: some View {
        if groupIsExpanded != nil {
            leadingIcon
        } else {
            leadingIcon
                .onTapGesture(count: 2) { fileAction?(.open) }
                .simultaneousGesture(TapGesture().onEnded {
                    if NSEvent.modifierFlags.contains(.command) { fileAction?(.reveal) }
                })
        }
    }

    @ViewBuilder
    private var leadingIcon: some View {
        Group {
        if let groupIsExpanded {
            Button {
                toggleGroupExpansion?()
            } label: {
                ZStack {
                    if !groupIsExpanded {
                        GroupFolderFanIcon(count: groupCount, controller: folderMotion, ids: folderIDs)
                            .torrentArtworkFrame(.regular)
                            .modifier(TorrentIconPersonality(role: .fan, position: iconPosition, grid: grid))
                            .transition(.identity)
                    }
                    // Retain the arrow while its opacity animates; removing the
                    // conditional view immediately made it disappear abruptly.
                    Image(systemName: "chevron.down")
                        .font(.body.weight(.semibold))
                        .torrentArtworkFrame(.group)
                        .offset(x: !grid ? TorrentIconPose.forRole(.fan, position: iconPosition).x : 0)
                        .opacity(groupIsExpanded ? 1 : 0)
                        .glassMotion(.replacement, value: groupIsExpanded)
                        .accessibilityHidden(!groupIsExpanded)
                }
                .torrentArtworkFrame(.group)
                .contentShape(Rectangle().inset(by: -12))
            }
            .buttonStyle(.plain)
            .help(groupIsExpanded ? "Hide Torrents" : "Show Torrents")
            .accessibilityLabel(groupIsExpanded ? "Collapse Group" : "Expand Group")
        } else if showsActivityIcon {
            activityProgress
        } else if let folderID, let folderMotion {
            TorrentFolderGlassIcon(controller: folderMotion, id: folderID)
                .frame(width: 36, height: 36)
                .transaction { $0.animation = nil }
                .transition(.identity)
                .torrentArtworkFrame(.regular)
        } else {
            TorrentFileIcon(fileName: torrent.name, isFolder: isFolderLike, thumbnailInput: thumbnailInput)
                .torrentArtworkFrame(.regular)
        }
        }
    }

    private var activityProgress: some View {
        GlassActivityIndicator(
            label: pendingOldName == nil ? "Downloading torrent metadata" : "Renaming torrent",
            presentation: .alreadyDelayed
        )
        .font(.system(size: 19, weight: .medium))
        .foregroundStyle(.secondary)
        .torrentArtworkFrame(.regular)
    }

    private var activityIdentity: String? {
        pendingOldName.map { "rename:" + $0 } ?? (torrent.isDownloadingMetadata ? "metadata" : nil)
    }

    private var showsActivityIcon: Bool { delayedActivityVisible && activityIdentity != nil }

    private var torrentContent: some View {
        titleLine
            .foregroundStyle(Color.primary)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    private var titleLine: some View {
        HStack(alignment: .center) {
            title

            if let priority = torrent.bandwidthPriority, priority != 0 {
                Image(systemName: priority > 0 ? "star.fill" : "arrow.down.circle.fill")
                    .font(.caption)
                    .foregroundStyle(priority > 0 ? Color.primary : Color.secondary)
                    .help(priority > 0 ? "High priority" : "Low priority")
            }
            oldNameLabel

            Spacer()

            sizeLabel
        }
        .glassMotion(.replacement, value: pendingOldName)
    }

    @ViewBuilder
    private var title: some View {
        if isEditingTitle {
            TextField(glassText("Torrent name"), text: $renameDraft)
                .textFieldStyle(.plain)
                .font(density == .compact ? .callout : .body)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(3)
                .focused($renameFieldFocused)
                .onSubmit(commitTitleRename)
                .onExitCommand { isEditingTitle = false }
                .onAppear {
                    renameDraft = displayName(torrent.name)
                    renameFieldFocused = true
                }
        } else if scrollActivity?.defersInteractions == true && groupIsExpanded == nil && !isSelected {
            Text(displayName(torrent.name)).textCase(nil)
                .font(density == .compact ? .callout : .body)
                .lineLimit(1)
                .layoutPriority(3)
        } else {
            Group {
                if groupIsExpanded != nil {
                    Button {
                        toggleGroupExpansion?()
                    } label: {
                        Text(displayName(torrent.name)).textCase(nil)
                    }
                    .buttonStyle(TorrentGroupTitleButtonStyle())
                    .accessibilityLabel(glassText(displayName(torrent.name)))
                    .accessibilityHint(glassText(groupIsExpanded == true ? "Collapse Group" : "Expand Group"))
                } else {
                    Text(displayName(torrent.name)).textCase(nil)
                        .onTapGesture {
                            guard allowsInlineRename else { return }
                            if isSelected {
                                guard Date() >= ignoreTitleRenameUntil else { return }
                                scheduleTitleRename()
                            } else {
                                select?()
                            }
                        }
                        .onTapGesture(count: 2) {
                            cancelPendingTitleRename()
                            ignoreTitleRenameUntil = Date().addingTimeInterval(NSEvent.doubleClickInterval)
                            fileAction?(.open)
                        }
                }
            }
            .font(density == .compact ? .callout : .body)
            .lineLimit(1)
            .truncationMode(.tail)
            .layoutPriority(3)
            .help(groupIsExpanded != nil
                ? glassText(groupIsExpanded == true ? "Collapse Group" : "Expand Group")
                : (allowsInlineRename ? glassText("Click the selected name to rename") : ""))
        }
    }

    /// The pressed state is the only feedback for a season title; the row's
    /// existing folder transition owns the actual expand or collapse.
    private struct TorrentGroupTitleButtonStyle: ButtonStyle {
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .opacity(configuration.isPressed ? 0.72 : 1)
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
                .glassMotion(.feedback, value: configuration.isPressed)
        }
    }

    private func scheduleTitleRename() {
        cancelPendingTitleRename()
        renameTask = Task { @MainActor in
            let delay = UInt64(max(0, NSEvent.doubleClickInterval) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled, isSelected, allowsInlineRename else { return }
            isEditingTitle = true
        }
    }

    private func cancelPendingTitleRename() {
        renameTask?.cancel()
        renameTask = nil
    }

    private func commitTitleRename() {
        let title = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        isEditingTitle = false
        guard !title.isEmpty else { return }
        let proposedName = TorrentExtensionPolicy.editedName(title, original: torrent.name, hiding: hiddenTorrentExtension)
        guard proposedName != torrent.name else { return }
        commitInlineRename?(proposedName)
    }

    private var hiddenTorrentExtension: String? {
        guard !showsExtensions, groupIsExpanded == nil, torrent.fileCount.map({ $0 <= 1 }) ?? true else { return nil }
        return TorrentExtensionPolicy.hiddenExtension(paths: [torrent.name])
    }

    @ViewBuilder
    private var oldNameLabel: some View {
        if delayedActivityVisible, let pendingOldName {
            Text(displayName(pendingOldName)).textCase(nil)
                .font(.callout)
                .foregroundStyle(.tertiary)
                .strikethrough()
                .lineLimit(1)
                .truncationMode(.tail)
                .transition(.opacity)
        }
    }

    private var showsDownloadSpeed: Bool {
        additionPhase == nil && !torrent.isCompleted && (pendingRunning ?? torrent.canStopTransfer)
    }

    private var sizeLabel: some View {
        BlurReplacementContent(identity: additionStatus ?? (showsDownloadSpeed ? "speed" : "size")) {
            HStack(spacing: 3) {
                if showsDownloadSpeed { Image(systemName: "arrow.down").font(.system(size: 9, weight: .semibold)) }
                Text(additionStatus.map { glassText($0) } ?? (showsDownloadSpeed ? "\(formatRate(torrent.rateDownload)) · \(formatPercent(progress))" : formatBytes(torrent.sizeWhenDone))).textCase(nil)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var additionStatus: String? {
        switch additionPhase {
        case .queued: "Queued"
        case .resolvingMetadata: "Fetching metadata…"
        case .adding: "Adding…"
        case .failed: additionAccepted ? "Finish setup" : "Add failed"
        case .confirming: "Confirming…"
        case nil: nil
        }
    }

    private var stateDiameter: CGFloat { GlassListMetrics.stateDiameter(compact: density == .compact || grid) }

    private var transferButton: some View {
        ZStack {
            if !isAdding && !stateGlass && !progressFilled {
                Circle()
                    .stroke(Color.primary.opacity(0.12), lineWidth: progressLineWidth)
                    .allowsHitTesting(false)
                Circle().trim(from: 0, to: progress)
                    .stroke(Color.primary.opacity(progressGlowStrength), style: StrokeStyle(lineWidth: progressLineWidth * 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .blur(radius: progressGlowBlur)
                    .allowsHitTesting(false)
                Circle().trim(from: 0, to: progress)
                    .stroke(Color.primary, style: StrokeStyle(lineWidth: progressLineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .allowsHitTesting(false)
            }
            stateControl
                .help(stateLabel)
                .accessibilityLabel(stateLabel)
                .accessibilityValue("\(formatPercent(progress)) downloaded")
        }
        .modifier(TorrentRowStateSlot(compact: density == .compact || grid))
        .glassMotion(.progress, value: progress)
    }

    @ViewBuilder
    private var stateControl: some View {
        if torrent.renameConflict != nil, let locateData {
            Button(action: locateData) { stateImage }
                .buttonStyle(.plain)
                .accessibilityLabel("Resolve folder conflict")
                .help("A folder with this name already exists")
        } else if additionPhase == .failed {
            Button {
                commandTask = Task { _ = await toggleTransfer() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: stateDiameter, height: stateDiameter)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .help(additionError ?? "Retry adding torrent")
        } else if isAdding {
            GlassActivityIndicator(label: "Adding torrent")
                .frame(width: stateDiameter, height: stateDiameter)
        } else if stateGlass {
            Button {
                if shareUnavailable { locateData?() } else { requestStateChange() }
            } label: { stateGlyph.frame(width: stateDiameter, height: stateDiameter) }
                .buttonStyle(.plain)
                .glassEffect(scrollActivity?.fast == true ? .identity : .regular.interactive(), in: .circle)
                .allowsHitTesting(shareUnavailable ? locateData != nil : (!torrent.isCompleted && pendingRunning == nil))
        } else if shareUnavailable, let locateData {
            Button(action: locateData) { stateImage }
                .buttonStyle(.plain)
                .help(torrent.errorString ?? "Choose the existing download folder")
                .accessibilityLabel("Locate download folder")
        } else if shareUnavailable || torrent.isCompleted {
            stateImage
        } else {
            Button(action: requestStateChange) { stateImage }
                .buttonStyle(.plain)
                .allowsHitTesting(pendingRunning == nil)
        }
    }

    private func requestStateChange() {
        clickRevision &+= 1
        pendingRunning = !torrent.canStopTransfer
        commandTask?.cancel()
        commandTask = Task {
            let succeeded = await toggleTransfer()
            guard !Task.isCancelled else { return }
            if !succeeded { pendingRunning = nil; return }
            if pendingRunning == torrent.canStopTransfer { pendingRunning = nil; return }
            // Keep the optimistic symbol alive until refreshed server state arrives.
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled else { return }
            pendingRunning = nil
        }
    }

    private var stateImage: some View {
        ZStack {
            Circle().fill(progressFilled ? Color.white : Color(nsColor: .controlBackgroundColor).opacity(0.5))
            if progressFilled {
                ProgressDisc(progress: progress).fill(.black)
            }
            stateGlyph.foregroundStyle(progressFilled ? Color.black : Color.primary)
            if progressFilled {
                stateGlyph.foregroundStyle(.white).mask(ProgressDisc(progress: progress))
            }
        }
        .frame(width: density == .compact || grid ? 20 : 28, height: density == .compact || grid ? 20 : 28)
        .phaseAnimator([false, true], trigger: clickRevision) { view, pressed in
            view.scaleEffect(pressed && !reduceMotion ? 0.96 : 1)
        } animation: { _ in GlassMotion.feedback }
        .glassMotion(.control, value: stateSymbol)
    }

    private var stateGlyph: some View {
        Image(systemName: stateSymbol)
            .font(.system(size: 13, weight: .semibold))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentTransition(.symbolEffect(.replace.magic(fallback: .replace)))
            .symbolEffect(.rotate.wholeSymbol.clockwise, options: .repeating.speed(1.2), isActive: pendingRunning != nil && !reduceMotion)
            .opacity(reduceMotion && pendingRunning != nil ? 0.65 : 1)
    }

    private var progress: Double {
        TorrentRowDisplayState.normalizedProgress(torrent.percentDone)
    }

    private var stateSymbol: String {
        if torrent.renameConflict != nil { return "questionmark" }
        if shareUnavailable { return locateData == nil ? "questionmark" : "exclamationmark.triangle" }
        if torrent.isCompleted { return "checkmark" }
        return (pendingRunning ?? torrent.canStopTransfer) ? "pause.fill" : "play.fill"
    }

    private var stateLabel: String {
        if torrent.renameConflict != nil { return "Resolve folder conflict" }
        if additionPhase == .failed { return "Retry adding torrent" }
        if additionPhase == .queued { return "Queued torrent" }
        if isAdding { return "Adding torrent" }
        if shareUnavailable { return torrent.errorString?.isEmpty == false ? torrent.errorString! : "Download unavailable" }
        if torrent.isCompleted { return "Finished" }
        return torrent.canStopTransfer ? "Pause" : "Resume"
    }

    private var isFolderLike: Bool {
        if folderID != nil { return true }
        if thumbnailInput != nil { return false }
        return TorrentArtworkKind.isFolder(name: torrent.name, fileCount: torrent.fileCount)
    }

    private func displayName(_ name: String) -> String {
        guard !showsExtensions, groupIsExpanded == nil, torrent.fileCount.map({ $0 <= 1 }) ?? true else { return name }
        return TorrentExtensionPolicy.name(name, hiding: TorrentExtensionPolicy.hiddenExtension(paths: [name]))
    }
}

/// Only values rendered or used by the row's controls participate in equality.
/// Peer counts, upload telemetry, queue position and ETA belong to other views.
private struct TorrentRowDisplayState: Equatable {
    let id: Int
    let hash: String
    let name: String
    let complete: Bool
    let canStop: Bool
    let downloadingMetadata: Bool
    let progress: Double
    let downloadRate: Double
    let completedSize: UInt64
    let priority: Int
    let fileCount: Int?
    let unavailableReason: String?
    let renameConflict: TorrentRenameConflict?

    init(_ torrent: TorrentSummary, shareUnavailable: Bool) {
        id = torrent.id
        hash = torrent.hashString
        name = torrent.name
        complete = torrent.isCompleted
        canStop = torrent.canStopTransfer
        downloadingMetadata = torrent.isDownloadingMetadata
        progress = Self.normalizedProgress(torrent.percentDone)
        downloadRate = !complete && canStop ? torrent.rateDownload : 0
        completedSize = complete || !canStop ? torrent.sizeWhenDone : 0
        priority = torrent.bandwidthPriority ?? 0
        fileCount = torrent.fileCount
        unavailableReason = shareUnavailable ? torrent.errorString : nil
        renameConflict = torrent.renameConflict
    }

    static func normalizedProgress(_ value: Double) -> Double {
        value.isFinite ? min(max(value, 0), 1) : 0
    }
}

enum TorrentRowDensity: Equatable {
    case compact
    case standard
    case regular

    init(width: CGFloat) {
        if width >= 540 {
            self = .regular
        } else if width >= 430 {
            self = .standard
        } else {
            self = .compact
        }
    }

    var showsIcon: Bool {
        self != .compact
    }
}

private struct GroupFolderFanIcon: View {
    let count: Int
    var controller: TorrentFolderMotion?
    var ids: [String] = []

    var body: some View {
        ZStack {
            ForEach(0..<count, id: \.self) { index in
                matchedFanIcon(index)
                    .zIndex(Double(index))
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func matchedFanIcon(_ index: Int) -> some View {
        fanIcon(index)
            .transaction { $0.animation = nil }
            .transition(.identity)
    }

    private func fanIcon(_ index: Int) -> some View {
        Group {
            if let controller, ids.indices.contains(index) {
                TorrentFolderGlassIcon(controller: controller, id: ids[index], size: 27,
                    rotation: rotation(for: index).radians)
                    .frame(width: 27, height: 27)
            } else {
                TorrentFileIcon(fileName: "", isFolder: true, size: 27)
                    .environment(\.nativeGlassRotation, rotation(for: index).radians)
            }
        }.offset(offset(for: index))
    }

    private func rotation(for index: Int) -> Angle {
        guard count > 1 else { return .zero }
        let progress = Double(index) / Double(count - 1)
        return .degrees(-9 + (18 * progress))
    }

    private func offset(for index: Int) -> CGSize {
        guard count > 1 else { return .zero }
        let progress = CGFloat(index) / CGFloat(count - 1)
        let angle = rotation(for: index).radians
        return CGSize(width: -5 + (10 * progress) + 13.5 * sin(angle),
            height: abs(progress - 0.5) * 2 + 13.5 * (1 - cos(angle)))
    }
}

struct TorrentFileIcon: View {
    @Environment(TorrentScrollActivity.self) private var scrollActivity: TorrentScrollActivity?
    let fileName: String
    let isFolder: Bool
    var size: CGFloat = 36
    var thumbnailInput: TorrentThumbnailInput?
    @Environment(\.glassSampleArtwork) private var sampleArtwork
    @State private var thumbnail: NSImage?
    @State private var artworkTint = Color.black
    @AppearanceStorage("GlassList.posterColoredShadows") private var coloredShadows = true

    @ViewBuilder
    var body: some View {
        if scrollActivity?.fast == true {
            Image(nsImage: displayedThumbnail ?? nativeIcon)
                .resizable().scaledToFit().frame(width: size, height: size)
                .accessibilityHidden(true)
        } else if isFolder {
            // Folder flights need only the cached system image. Visibility tracking
            // and thumbnail revisions otherwise invalidate every moving folder.
            NativeGlassIcon(image: nativeIcon, size: size, isFolder: true)
        } else {
        Group {
            if let displayedThumbnail {
                let wide = displayedThumbnail.size.width > displayedThumbnail.size.height * 1.3
                Image(nsImage: displayedThumbnail).resizable().aspectRatio(contentMode: .fit)
                    .contentTransition(.opacity)
                    .glassMotion(.replacement, value: displayedThumbnail)
                    // Spend the extra width into the outer gutter, preserving title alignment.
                    .frame(width: wide ? size * 1.22 : size, height: size)
                    .frame(width: size, height: size)
                    .modifier(TorrentIconShadow(tint: coloredShadows ? artworkTint : .black))
            } else {
                NativeGlassIcon(image: nativeIcon, size: size)
            }
        }
            // List already realizes a viewport buffer and the shared preloader
            // warms nearby artwork. Load once on realization rather than adding
            // a visibility observer and a second state/layout update per icon.
            .task(id: ThumbnailTaskID(input: thumbnailInput, revision: TorrentThumbnailService.shared.revision)) {
                if sampleArtwork {
                    let image = TorrentSampleArtwork.image(for: fileName)
                    thumbnail = image; artworkTint = TorrentArtworkTint.color(image)
                    return
                }
                guard let input = thumbnailInput, !isFolder else { thumbnail = nil; return }
                let service = TorrentThumbnailService.shared
                let cached = service.cachedImage(for: input)
                thumbnail = cached
                if let cached { artworkTint = service.tint(for: cached, input: input) }
                let image = await service.image(for: input)
                guard !Task.isCancelled, image !== cached else { return }
                thumbnail = image
                if let image { artworkTint = service.tint(for: image, input: input) }
            }
        }
    }

    private var displayedThumbnail: NSImage? {
        thumbnail ?? thumbnailInput.flatMap { TorrentThumbnailService.shared.cachedImage(for: $0) }
    }

    private var nativeIcon: NSImage {
        TorrentFileIconCache.icon(fileName: fileName, isFolder: isFolder)
    }
}

private struct ThumbnailTaskID: Equatable {
    let input: TorrentThumbnailInput?
    let revision: Int
}

@MainActor
enum TorrentFileIconCache {
    private static let icons: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 128
        return cache
    }()

    static func icon(fileName: String, isFolder: Bool, pointSize: Int = 32) -> NSImage {
        let fileExtension = URL(fileURLWithPath: fileName).pathExtension.lowercased()
        let key = "\(isFolder ? "folder" : "file:\(fileExtension)")@\(pointSize)" as NSString
        if let cached = icons.object(forKey: key) {
            return cached
        }

        let icon = makeIcon(fileName: fileName, isFolder: isFolder, pointSize: pointSize)
        icons.setObject(icon, forKey: key)
        return icon
    }

    /// NSWorkspace permits icon lookup on any thread; every caller owns its copy.
    nonisolated static func makeIcon(fileName: String, isFolder: Bool, pointSize: Int) -> NSImage {
        let fileExtension = URL(fileURLWithPath: fileName).pathExtension.lowercased()
        let source: NSImage
        if isFolder {
            source = NSWorkspace.shared.icon(for: .folder)
        } else {
            source = NSWorkspace.shared.icon(for: UTType(filenameExtension: fileExtension) ?? .data)
        }
        let icon = source.copy() as? NSImage ?? source
        icon.size = NSSize(width: pointSize, height: pointSize)
        return icon
    }
}


private struct ProgressDisc: Shape {
    var progress: Double
    var animatableData: Double { get { progress } set { progress = newValue } }
    func path(in rect: CGRect) -> Path {
        guard progress > 0 else { return Path() }
        if progress >= 1 { return Path(ellipseIn: rect) }
        var path = Path()
        let center = CGPoint(x: rect.midX, y: rect.midY)
        path.move(to: center)
        path.addArc(center: center, radius: min(rect.width, rect.height) / 2,
                    startAngle: .degrees(-90), endAngle: .degrees(-90 + progress * 360), clockwise: false)
        path.closeSubpath()
        return path
    }
}

/// A multi-file root remains a folder even if only one file is wanted/downloaded.
enum TorrentArtworkKind {
    static func isFolder(name: String, fileCount: Int?) -> Bool {
        (fileCount ?? 0) > 1 || URL(fileURLWithPath: name).pathExtension.isEmpty
    }
}
