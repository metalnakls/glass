import AppKit
import SwiftUI
import Testing
@testable import GlassRemoteUI

@MainActor @Suite("Artwork surface sizing without windows")
struct TorrentArtworkSurfaceSizingTests {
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
