import Foundation
import QuartzCore
import Testing
@testable import GlassRemoteUI

@MainActor @Suite("Artwork lookahead")
struct TorrentArtworkPreloaderTests {
    @Test("time spent laying out the arriving rows cannot exhaust the settle timer")
    func busyFrame() async throws {
        let activity = TorrentScrollActivity()
        // The last input was dispatched 300 ms ago, but the main actor has
        // only now finished its synchronous work for this scrolling step.
        let start = CACurrentMediaTime() - 0.3
        activity.moved(to: 0, now: start)
        activity.moved(to: 420, now: start + 0.01)
        await Task { @MainActor in }.value
        #expect(activity.fast)
        activity.reset()
    }

    @Test("wheel motion stays detailed, a fast reversal stays light, then detail returns once")
    func qualityHandoff() async throws {
        let activity = TorrentScrollActivity()
        var settled = 0
        activity.onSettle = { settled += 1 }
        let start = CACurrentMediaTime()
        activity.moved(to: 0, now: start)
        activity.moved(to: 5, now: start + 0.02)
        #expect(!activity.fast)
        activity.moved(to: 65, now: start + 0.04)
        #expect(activity.fast)
        activity.moved(to: 30, now: start + 0.06)
        #expect(activity.fast)
        for _ in 0..<100 where activity.fast { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!activity.fast && settled == 1)
        activity.moved(to: 520, now: CACurrentMediaTime())
        #expect(activity.fast)
        activity.reset()
        #expect(!activity.fast)
        try await Task.sleep(for: .milliseconds(160))
        #expect(settled == 1)
    }

    @Test("ends and empty lists never request invalid rows")
    func bounds() {
        #expect(TorrentArtworkPreloader.indices(visible: NSRange(location: 0, length: 2), count: 3) == [0, 1, 2])
        #expect(TorrentArtworkPreloader.indices(visible: NSRange(location: 2, length: 1), count: 3) == [2, 1, 0])
        #expect(TorrentArtworkPreloader.indices(visible: NSRange(location: NSNotFound, length: 0), count: 3).isEmpty)
        #expect(TorrentArtworkPreloader.indices(visible: NSRange(location: 0, length: 1), count: 0).isEmpty)
    }
}
