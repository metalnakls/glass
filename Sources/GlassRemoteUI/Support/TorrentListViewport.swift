import AppKit

/// One lifetime per list. The native table may be replaced during a grid
/// transition while the transition itself still owns the moving renderers.
@MainActor
final class TorrentListViewport {
    let selection = TorrentListElevationController()
    let headers = TorrentStickyHeaders()
    let folders = TorrentFolderMotion()
    let artwork = TorrentArtworkPreloader()
    let transition = TorrentViewModeTransition()

    init() {
        // A stored callback capturing TorrentListView retains its whole state
        // graph, including this selection controller and the library records.
        selection.observeTable { [weak self] table in
            guard let self else { return }
            headers.attach(table)
            folders.attach(table)
            artwork.attach(table, transition: transition)
        }
    }

    func prepare(_ mode: TorrentViewMode, selection: String?, reduceMotion: Bool, layout: TorrentListLayout) {
        artwork.activity.reset()
        transition.prepare(to: mode, selection: selection, reduceMotion: reduceMotion,
                           destinationIDs: Set(layout.nativeRowIDs.compactMap { $0 }))
    }

    func detachTable() {
        selection.detach()
        headers.detach()
        folders.detach()
        artwork.detach()
    }

    func close() {
        transition.cancel()
        selection.setReordering(false)
        detachTable()
    }
}
