import AppKit
import SwiftUI
import Testing
@testable import GlassRemoteUI

@MainActor @Suite("Artwork surface sizing without windows")
struct TorrentArtworkSurfaceSizingTests {
    @Test("fast scrolling releases the nested artwork host and restores it in the same slot")
    func scrollHandoff() async throws {
        _ = NSApplication.shared
        let activity = TorrentScrollActivity()
        let owner = TorrentViewModeTransition()
        let window = NSWindow(contentRect: CGRect(x: -2000, y: -2000, width: 36, height: 42),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: Color.red.torrentArtworkFrame(.regular)
            .modifier(TorrentArtworkSurface(slot: .regular))
            .environment(\.torrentArtworkTransition, .init(owner: owner, id: "sample", mode: .regular))
            .environment(activity))
        window.contentView = host
        func hasAnchor(_ view: NSView) -> Bool {
            if view is ArtworkAnchorView { return true }
            for child in view.subviews where hasAnchor(child) { return true }
            return false
        }
        func verify(_ expected: Bool) async throws {
            for _ in 0..<50 {
                host.layoutSubtreeIfNeeded()
                if hasAnchor(host) == expected { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(hasAnchor(host) == expected)
            #expect(host.fittingSize == CGSize(width: 36, height: 42))
        }
        try await verify(true)
        activity.moved(to: 0)
        activity.moved(to: 420)
        try await verify(false)
        activity.reset()
        try await verify(true)
    }

    @Test("native artwork wrapper preserves explicit layout slots", arguments: TorrentArtworkSlot.allCases)
    func slots(_ slot: TorrentArtworkSlot) {
        let size: CGSize = switch slot {
        case .regular: CGSize(width: 36, height: 42)
        case .compact: CGSize(width: 16, height: 16)
        case .group: CGSize(width: 36, height: 48)
        case .grid: CGSize(width: 64, height: 56)
        }
        let owner = TorrentViewModeTransition()
        let host = NSHostingView(rootView: Color.red.frame(width: size.width, height: size.height)
            .modifier(TorrentArtworkSurface(slot: slot))
            .environment(\.torrentArtworkTransition, .init(owner: owner, id: "fixture", mode: .icons)))
        let fitting = host.fittingSize
        #expect(abs(fitting.width - size.width) < 0.01)
        #expect(abs(fitting.height - size.height) < 0.01)
    }
}
