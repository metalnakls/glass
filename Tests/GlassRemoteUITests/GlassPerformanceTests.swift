import AppKit
import Darwin
import GlassRemoteCore
@testable import GlassRemoteServices
@testable import GlassRemoteUI
import SwiftUI
import Testing

/// Run separately from the parallel UI suite. Wall-clock values are diagnostics,
/// not pass/fail thresholds on a shared development computer.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["GLASS_BENCHMARK"] == "1"))
struct GlassPerformanceTests {
    private func report(_ name: String, _ times: [Double]) {
        let sorted = times.sorted()
        print("GLASS_BENCH \(name) n=\(times.count) ms median=\(sorted[times.count / 2]) p95=\(sorted[(times.count - 1) * 95 / 100]) max=\(sorted.last!)")
    }

    private func milliseconds(since start: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }

    @Test func inspector() {
        for count in [100, 1_000, 10_000] {
            let sizes = (1...count).map { UInt64(($0 * 15_485_863) % 8_900_000_000 + 10_000) }
            var cold = [Double](), warm = [Double]()
            for _ in 0..<9 {
                autoreleasepool {
                    let column = TorrentSizeColumn()
                    let start = DispatchTime.now().uptimeNanoseconds
                    let label = column.widest(sizes)
                    cold.append(milliseconds(since: start))
                    let refresh = DispatchTime.now().uptimeNanoseconds
                    let again = column.widest(sizes.map { $0 })
                    warm.append(milliseconds(since: refresh))
                    #expect(label == again && column.measurementCount == 1)
                }
            }
            report("sizes-\(count)-cold", cold)
            report("sizes-\(count)-warm", warm)
        }
    }

    private func residentBytes() throws -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.stride)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        try #require(status == KERN_SUCCESS)
        return info.resident_size
    }

    @Test func library() async throws {
        try await withLibrary { host, table, scroll, selection, _ in
            try await measureLibrary(host, table, scroll, selection)
        }
    }

    private func measureLibrary(_ host: NSView, _ table: NSTableView, _ scroll: NSScrollView, _ selection: LibrarySelection) async throws {
        let clip = scroll.contentView
        let origin = clip.bounds.origin
        if ProcessInfo.processInfo.environment["GLASS_FAST_SCROLL"] == "1" {
            // Cross a section boundary and return to the exact native scroll origin.
            let distance = min(clip.bounds.height * 0.8, (table.bounds.height - clip.bounds.height) / 30)
            try #require(distance > table.rowHeight * 3)
            func hasArtworkHost(_ view: NSView) -> Bool {
                if view is ArtworkAnchorView { return true }
                for child in view.subviews where hasArtworkHost(child) { return true }
                return false
            }
            for pass in 0..<3 {
                var cpu: [Double] = []
                var elapsed: [Double] = []
                var intervals: [Double] = []
                var fullFrames = 0
                for step in 1...60 {
                    let y = CGFloat(min(step, 60 - step)) * distance + origin.y
                    let start = DispatchTime.now().uptimeNanoseconds
                    let begin = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                    clip.scroll(to: CGPoint(x: origin.x, y: y))
                    scroll.reflectScrolledClipView(clip)
                    host.layoutSubtreeIfNeeded()
                    cpu.append(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - begin) / 1_000_000)
                    elapsed.append(milliseconds(since: start))
                    try await Task.sleep(for: .milliseconds(8))
                    intervals.append(milliseconds(since: start))
                    let visible = table.rows(in: table.visibleRect)
                    if visible.location != NSNotFound, visible.length > 2,
                       let row = table.rowView(atRow: visible.location + 2, makeIfNecessary: false),
                       hasArtworkHost(row) { fullFrames += 1 }
                }
                print("GLASS_BENCH full artwork frames during fling", fullFrames)
                report("fast-scroll-cpu-\(pass)", cpu)
                report("fast-scroll-wall-\(pass)", elapsed)
                report("fast-scroll-interval-\(pass)", intervals)
                #expect(abs(clip.bounds.minY - origin.y) < 1)
            }
            return
        }
        var rss = [try residentBytes()]
        for pass in 0..<3 {
            var steps = [Double](), selections = [Double](), scrollCPU = [Double](), selectCPU = [Double]()
            for step in 0..<120 {
                let y = CGFloat(min(step, 120 - step)) * 44 + origin.y
                let start = DispatchTime.now().uptimeNanoseconds
                let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                clip.scroll(to: CGPoint(x: origin.x, y: y))
                scroll.reflectScrolledClipView(clip)
                host.layoutSubtreeIfNeeded()
                scrollCPU.append(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart) / 1_000_000)
                steps.append(milliseconds(since: start))
                if step % 6 == 0 {
                    let range = table.rows(in: table.visibleRect)
                    try #require(range.location != NSNotFound && range.length > 2)
                    let row = range.location + 2
                    try #require(row < table.numberOfRows)
                    let begin = DispatchTime.now().uptimeNanoseconds
                    let cpuBegin = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                    table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                    host.layoutSubtreeIfNeeded()
                    selectCPU.append(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuBegin) / 1_000_000)
                    selections.append(milliseconds(since: begin))
                }
                try await Task.sleep(for: .milliseconds(8))
            }
            #expect(selection.id != nil)
            report("scroll-\(pass)", steps)
            report("select-\(pass)", selections)
            report("scroll-cpu-\(pass)", scrollCPU)
            report("select-cpu-\(pass)", selectCPU)
            try await Task.sleep(for: .milliseconds(350))
            rss.append(try residentBytes())
        }
        let cpu = clock()
        let start = DispatchTime.now().uptimeNanoseconds
        try await Task.sleep(for: .seconds(3))
        let elapsed = milliseconds(since: start)
        let cpuMS = Double(clock() - cpu) * 1000 / Double(CLOCKS_PER_SEC)
        print("GLASS_BENCH test host RSS bytes \(rss) idle CPU percent \(100 * cpuMS / elapsed)")
    }
}

@MainActor
struct InspectorPresentationTests {
    @Test(arguments: [false, true]) func uncachedSelection(dark: Bool) async throws {
        _ = NSApplication.shared
        // Standalone snapshots don't run GlassApp.init or its appearance registration.
        if ProcessInfo.processInfo.environment["GLASS_INSPECTOR_SNAPSHOTS"] != nil {
            UserDefaults.standard.register(defaults: GlassAppearanceDefaults.bundled)
            AppearancePreferences.shared.invalidate()
        }
        let sample = TorrentTestSessionState()
        let model = sample.model
        await model.refresh(sourceID: model.localSourceID)
        let record = try #require(model.allTorrentRecords.first { $0.name == "Archive" })
        let inspector = TorrentInspectorView(model: model, platformIntegration: UnavailableGlassPlatformIntegration.shared,
            sourceID: model.localSourceID, selectedRecord: record, selectedTorrentGroup: nil)
        let window = NSWindow(contentRect: .init(x: -2500, y: -2500, width: dark ? 340 : 260, height: 440),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: inspector.environment(\.colorScheme, dark ? .dark : .light)
            .background(Color(nsColor: .windowBackgroundColor)))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        #expect(model.selectedTorrentDetails == nil)
        func containsSpinner(_ view: NSView) -> Bool {
            if view is NSProgressIndicator { return true }
            for child in view.subviews where containsSpinner(child) { return true }
            return false
        }
        #expect(!containsSpinner(host))
        if let directory = ProcessInfo.processInfo.environment["GLASS_INSPECTOR_SNAPSHOTS"] {
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let data = try #require(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(dark ? "dark.png" : "light.png"))
        }
        await model.loadDetails(for: record.summary, sourceID: model.localSourceID)
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if model.selectedTorrentDetails?.files.count == 3 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.selectedTorrentDetails?.files.count == 3)
    }
}

@MainActor @Observable private final class LibrarySelection { var id: String? }

@MainActor
private func withLibrary(_ exercise: @MainActor (NSView, NSTableView, NSScrollView, LibrarySelection, TorrentListPresentationModel) async throws -> Void) async throws {
    _ = NSApplication.shared
    let sample = TorrentTestSessionState()
    let model = sample.model
    let records = (0..<250).map { id in
        TorrentRecord(TorrentSummary(id: id, hashString: "fixture-\(id)", name: "Movie \(id).mkv", status: 0,
            percentDone: id < 100 ? 0.5 : 1, rateDownload: 0, rateUpload: 0, sizeWhenDone: 100,
            leftUntilDone: id < 100 ? 50 : 0, eta: -1, uploadRatio: 0, peersConnected: nil, downloadDir: nil),
            sourceID: model.localSourceID)
    }
    let selection = LibrarySelection()
    let presentation = TorrentListPresentationModel()
    let list = TorrentListView(model: model, platformIntegration: UnavailableGlassPlatformIntegration.shared,
        records: records, drafts: [], structureRevision: 1, pendingRenameNames: [:], pendingRenameOldNames: [:],
        selection: Binding(get: { selection.id }, set: { selection.id = $0 }), presentation: presentation,
        revealSelectionToken: UUID(), remove: { _, _, _ in },
        // Like GlassRootView, the owner of the Delete action also owns the presentation.
        removeSelected: { _ in _ = presentation.rows },
        reportCompletionVisibility: { _, _, _ in })
    let window = NSWindow(contentRect: .init(x: -2500, y: -2500, width: 680, height: 540),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let host = NSHostingView(rootView: list)
    defer { window.contentView = nil; window.close() }
    window.contentView = host
    func findTable(_ view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for child in view.subviews { if let table = findTable(child) { return table } }
        return nil
    }
    for _ in 0..<100 {
        host.layoutSubtreeIfNeeded()
        if let table = findTable(host), table.numberOfRows >= records.count { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    let table = try #require(findTable(host))
    try #require(table.numberOfRows >= records.count)
    let scroll = try #require(table.enclosingScrollView)
    try await exercise(host, table, scroll, selection, presentation)
}

@MainActor
struct LibraryLifecycleTests {
    @Test func flingAndClose() async throws {
        weak var oldHost: NSView?
        weak var oldTable: NSTableView?
        weak var oldWindow: NSWindow?
        weak var retained: TorrentListPresentationModel?
        try await withLibrary { host, table, scroll, _, presentation in
            retained = presentation
            oldHost = host
            oldTable = table
            oldWindow = host.window
            let clip = scroll.contentView
            let origin = clip.bounds.origin
            func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
                if let match = view as? T { return match }
                for child in view.subviews { if let match = find(type, in: child) { return match } }
                return nil
            }
            func move(_ y: CGFloat) {
                clip.scroll(to: CGPoint(x: origin.x, y: y))
                scroll.reflectScrolledClipView(clip)
                host.layoutSubtreeIfNeeded()
            }
            let surface = try #require(find(HeaderViewportSurface.self, in: host))
            let effect = try #require(find(NSVisualEffectView.self, in: surface))
            move(origin.y + 420)
            #expect(!effect.isHidden)
            move(origin.y + 840)
            move(origin.y)
            #expect(effect.isHidden)
            #expect(clip.bounds.origin == origin)
            func visibleArtwork() -> Bool {
                let rows = table.rows(in: table.visibleRect)
                guard rows.location != NSNotFound, rows.length > 2,
                      let row = table.rowView(atRow: rows.location + 2, makeIfNecessary: false) else { return false }
                return find(ArtworkAnchorView.self, in: row) != nil
            }
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(10))
                host.layoutSubtreeIfNeeded()
                if visibleArtwork() { break }
            }
            #expect(visibleArtwork())
        }
        for _ in 0..<100 {
            if retained == nil, oldHost == nil, oldTable == nil, oldWindow == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(oldHost == nil)
        #expect(oldTable == nil)
        #expect(oldWindow == nil)
        #expect(retained == nil)
    }
}
