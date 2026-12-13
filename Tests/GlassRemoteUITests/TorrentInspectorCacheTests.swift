import AppKit
import GlassRemoteCore
@testable import GlassRemoteUI
import Testing

@MainActor
struct TorrentInspectorCacheTests {
    @Test func pendingPreviewUsesKnownFileTypeWithoutEnablingOpen() {
        let source = UUID()
        let movie = TorrentSummary(id: 1, hashString: "movie", name: "Example.mkv", status: 0,
            percentDone: 0, rateDownload: 0, rateUpload: 0, sizeWhenDone: 100, leftUntilDone: 100,
            eta: -1, uploadRatio: 0, peersConnected: nil, downloadDir: "/library")
        let preview = TorrentSingleFilePreview.pending(movie, sourceID: source, isLocal: false, grouped: false)
        #expect(!preview.isFolder)
        #expect(preview.input?.filePath == movie.name)
        #expect(preview.input?.sourceID == source)
        #expect(preview.onOpen == nil)
        let group = TorrentSingleFilePreview.pending(movie, sourceID: source, isLocal: false, grouped: true)
        #expect(group.isFolder && group.input == nil && group.onOpen == nil)
    }

    @Test func widthMatchesOriginalAndReusesMeasurements() {
        let column = TorrentSizeColumn()
        let font = NSFont.preferredFont(forTextStyle: .caption1)
        let sizes: [UInt64] = [0, 9, 100_222, 12_000_000, 45_345_678, 999_999_999, .max]
        let expected = sizes.map { formatBytes($0) }.max {
            $0.size(withAttributes: [.font: font]).width < $1.size(withAttributes: [.font: font]).width
        }
        #expect(column.widest(sizes) == expected)
        #expect(column.widest(sizes) == expected)
        #expect(column.measurementCount == 1)
        #expect(column.widest([1]) == formatBytes(1))
        _ = column.widest([1], font: .systemFont(ofSize: 25))
        #expect(column.measurementCount == 3)
        #expect(column.widest([]) == "0 KB")
    }

    @Test func leastRecentAndPressure() {
        let snapshot = TorrentInspectorSnapshot(sourceID: UUID())
        let bytes = TorrentInspectorHistory.estimatedBytes(snapshot)
        let history = TorrentInspectorHistory(budget: 2 * bytes)
        history.insert(snapshot, for: "a")
        history.insert(snapshot, for: "b")
        #expect(history.lookup("a") != nil)
        history.insert(snapshot, for: "c")
        #expect(history.lookup("b") == nil)
        #expect(history.lookup("a") != nil)
        history.insert(snapshot, for: "a")
        #expect(history.cost == 2 * bytes)
        history.removeAll()
        #expect(history.cost == 0)
        #expect(history.lookup("c") == nil)
        let small = TorrentInspectorHistory(budget: bytes - 1)
        small.insert(snapshot, for: "a")
        #expect(small.lookup("a") == nil)
    }

    @Test func largeSelectionDoesNotDisplaceHistory() {
        let source = UUID()
        let small = TorrentInspectorSnapshot(sourceID: source, details: TorrentDetails(id: 1, hashString: "a", name: "A"))
        let files = (0..<100).map { TorrentFile(name: "B/\($0).mkv", length: 2000, bytesCompleted: 1000) }
        let large = TorrentInspectorSnapshot(sourceID: source, details: TorrentDetails(id: 2, hashString: "b", name: "B", files: files))
        let history = TorrentInspectorHistory(budget: TorrentInspectorHistory.estimatedBytes(small))
        history.insert(small, for: "a")
        history.insert(large, for: "b")
        #expect(history.lookup("a") != nil)
        #expect(history.lookup("b") == nil)
    }

    @Test func telemetryKeepsLayoutAndRefreshesActions() {
        let cache = TorrentFileTreeCache()
        func rows(_ progress: UInt64, collapsed: Set<String> = []) -> [TorrentFileTreeRow] {
            let entries = ["A/one.mkv", "A/two.mkv"].enumerated().map { index, path in
                TorrentFileBrowserEntry(index: index,
                    file: TorrentFile(name: path, length: 32, bytesCompleted: progress), rootName: "Other")
            }
            return cache.rows(entries: entries, byIndex: Dictionary(uniqueKeysWithValues: entries.map { ($0.index, $0) }),
                              collapsed: collapsed, query: "")
        }
        let first = rows(0)
        #expect(cache.maxDepth == 1)
        #expect(cache.nextRowIDs[first[0].id] == first[1].id)
        #expect(cache.previousRowIDs[first[1].id] == first[0].id)
        #expect(rows(32)[1].entry?.isComplete == true)
        #expect(rows(32, collapsed: ["A"]).count == 1)
        #expect(cache.nextRowIDs.isEmpty && cache.previousRowIDs.isEmpty)
    }
}
