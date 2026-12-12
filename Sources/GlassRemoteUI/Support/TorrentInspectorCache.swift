import AppKit
import GlassRemoteCore

/// One shared column for a selection, including all of its expanded sections.
/// Only sizes, formatting and the measuring font can change its width.
@MainActor
final class TorrentSizeColumn {
    private var sizes: [UInt64] = []
    private var rounded = false
    private var locale = ""
    private var font: NSFont?
    private var label = "0 KB"
    private(set) var measurementCount = 0

    func widest(_ values: [UInt64], font: NSFont = .preferredFont(forTextStyle: .caption1)) -> String {
        let formatting = GlassFormatting.shared
        let rounded = formatting.usesRoundedSizes
        let locale = formatting.locale.identifier
        if self.font == font, self.rounded == rounded, self.locale == locale, sizes == values { return label }
        self.font = font
        self.rounded = rounded
        self.locale = locale
        sizes = values
        measurementCount += 1
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        var measured = Set<String>()
        var widest: CGFloat = -1
        label = "0 KB"
        for size in values {
            let candidate = formatBytes(size)
            guard measured.insert(candidate).inserted else { continue }
            let width = candidate.size(withAttributes: attributes).width
            if width > widest {
                widest = width
                label = candidate
            }
        }
        return label
    }
}

/// The displayed snapshot belongs to the view. Only transient history is evictable.
@MainActor
final class TorrentInspectorHistory {
    private var entries: [(key: String, snapshot: TorrentInspectorSnapshot, cost: Int)] = []
    private let budget: Int
    private(set) var cost = 0
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)

    init(budget: Int = 16 * 1024 * 1024) {
        self.budget = budget
        pressure.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.removeAll() }
        }
        pressure.activate()
    }

    isolated deinit { pressure.cancel() }

    func removeAll() {
        entries.removeAll()
        cost = 0
    }

    func lookup(_ key: String) -> TorrentInspectorSnapshot? {
        guard let index = entries.firstIndex(where: { $0.key == key }) else { return nil }
        let entry = entries.remove(at: index)
        entries.append(entry)
        return entry.snapshot
    }

    func insert(_ snapshot: TorrentInspectorSnapshot, for key: String) {
        if let index = entries.firstIndex(where: { $0.key == key }) {
            cost -= entries.remove(at: index).cost
        }
        let bytes = Self.estimatedBytes(snapshot)
        guard bytes <= budget else { return }
        while entries.count >= 16 || cost + bytes > budget { cost -= entries.removeFirst().cost }
        entries.append((key, snapshot, bytes))
        cost += bytes
    }

    static func estimatedBytes(_ snapshot: TorrentInspectorSnapshot) -> Int {
        func detailCost(_ detail: TorrentDetails) -> Int {
            var bytes = MemoryLayout<TorrentDetails>.stride + detail.name.utf8.count
            bytes += detail.files.count * MemoryLayout<TorrentFile>.stride
            bytes += detail.fileStats.count * MemoryLayout<TorrentFileStats>.stride
            bytes += detail.peers.count * MemoryLayout<TorrentPeer>.stride
            bytes += detail.trackerStats.count * MemoryLayout<TorrentTracker>.stride
            bytes += detail.pieces?.utf8.count ?? 0
            for file in detail.files { bytes += file.name.utf8.count }
            return bytes
        }
        var total = MemoryLayout<TorrentInspectorSnapshot>.stride
        if let detail = snapshot.details { total += detailCost(detail) }
        for detail in snapshot.groupDetails.values { total += detailCost(detail) }
        total += (snapshot.group?.torrents.count ?? 0) * MemoryLayout<TorrentSummary>.stride
        return total
    }
}
