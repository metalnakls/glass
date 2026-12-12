import AppKit
import GlassRemoteCore
import GlassRemoteServices
import SwiftUI
import Testing
@testable import GlassRemoteUI

@Suite("Selection geometry")
struct TorrentListElevationTests {
    @MainActor @Observable final class Selection {
        var id: String?
    }

    @MainActor @Test("native List selection carries the same card between draft rows", arguments: [false, true])
    func productionSelection(dark: Bool) async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = RemoteAppModel(profileStore: FileProfileStore(fileURL: folder.appendingPathComponent("profiles.json")),
            credentialStore: KeychainCredentialStore(service: "GlassTests.Selection"))
        let drafts = ["Field Recordings", "Spring", "Elephants Dream", "Sintel"].map {
            TorrentAddDraft(id: UUID(), magnet: "magnet:?dn=" + $0.replacingOccurrences(of: " ", with: "%20"))
        }
        let state = Selection()
        let presentation = TorrentListPresentationModel()
        let fixture = TorrentListView(model: model, platformIntegration: UnavailableGlassPlatformIntegration.shared,
            records: [], drafts: drafts, structureRevision: 0, pendingRenameNames: [:], pendingRenameOldNames: [:],
            selection: Binding(get: { state.id }, set: { state.id = $0 }), presentation: presentation,
            revealSelectionToken: UUID(), remove: { _, _, _ in }, removeSelected: { _ in })
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 540, height: 420),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: fixture.environment(\.colorScheme, dark ? .dark : .light))
        window.contentView = host
        func findTable(_ view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            return view.subviews.lazy.compactMap { findTable($0) }.first
        }
        for _ in 0..<80 {
            host.layoutSubtreeIfNeeded()
            if findTable(host)?.numberOfRows == 5 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let table = try #require(findTable(host))
        let surface = try #require(table.subviews.compactMap { $0 as? TorrentSelectionSurface }.first)
        for id in [drafts[0].listID, drafts[2].listID, drafts[1].listID] {
            let row = try #require(presentation.layout.rowIndices[id])
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            for _ in 0..<50 {
                try await Task.sleep(for: .milliseconds(10))
                host.layoutSubtreeIfNeeded()
                if state.id == id && surface.alphaValue == 1 && surface.frame.midY == table.rect(ofRow: row).midY { break }
            }
            #expect(state.id == id)
            #expect(surface.alphaValue == 1)
            #expect(surface.frame.midY == table.rect(ofRow: row).midY)
            #expect(table.subviews.compactMap { $0 as? TorrentSelectionSurface } == [surface])
            #expect(table.selectionHighlightStyle == .none)
        }
    }

    @MainActor private final class Rows: NSObject, NSTableViewDataSource {
        func numberOfRows(in tableView: NSTableView) -> Int { 7 }
        func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int) -> Any? { "Row \(row)" }
    }

    @MainActor @Test("selection follows native rows through resize, recycling, scrolling and height changes")
    func nativeSelectionGeometry() async throws {
        _ = NSApplication.shared
        let rows = Rows()
        let table = NSTableView(frame: CGRect(x: 0, y: 0, width: 400, height: 400))
        let column = NSTableColumn(identifier: .init("name"))
        column.width = 400
        table.addTableColumn(column)
        table.headerView = nil; table.rowHeight = 48; table.dataSource = rows
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        let window = NSWindow(contentRect: table.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(scroll); scroll.documentView = table; table.reloadData()
        let controller = TorrentListElevationController()
        table.gridStyleMask = [.solidHorizontalGridLineMask]
        controller.attach(table)
        #expect(table.gridStyleMask.isEmpty)
        #expect(table.selectionHighlightStyle == .none)
        defer { controller.detach(); window.close() }
        let surface = try #require(table.subviews.compactMap { $0 as? TorrentSelectionSurface }.first)
        #expect(surface.hitTest(.zero) == nil)
        let layer = try #require(surface.layer)
        controller.setSelection(.init(id: "a", row: 1, rowCount: 7))
        let shadow = try #require(layer.sublayers?.first)
        let path = try #require(shadow.shadowPath)
        controller.setSelection(.init(id: "b", row: 2, rowCount: 7))
        #expect(layer.mask == nil)
        #expect(shadow.shadowPath === path)
        #expect(layer.animation(forKey: "glide") != nil || ReduceMotion.enabled)
        // A scroll during a selection change must carry the moving card intact.
        let before = scroll.contentView.convert(surface.bounds, from: surface).minY - scroll.contentView.bounds.minY
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 24))
        NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        let after = scroll.contentView.convert(surface.bounds, from: surface).minY - scroll.contentView.bounds.minY
        #expect(after == before - 24)
        #expect(layer.animation(forKey: "glide") != nil || ReduceMotion.enabled)
        #expect(shadow.shadowPath === path)
        #expect(shadow.frame == surface.bounds)
        #expect(surface.frame.minY == table.rect(ofRow: 2).minY + 3)
        // The already queued native layout pass must not cancel a glide either.
        NotificationCenter.default.post(name: NSView.frameDidChangeNotification, object: table)
        for _ in 0..<4 { await Task.yield() }
        #expect(layer.animation(forKey: "glide") != nil || ReduceMotion.enabled)

        // Retarget in flight. Only one parent moves and the children keep their local paths.
        for row in [3, 1, 2] {
            controller.setSelection(.init(id: ["", "a", "b", "c"][row], row: row, rowCount: 7))
            #expect(surface.frame.midY == table.rect(ofRow: row).midY)
            #expect(layer.animation(forKey: "glide") != nil || ReduceMotion.enabled)
            #expect(layer.sublayers?.allSatisfy { $0.animation(forKey: "glide") == nil } == true)
            #expect(shadow.shadowPath === path)
        }
        controller.configureGeometry(TorrentCardGeometry(leading: 20, trailing: 20))
        table.setFrameSize(CGSize(width: 450, height: table.frame.height))
        for _ in 0..<4 { await Task.yield() }
        #expect(surface.frame.minX == 20)
        #expect(surface.frame.width == table.bounds.width - 40)
        #expect(shadow.shadowPath?.boundingBox == surface.bounds)
        #expect(shadow.shadowPath !== path)
        // A transient recycled row view must not determine selection geometry.
        let anchor = TorrentListTableAnchor.Anchor(frame: CGRect(x: 20, y: 230, width: 90, height: 100))
        anchor.controller = controller
        table.addSubview(anchor)
        anchor.frame = .zero
        #expect(surface.frame.minY == table.rect(ofRow: 2).minY + 3)
        #expect(surface.frame.height == table.rect(ofRow: 2).height - 6)
        controller.setSelection(.init(id: "b", row: 6, rowCount: 7))
        #expect(surface.frame.minY == table.rect(ofRow: 6).minY + 3)
        #expect(layer.animation(forKey: "glide") == nil)
        table.rowHeight = 60
        table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<7))
        controller.scheduleRefresh()
        for _ in 0..<4 { await Task.yield() }
        #expect(surface.frame.minY == table.rect(ofRow: 6).minY + 3)
        #expect(surface.frame.height == table.rect(ofRow: 6).height - 6)
        #expect(shadow.frame == surface.bounds)

        controller.setSwiping("a")
        #expect(surface.alphaValue == 1)
        controller.setSwiping("b")
        #expect(surface.alphaValue == 0)
        controller.setSwiping(nil)
        #expect(surface.alphaValue == 1)
        controller.setReordering(true)
        #expect(surface.alphaValue == 0)
        controller.setReordering(false)
        #expect(surface.alphaValue == 1)
        controller.setSelection(.init(id: "b", row: 6, rowCount: 8))
        #expect(surface.alphaValue == 0)
        controller.setSelection(.init(id: "b", row: 6, rowCount: 7))
        #expect(surface.alphaValue == 1)
        controller.setSelection(.init(id: nil, row: nil, rowCount: 7))
        #expect(surface.alphaValue == 0)
        #expect(layer.animation(forKey: "fade") != nil || ReduceMotion.enabled)
        controller.detach()
        #expect(surface.superview == nil)
        #expect(layer.animation(forKey: "fade") == nil)
    }

    @MainActor @Test("live Tune values reach a single card in both appearances", arguments: [false, true])
    func selectionStyle(dark: Bool) throws {
        _ = NSApplication.shared
        let surface = TorrentSelectionSurface()
        let rect = CGRect(x: 10, y: 20, width: 320, height: 56)
        var settings = TorrentShadowSettings(easeIn: 0, hdrWhite: 0.25, hdrSoftness: 6, hdrSpread: 4,
            isDark: dark, highlightColorLight: "FFFFFF", highlightColorDark: "232323", increasedContrast: true)
        surface.show(rect, settings: settings, animated: false, viewport: rect)
        let layer = try #require(surface.layer)
        let children = try #require(layer.sublayers)
        let face = try #require(children.first { $0.backgroundColor != nil })
        let glow = try #require(children.last)
        #expect(face.backgroundColor == HeaderFadeColor.decode(dark ? "232323" : "FFFFFF").cgColor)
        #expect(glow.borderWidth == 1)
        #expect(glow.shadowRadius == 6)
        let components = try #require(glow.shadowColor?.components)
        #expect(dark ? components[0] < 1 : components[0] > 1)
        #expect(glow.shadowPath?.boundingBox == surface.bounds.insetBy(dx: -4, dy: -4))
        #expect(glow.preferredDynamicRange == .high)
        #expect(!glow.isHidden)
        #expect(layer.animation(forKey: "fade") == nil)
        settings.increasedContrast = false
        settings.hdrWhite = 0
        settings.bottomStrength = 0.48
        surface.show(rect.offsetBy(dx: 0, dy: 5), settings: settings, animated: true, viewport: rect)
        #expect(layer.animation(forKey: "glide") == nil)
        #expect(glow.borderWidth == 0)
        #expect(glow.isHidden)
        #expect(children[1].shadowOpacity == 0.48)
        #expect(layer.sublayers == children)
    }

    @MainActor @Test("the shared card envelope contains every tuned icon pose")
    func artworkEnvelope() {
        for role in [TorrentIconRole.folder, .fan, .artwork, .document] {
            for position in 0..<5 {
                let pose = TorrentIconPose.forRole(role, position: position)
                let extent = pose.scale * (18 * abs(cos(pose.angle)) + 21 * abs(sin(pose.angle)))
                let left = 18 + pose.x - extent
                #expect(left >= -TorrentIconPose.leadingOverflow - 0.001)
            }
        }
    }
}
