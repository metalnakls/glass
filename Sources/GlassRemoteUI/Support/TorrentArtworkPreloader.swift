import AppKit
import GlassRemoteServices
import Observation

/// Shared by the native clip and its realized rows. Only transitions between
/// quality levels invalidate views, never the individual scroll coordinates.
@MainActor @Observable
final class TorrentScrollActivity {
    static let deferredInteractions = ProcessInfo.processInfo.environment["GLASS_DEFER_FLING_INTERACTIONS"] == "1"
    var defersInteractions: Bool { Self.deferredInteractions && fast }

    private(set) var fast = false
    @ObservationIgnored private var previous: (y: CGFloat, time: TimeInterval)?
    @ObservationIgnored private var settling: Task<Void, Never>?
    @ObservationIgnored var onSettle: (() -> Void)?

    func moved(to y: CGFloat, now: TimeInterval = CACurrentMediaTime()) {
        guard previous?.y != y else { return }
        defer { previous = (y, now) }
        guard let previous else { return }
        let distance = abs(y - previous.y)
        let elapsed = max(1.0 / 120, now - previous.time)
        // A jump of roughly two rows is expensive even when slow rendering
        // stretches the interval between consecutive trackpad events.
        guard distance >= 96 || distance / elapsed >= (fast ? 1_200 : 2_400) else { return }
        if !fast { fast = true }
        // Begin the idle interval after this native layout transaction. Under
        // load a single scroll callback can itself outlast the entire delay.
        settling?.cancel()
        settling = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled else { return }
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.fast = false
            self.settling = nil
            self.onSettle?()
        }
    }

    func reset() {
        settling?.cancel()
        settling = nil
        previous = nil
        if fast { fast = false }
    }

    isolated deinit { settling?.cancel() }
}

/// Warm a small viewport buffer through the thumbnail service's existing serial work lane.
@MainActor final class TorrentArtworkPreloader: NSObject {
    let activity = TorrentScrollActivity()
    private weak var table: NSTableView?
    private weak var transition: TorrentViewModeTransition?
    struct Source: Equatable {
        let record: TorrentRecord
        let isLocal: Bool
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.record === rhs.record && lhs.isLocal == rhs.isLocal
        }
    }
    private var inputs: [Source?] = []
    private var lastViewport: NSRange?
    private var requested: [TorrentThumbnailInput] = []
    private var task: Task<Void, Never>?

    func setInputs(_ inputs: [Source?]) {
        guard self.inputs != inputs else { return }
        self.inputs = inputs
        task?.cancel(); task = nil
        lastViewport = nil
        requested = []
        updateViewport()
    }

    func attach(_ table: NSTableView, transition: TorrentViewModeTransition) {
        self.transition = transition
        guard self.table !== table else { updateViewport(); return }
        detach()
        self.table = table
        table.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(updateViewport),
            name: NSView.frameDidChangeNotification, object: table)
        if let clip = table.enclosingScrollView?.contentView {
            activity.moved(to: clip.bounds.minY)
            activity.onSettle = { [weak self] in self?.updateViewport() }
            clip.postsBoundsChangedNotifications = true
            clip.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(updateViewport),
                name: NSView.frameDidChangeNotification, object: clip)
            NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
                name: NSView.boundsDidChangeNotification, object: clip)
        }
        updateViewport()
    }

    func detach() {
        NotificationCenter.default.removeObserver(self)
        activity.reset()
        task?.cancel(); task = nil
        table = nil
        lastViewport = nil
        requested = []
    }

    @objc private func scrolled() {
        guard let clip = table?.enclosingScrollView?.contentView else { return }
        // Mode switches restore their scroll anchor programmatically. They need
        // both live renderers until the handoff is finished.
        guard transition?.pending != true else { activity.reset(); return }
        activity.moved(to: clip.bounds.minY)
        if activity.fast {
            if task != nil {
                task?.cancel()
                task = nil
                lastViewport = nil
                requested = []
            }
        } else { updateViewport() }
    }

    @objc private func updateViewport() {
        guard !activity.fast, let table, table.numberOfRows == inputs.count else { return }
        let visible = table.rows(in: table.visibleRect)
        request(visible: visible)
    }

    func prefetchAround(_ row: Int) { request(visible: NSRange(location: row, length: 1)) }

    static func indices(visible: NSRange, count: Int, buffer: Int = 6) -> [Int] {
        guard visible.location != NSNotFound, visible.length > 0, visible.location < count else { return [] }
        let end = min(count, visible.location + visible.length)
        let visibleRows = Array(visible.location..<end)
        let before = stride(from: visible.location - 1, through: max(0, visible.location - buffer), by: -1)
        let after = end..<min(count, end + buffer)
        // Visible rows first, then interleave equally near rows above and below.
        var result = visibleRows
        let above = Array(before), below = Array(after)
        for distance in 0..<max(above.count, below.count) {
            if distance < below.count { result.append(below[distance]) }
            if distance < above.count { result.append(above[distance]) }
        }
        return result
    }

    private func request(visible: NSRange) {
        guard visible != lastViewport else { return }
        lastViewport = visible
        let targets = Self.indices(visible: visible, count: inputs.count).compactMap { index -> TorrentThumbnailInput? in
            guard let source = inputs[index] else { return nil }
            return TorrentThumbnailService.shared.thumbnailInput(for: source.record.summary,
                sourceID: source.record.sourceID, isLocal: source.isLocal)
        }
        guard targets != requested else { return }
        requested = targets
        task?.cancel()
        task = Task { @MainActor in
            for input in targets {
                guard !Task.isCancelled else { return }
                _ = await TorrentThumbnailService.shared.image(for: input)
            }
        }
    }

    isolated deinit {
        NotificationCenter.default.removeObserver(self)
        task?.cancel()
    }
}
