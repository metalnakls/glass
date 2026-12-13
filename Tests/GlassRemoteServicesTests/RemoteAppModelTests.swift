import Foundation
import GlassRemoteCore
import Observation
@testable import GlassRemoteServices
import Testing

@MainActor
@Suite("Remote app model")
struct RemoteAppModelTests {
    @Test("Flat show folders recover distinct seasons without saved names", arguments: ["Fargo", "The Walking Dead"])
    func recoverFlatSeasons(title: String) async throws {
        let client = StubRPCClient()
        let model = makeModel(profile: makeProfile(), factory: StubRPCClientFactory { _ in client })
        let records = (1...3).map { number in
            TorrentSummary(id: number, hashString: "show-\(number)", name: title, status: number == 2 ? 4 : 0,
                percentDone: number == 3 ? 1 : 0, rateDownload: 0, rateUpload: 0,
                sizeWhenDone: 100, leftUntilDone: number == 3 ? 0 : 100, eta: -1, uploadRatio: 0,
                peersConnected: nil, downloadDir: "/library", fileCount: 2)
        }
        await client.setFetchTorrents(records)
        await model.refresh()
        for _ in 0..<50 where model.torrentRecords.contains(where: { $0.season == nil }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.torrentRecords.compactMap { $0.season?.season } == [1, 2, 3])
        await model.refresh()
        #expect(model.torrentRecords.compactMap { $0.season?.title } == [title, title, title])
        #expect(await client.fetchTorrentFilesCount == 3)
        #expect(await client.renamedPaths.isEmpty)
        #expect(model.selectedTorrentDetails == nil)
    }

    @Test("local display aliases still rename the physical download")
    func localAliasRenamesPhysicalFolder() async throws {
        let local = StubLocalTransmissionSession()
        let store = MemoryProfileStore(profiles: [])
        let model = RemoteAppModel(profileStore: store, credentialStore: MemoryCredentialStore(password: ""),
            rpcClientFactory: StubRPCClientFactory().make(config:), localSessionFactory: { local })
        try store.saveTorrentDisplayNames([TorrentRecord.identity(sourceID: model.localSourceID, hashString: "local-hash"):
            .init(rootName: "Local", displayName: "Pretty Name")])
        // Load the alias through the same persisted path as a restarted app.
        let restarted = RemoteAppModel(profileStore: store, credentialStore: MemoryCredentialStore(password: ""),
            rpcClientFactory: StubRPCClientFactory().make(config:), localSessionFactory: { local })
        await restarted.refresh(sourceID: restarted.localSourceID)
        let record = try #require(restarted.allTorrentRecords.first)
        #expect(record.displayName == "Pretty Name")
        _ = await restarted.rename(record.summary, to: "New Folder", sourceID: restarted.localSourceID)
        #expect(await local.renamedPaths == [.init(path: "Local", name: "New Folder")])
        _ = await restarted.locateData(record.summary, at: "/Users/me/Downloads/Located Folder", sourceID: restarted.localSourceID)
        #expect(await local.renamedPaths.last == .init(path: "Located Folder", name: "Pretty Name"))
    }

    @Test("repeated preparation cannot acknowledge a queue that was never saved")
    func repeatedPreparationRequiresDurability() throws {
        let profile = makeProfile(), store = MemoryProfileStore(profiles: [makeProfile()])
        let model = RemoteAppModel(profileStore: store, credentialStore: MemoryCredentialStore(password: "secret"),
            rpcClientFactory: StubRPCClientFactory().make(config:))
        let id = UUID()
        store.rejectQueueWrites()
        for _ in 0..<2 {
            #expect(!model.prepareTorrentAddition(id: id, sourceID: profile.id, name: "Show", size: 1,
                fileCount: 1, downloadDirectory: "/downloads", namingPlan: nil, data: Data([1])))
        }
        #expect(try store.loadTorrentAddQueue().isEmpty)
        #expect(model.allTorrentRecords.count == 1)
    }

    @Test("Smart Rename uses the established series root, ignoring unsubmitted additions", arguments: [false, true])
    func smartRenameReusesSeriesRoot(hasExisting: Bool) async throws {
        let profile = makeProfile(), client = StubRPCClient()
        let model = makeModel(profile: profile, factory: StubRPCClientFactory { _ in client })
        let state = try #require(model.sources.first { $0.id == profile.id })
        if hasExisting { state.records = [TorrentRecord(.init(id: 3, hashString: "existing", name: "The Walking Dead", status: 6,
            percentDone: 1, rateDownload: 0, rateUpload: 0, sizeWhenDone: 100, leftUntilDone: 0,
            eta: -1, uploadRatio: 0, peersConnected: nil, downloadDir: "/downloads", fileCount: 16),
            sourceID: profile.id, season: .init(title: "The Walking Dead", season: 3))] }
        #expect(model.prepareTorrentAddition(id: UUID(), sourceID: profile.id, name: "The Walking Dead", size: 100,
            fileCount: 16, downloadDirectory: "/downloads", namingPlan: .init(rootName: "The Walking Dead", pathRenames: [],
                season: .init(title: "The Walking Dead", season: 5))))
        let details = TorrentDetails(id: 4, hashString: "hash-1", name: "Walking.Dead.S04.1080p",
            downloadDir: "/downloads", files: [.init(name: "Walking.Dead.S04.1080p/S04E01.mkv", length: 10, bytesCompleted: 10)])
        await model.smartRename(details, sourceID: profile.id)
        #expect(await client.renamedPaths.last == .init(path: details.name, name: hasExisting ? "The Walking Dead" : "Walking Dead"))
    }

    @Test("duplicate season adds neither rename nor change the existing transfer state", arguments: [false, true])
    func duplicateSeasonIsUntouched(paused: Bool) async throws {
        let profile = makeProfile(), client = StubRPCClient()
        await client.setAddTorrentWasDuplicate(true)
        let model = makeModel(profile: profile, factory: StubRPCClientFactory { _ in client })
        let id = UUID()
        #expect(model.prepareTorrentAddition(id: id, sourceID: profile.id, name: "Walking Dead", size: 100,
            fileCount: 16, downloadDirectory: "/downloads", namingPlan: .init(rootName: "Walking Dead", pathRenames: [],
                season: .init(title: "Walking Dead", season: 4)), data: Data([1]), startPaused: paused))
        #expect(await model.retryTorrentAddition(id))
        #expect(await client.renamedPaths.isEmpty)
        #expect(await client.stoppedIDs.isEmpty)
        #expect(await client.startRequests.isEmpty)
    }

    @Test("a server-side series alias repair preserves the season across refresh and restart")
    func repairedSeasonRootKeepsIdentity() async throws {
        let profile = makeProfile(), client = StubRPCClient()
        let store = MemoryProfileStore(profiles: [profile])
        let key = TorrentRecord.identity(sourceID: profile.id, hashString: "hash-1")
        try store.saveTorrentDisplayNames([key: .init(rootName: "Walking Dead", displayName: "Walking Dead",
            season: .init(title: "Walking Dead", season: 4))])
        try await client.renamePath(id: "hash-1", path: "Spider-Noir", name: "The Walking Dead")
        for _ in 0..<2 {
            let model = RemoteAppModel(profileStore: store, credentialStore: MemoryCredentialStore(password: "secret"),
                rpcClientFactory: StubRPCClientFactory { _ in client }.make(config:))
            await model.refresh()
            let record = try #require(model.torrentRecords.first)
            #expect(record.displayName == "The Walking Dead")
            #expect(record.season == .init(title: "The Walking Dead", season: 4))
        }
        try await client.renamePath(id: "hash-1", path: "The Walking Dead", name: "Other Show")
        let model = RemoteAppModel(profileStore: store, credentialStore: MemoryCredentialStore(password: "secret"),
            rpcClientFactory: StubRPCClientFactory { _ in client }.make(config:))
        await model.refresh()
        #expect(model.torrentRecords.first?.season == nil)
        #expect(model.torrentRecords.first?.displayName == nil)
    }

    @Test("season naming finishes before transfer starts and preserves paused imports", arguments: [false, true])
    func seasonNamingBeforeStart(paused: Bool) async throws {
        let profile = makeProfile(), client = StubRPCClient()
        let model = makeModel(profile: profile, factory: StubRPCClientFactory { _ in client })
        let id = UUID(), child = TorrentPathRename(path: "Spider-Noir/Old.mkv", name: "S04E01.mkv")
        #expect(model.prepareTorrentAddition(id: id, sourceID: profile.id, name: "Walking Dead", size: 100,
            fileCount: 16, downloadDirectory: "/downloads",
            namingPlan: .init(rootName: "Walking Dead", pathRenames: [child], season: .init(title: "Walking Dead", season: 4)),
            data: Data([1]), startPaused: paused))
        await client.setRenameFailurePath(child.path)
        #expect(!(await model.retryTorrentAddition(id)))
        #expect(await client.stoppedIDs == ["hash-1"])
        #expect(await client.startRequests.isEmpty)
        await client.setRenameFailurePath(nil)
        #expect(await model.retryTorrentAddition(id))
        #expect(await client.addedFiles.count == 1)
        #expect(await client.startRequests == (paused ? [] : [["hash-1"]]))
    }

    @Test("existing show folders determine the submitted root", arguments: [false, true])
    func existingSeasonRootReachesProvider(legacy: Bool) async throws {
        let profile = makeProfile(), client = StubRPCClient()
        let model = makeModel(profile: profile, factory: StubRPCClientFactory { _ in client })
        let state = try #require(model.sources.first { $0.id == profile.id })
        state.records = [TorrentRecord(
            TorrentSummary(id: 3, hashString: "existing", name: legacy ? "Season 3" : "The Walking Dead", status: 6,
                percentDone: 1, rateDownload: 0, rateUpload: 0, sizeWhenDone: 100, leftUntilDone: 0,
                eta: -1, uploadRatio: 0, peersConnected: nil,
                downloadDir: legacy ? "/downloads/The Walking Dead" : "/downloads", fileCount: 16),
            sourceID: profile.id, season: legacy ? nil : .init(title: "The Walking Dead", season: 3))]
        let child = TorrentPathRename(path: "Spider-Noir/Old.mkv", name: "S04E01.mkv")
        #expect(await model.addTorrentFile(Data([1]), downloadDirectory: "/downloads",
            namingPlan: .init(rootName: "Walking Dead", pathRenames: [child], displayName: "Walking Dead",
                season: .init(title: "Walking Dead", season: 4)), sourceID: profile.id))
        #expect(await client.addedFiles.first?.directory == "/downloads")
        #expect(await client.renamedPaths == [child, .init(path: "Spider-Noir", name: "The Walking Dead")])
    }

    @Test("series matching respects source, destination, and explicit names")
    func independentSeasonDestinations() throws {
        let profile = makeProfile()
        let store = MemoryProfileStore(profiles: [profile])
        let model = RemoteAppModel(profileStore: store, credentialStore: MemoryCredentialStore(password: "secret"),
            rpcClientFactory: StubRPCClientFactory().make(config:))
        func enqueue(_ title: String, source: UUID, directory: String, season: Bool = true) {
            #expect(model.prepareTorrentAddition(id: UUID(), sourceID: source, name: title, size: 100, fileCount: 16,
                downloadDirectory: directory, namingPlan: .init(rootName: title, pathRenames: [],
                    season: season ? .init(title: title, season: 4) : nil)))
        }
        enqueue("The Walking Dead", source: profile.id, directory: "/downloads")
        enqueue("Walking Dead", source: UUID(), directory: "/downloads")
        enqueue("Walking Dead", source: profile.id, directory: "/other")
        enqueue("Walking Dead", source: profile.id, directory: "/downloads", season: false)
        enqueue("My Show", source: profile.id, directory: "/downloads")
        #expect(try store.loadTorrentAddQueue().map { $0.namingPlan?.rootName }
            == ["The Walking Dead", "Walking Dead", "Walking Dead", "Walking Dead", "My Show"])
    }

    @Test("seasons reuse the first queued show's physical root despite a missing article", arguments: [false, true])
    func seasonAdditionsSharePhysicalRoot(reverse: Bool) throws {
        let profile = makeProfile()
        let store = MemoryProfileStore(profiles: [profile])
        let model = RemoteAppModel(profileStore: store, credentialStore: MemoryCredentialStore(password: "secret"),
            rpcClientFactory: StubRPCClientFactory().make(config:))
        let titles = reverse ? ["Walking Dead", "The Walking Dead"] : ["The Walking Dead", "Walking Dead"]
        for (index, title) in titles.enumerated() {
            #expect(model.prepareTorrentAddition(id: UUID(), sourceID: profile.id, name: title, size: 100,
                fileCount: 16, downloadDirectory: "/downloads",
                namingPlan: .init(rootName: title, pathRenames: [], displayName: title,
                    season: .init(title: title, season: index + 3))))
        }
        let entries = try store.loadTorrentAddQueue()
        #expect(entries.map { $0.namingPlan?.rootName } == [titles[0], titles[0]])
        #expect(entries.map(\.downloadDirectory) == ["/downloads", "/downloads"])
        #expect(entries.map { $0.namingPlan?.season?.season } == [3, 4])
    }

    @Test("queued and failed Add removal leaves siblings alone and never sends placeholder IDs")
    func removeQueuedAndFailedAdds() async throws {
        let profile = makeProfile(), client = StubRPCClient()
        let model = makeModel(profile: profile, factory: StubRPCClientFactory { _ in client })
        let queued = UUID(), failed = UUID(), sibling = UUID()
        for id in [queued, failed, sibling] {
            #expect(model.prepareTorrentAddition(id: id, sourceID: profile.id, name: "Season", size: 100,
                fileCount: 1, downloadDirectory: nil, namingPlan: nil, data: Data([1])))
        }
        await client.setAddTorrentError(TestError.failed)
        #expect(!(await model.retryTorrentAddition(failed)))
        #expect(await model.removeTorrentAddition(queued, deleteData: false))
        #expect(await model.removeTorrentAddition(failed, deleteData: true))
        #expect(model.allTorrentRecords.compactMap(\.additionID) == [sibling])
        #expect(await client.removedIDs.isEmpty)
        #expect(!(await model.retryTorrentAddition(queued)))
        #expect(!model.prepareTorrentAddition(id: queued, sourceID: profile.id, name: "Stale batch callback", size: 100,
            fileCount: 1, downloadDirectory: nil, namingPlan: nil, data: Data([1])))
    }

    @Test("removing an accepted Add with failed setup addresses its real transfer")
    func removeAcceptedFailedAdd() async throws {
        let profile = makeProfile(), client = StubRPCClient()
        let model = makeModel(profile: profile, factory: StubRPCClientFactory { _ in client })
        let id = UUID()
        await client.setRenameFailurePath("Spider-Noir/Old.mkv")
        #expect(model.prepareTorrentAddition(id: id, sourceID: profile.id, name: "Season", size: 100,
            fileCount: 1, downloadDirectory: nil,
            namingPlan: TorrentAddNamingPlan(rootName: "Spider Noir", pathRenames: [TorrentPathRename(path: "Spider-Noir/Old.mkv", name: "New.mkv")]), data: Data([1])))
        #expect(!(await model.retryTorrentAddition(id)))
        #expect(await model.removeTorrentAddition(id, deleteData: true))
        #expect(await client.removedIDs == ["hash-1"])
        #expect(await client.removalDataFlags == [true])
        #expect(!model.allTorrentRecords.contains { $0.additionID == id })
    }

    @Test("failed polling backs off to a cap and healthy polling keeps its cadence")
    func refreshBackoffIntervals() {
        #expect(RemoteAppModel.autoRefreshInterval(isActive: true, failures: 0) == .seconds(2))
        #expect(RemoteAppModel.autoRefreshInterval(isActive: false, failures: 0) == .seconds(10))
        #expect((1...7).map { RemoteAppModel.autoRefreshInterval(isActive: true, failures: $0) }
            == [2, 4, 8, 16, 32, 60, 60].map { Duration.seconds($0) })
    }

    @Test("overlapping artwork and inspector requests share one read", .timeLimit(.minutes(1)))
    func overlappingFileReads() async throws {
        let profile = makeProfile(), client = StubRPCClient()
        let model = makeModel(profile: profile, factory: StubRPCClientFactory { _ in client })
        await model.refresh()
        let torrent = try #require(model.torrents.first)
        await model.loadDetails(for: torrent)
        model.setVisibleTorrentDetailSections([.files], forHashString: torrent.hashString)
        await client.pauseNextFileResponse()
        let inspector = Task { await model.loadDetailSection(.files, forHashString: torrent.hashString) }
        await client.waitForPausedFileResponse()
        let release = Task { await client.releaseFileResponse() }
        let artwork = try await model.fetchFilesOnly(hashString: torrent.hashString, sourceID: profile.id)
        await release.value
        await inspector.value
        #expect(artwork == model.selectedTorrentDetails?.files)
        #expect(await client.fetchTorrentFilesCount == 1)
        _ = try await model.fetchFilesOnly(hashString: torrent.hashString, sourceID: profile.id)
        #expect(await client.fetchTorrentFilesCount == 2)
    }

    @Test("an empty delta keeps the library and avoids rebuilding the episode index")
    func idleDelta() async throws {
        let profile = makeProfile(), client = StubRPCClient()
        let model = makeModel(profile: profile, factory: StubRPCClientFactory { _ in client })
        var publications = 0
        model.setYinaEpisodePublisher { source, _, _, _ in
            if source == profile.id { publications += 1 }
        }
        // Registration immediately delivers the existing source, before its first poll.
        publications = 0
        await model.refresh(sourceID: profile.id)
        let first = try #require(model.torrentRecords.first)
        await client.setRecentlyActiveUpdate(.delta(changed: [], removedIDs: []))
        await model.refresh(sourceID: profile.id)
        #expect(model.torrentRecords.first === first)
        #expect(publications == 1)
        await client.setRecentlyActiveUpdate(.delta(changed: [], removedIDs: [first.summary.id]))
        await model.refresh(sourceID: profile.id)
        #expect(model.torrentRecords.isEmpty)
        #expect(publications == 2)
    }

    @Test("unchanged refresh preserves the cache checkpoint")
    func unchangedCacheCheckpoint() async throws {
        let profile = makeProfile()
        let store = MemoryProfileStore(profiles: [profile])
        let model = RemoteAppModel(profileStore: store,
            credentialStore: MemoryCredentialStore(password: "secret"),
            rpcClientFactory: StubRPCClientFactory().make(config:))
        await model.refresh()
        model.setApplicationActive(false)
        await model.waitForTorrentCacheWrites()
        let initial = try store.loadTorrentCache()
        await model.refresh()
        model.setApplicationActive(false)
        await model.waitForTorrentCacheWrites()
        #expect(try store.loadTorrentCache() == initial)
        #expect(store.torrentCacheSaveCount == 1)
    }

    @Test("magnet previews share metadata without submitting a download", .timeLimit(.minutes(1)))
    func magnetPreviewDoesNotAdd() async throws {
        let local = StubLocalTransmissionSession(), client = StubRPCClient()
        let (data, magnet) = magnetFixture()
        await local.setMetadata(data, held: true)
        let model = makeModel(profiles: [makeProfile()], factory: StubRPCClientFactory { _ in client }, localSession: local)
        let first = Task { try await model.resolveMagnetMetainfo(magnet) }
        await local.waitForMetadataRequest()
        let second = Task { try await model.resolveMagnetMetainfo(magnet) }
        await Task.yield()
        #expect(await local.metadataRequestCount == 1)
        #expect(await client.addedFiles.isEmpty)
        #expect(await local.addedFiles.isEmpty)
        await local.releaseMetadata()
        #expect(try await first.value == data)
        #expect(try await second.value == data)
    }

    @Test("early magnet Add persists its destination and resolves without blocking file additions", .timeLimit(.minutes(1)))
    func earlyMagnetAddContinuesAfterDismissal() async throws {
        let profile = makeProfile(), local = StubLocalTransmissionSession(), client = StubRPCClient()
        let (data, magnet) = magnetFixture()
        await local.setMetadata(data, held: true)
        let store = MemoryProfileStore(profiles: [profile])
        let model = RemoteAppModel(profileStore: store, credentialStore: MemoryCredentialStore(password: "secret"),
            rpcClientFactory: StubRPCClientFactory { _ in client }.make(config:), localSessionFactory: { local })
        let preview = Task { try await model.resolveMagnetMetainfo(magnet) }
        await local.waitForMetadataRequest()
        let id = try #require(model.enqueueMagnet(magnet, downloadDirectory: "/chosen", sourceID: profile.id, startPaused: true))
        #expect(try store.loadTorrentAddQueue().first?.downloadDirectory == "/chosen")
        #expect(try store.loadTorrentAddQueue().first?.magnet == magnet)
        #expect(try store.loadTorrentAddQueue().first?.name == "Example Movie.mkv")
        // This is the sheet-dismissal cleanup. Ownership has moved to the queue.
        model.cancelMagnetPreview(magnet)
        #expect(await model.addTorrentFile(Data([1]), downloadDirectory: "/other", sourceID: profile.id))
        #expect(await client.addedFiles.count == 1)
        await local.releaseMetadata()
        _ = try await preview.value
        #expect(await model.retryTorrentAddition(id))
        #expect(await local.metadataRequestCount == 1)
        #expect(await client.addedFiles.last?.data == data)
        #expect(await client.addedFiles.last?.directory == "/chosen")
        #expect(await client.renamedPaths.contains { $0.name == "Example Movie.mkv" })
    }

    @Test("canceling a magnet preview cancels the fetch and permits a fresh request", .timeLimit(.minutes(1)))
    func cancelMagnetPreview() async throws {
        let local = StubLocalTransmissionSession()
        let (data, magnet) = magnetFixture()
        await local.setMetadata(data, held: true)
        let model = makeModel(profiles: [], factory: StubRPCClientFactory { _ in StubRPCClient() }, localSession: local)
        let first = Task { try await model.resolveMagnetMetainfo(magnet) }
        await local.waitForMetadataRequest()
        model.cancelMagnetPreview(magnet)
        do { _ = try await first.value; Issue.record("Canceled preview returned metadata") }
        catch is CancellationError { }
        await local.setMetadata(data, held: false)
        #expect(try await model.resolveMagnetMetainfo(magnet) == data)
        #expect(await local.metadataRequestCount == 2)
        #expect(await local.addedFiles.isEmpty)
    }

    @Test("incorrect magnet metadata is rejected before any submission")
    func rejectIncorrectMagnetMetadata() async throws {
        let local = StubLocalTransmissionSession(), client = StubRPCClient()
        let (data, _) = magnetFixture()
        await local.setMetadata(data, held: false)
        let model = makeModel(profiles: [makeProfile()], factory: StubRPCClientFactory { _ in client }, localSession: local)
        let succeeded = await model.addMagnet("magnet:?xt=urn:btih:" + String(repeating: "0", count: 40),
            downloadDirectory: "/chosen", sourceID: makeProfile().id)
        #expect(!succeeded)
        #expect(model.allTorrentRecords.first?.additionPhase == .failed)
        #expect(await client.addedFiles.isEmpty)
    }

    @Test("inactive auto refresh finishes without opening local or remote connections")
    func inactiveAutoRefreshStops() async {
        let factory = StubRPCClientFactory()
        let local = StubLocalTransmissionSession()
        let model = makeModel(profiles: [makeProfile()], factory: factory, localSession: local)
        model.setApplicationActive(false)
        await model.runAutoRefresh()
        #expect(factory.createdCount == 0)
        #expect(await local.fetchSnapshotCount == 0)
    }

    @Test("activation starts polling and cancellation permits a fresh activation", .timeLimit(.minutes(1)))
    func autoRefreshActivationLifecycle() async {
        let client = StubRPCClient()
        let model = makeModel(profile: makeProfile(), factory: StubRPCClientFactory { _ in client })
        for count in 1...2 {
            model.setApplicationActive(true)
            let polling = Task { await model.runAutoRefresh() }
            await client.waitForTorrentFetch(count: count)
            model.setApplicationActive(false)
            polling.cancel()
            await polling.value
            #expect(await client.fetchTorrentsCount == count)
        }
    }

    @Test("group commands send all members in one request to their owning source")
    func batchedTransferCommands() async throws {
        let profile = makeProfile()
        let client = StubRPCClient()
        let model = makeModel(profile: profile, factory: StubRPCClientFactory { _ in client })
        await model.refresh(sourceID: profile.id)
        let first = try #require(model.torrentRecords.first?.summary)
        let second = TorrentSummary(id: 2, hashString: "hash-2", name: "Second", status: 0,
            percentDone: 0, rateDownload: 0, rateUpload: 0, sizeWhenDone: 100,
            leftUntilDone: 100, eta: -1, uploadRatio: 0, peersConnected: nil, downloadDir: nil)
        model.selectedProfileID = model.localSourceID
        #expect(await model.start([first, second], sourceID: profile.id))
        #expect(await model.stop([first, second], sourceID: profile.id))
        #expect(await client.startRequests == [["hash-1", "hash-2"]])
        #expect(await client.stopRequests == [["hash-1", "hash-2"]])
        #expect(await model.start([], sourceID: profile.id))
        #expect(await client.startRequests.count == 1)
    }

    @Test("adding rows survive stale snapshots and retire when the server row arrives")
    func pendingAdditionLifecycle() async throws {
        let profile = makeProfile()
        let client = StubRPCClient()
        let model = makeModel(profile: profile, factory: StubRPCClientFactory { _ in client })
        let id = UUID()
        model.prepareTorrentAddition(id: id, sourceID: profile.id, name: "New movie",
            size: 100, fileCount: 1, downloadDirectory: "/downloads", namingPlan: nil)
        let pending = try #require(model.allTorrentRecords.first)
        #expect(pending.isAdding)
        #expect(pending.summary.isUnfinished)
        let revision = model.libraryStructureRevision
        // An unrelated snapshot must not remove an unacknowledged addition.
        await model.refresh(sourceID: profile.id)
        #expect(model.allTorrentRecords.contains { $0 === pending })
        let added = await model.addTorrentFile(Data([1]), downloadDirectory: "/downloads",
            sourceID: profile.id, pendingAdditionID: id)
        #expect(added)
        #expect(model.acceptedAdditionIDs == [id])
        #expect(!model.allTorrentRecords.contains { $0.isAdding })
        #expect(model.libraryStructureRevision > revision)
        #expect(model.allTorrentRecords.filter { $0.hashString == "hash-1" }.count == 1)
    }

    @Test("failed additions retain their row and leave other pending rows alone")
    func failedPendingAddition() async throws {
        let profile = makeProfile()
        let client = StubRPCClient()
        await client.setAddTorrentError(TestError.failed)
        let model = makeModel(profile: profile, factory: StubRPCClientFactory { _ in client })
        let first = UUID(), second = UUID()
        for id in [first, second] {
            model.prepareTorrentAddition(id: id, sourceID: profile.id, name: "New movie",
                size: 100, fileCount: 1, downloadDirectory: "/downloads", namingPlan: nil)
        }
        let added = await model.addTorrentFile(Data([1]), downloadDirectory: "/downloads",
            sourceID: profile.id, pendingAdditionID: first)
        #expect(!added)
        #expect(model.acceptedAdditionIDs.isEmpty)
        #expect(model.allTorrentRecords.count == 2)
        #expect(model.allTorrentRecords.contains { $0.hashString == "adding:\(first.uuidString)" })
        #expect(model.allTorrentRecords.contains { $0.hashString == "adding:\(second.uuidString)" })
        #expect(model.errorMessage != nil)
    }

    @Test("offline Stall is durable, deduplicated, and has no modal error")
    func offlineStallIsRetained() async throws {
        let profile = makeProfile(), client = StubRPCClient()
        let store = MemoryProfileStore(profiles: [profile])
        let disposer = RecordingTorrentSourceFileDisposer()
        let model = RemoteAppModel(profileStore: store, credentialStore: MemoryCredentialStore(password: ""),
            torrentSourceFileDisposer: disposer, rpcClientFactory: { _ in client })
        await client.setAddTorrentError(URLError(.cannotConnectToHost))
        await client.setFetchTorrentsError(URLError(.cannotConnectToHost))
        let data = Data("d4:infod4:name4:Filmee".utf8)
        let source = URL(fileURLWithPath: "/tmp/offline-stall.torrent")
        for id in [UUID(), UUID()] {
            #expect(model.prepareTorrentAddition(id: id, sourceID: profile.id, name: "Film", size: 100,
                fileCount: 1, downloadDirectory: "/movies", namingPlan: nil, data: data,
                sourceURL: source, trashSourceOnSuccess: true, startPaused: true))
            #expect(await model.addTorrentFile(data, downloadDirectory: "/movies", sourceID: profile.id, pendingAdditionID: id))
        }
        #expect(model.errorMessage == nil)
        #expect(model.allTorrentRecords.count == 1)
        #expect(model.allTorrentRecords.first?.additionStartPaused == true)
        #expect(try store.loadTorrentAddQueue().first?.data == data)
        #expect(!disposer.trashedURLs.isEmpty)
        await client.setAddTorrentError(nil)
        await client.setFetchTorrentsError(nil)
        await model.refresh(sourceID: profile.id)
        for _ in 0..<100 where !(try store.loadTorrentAddQueue().isEmpty) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try store.loadTorrentAddQueue().isEmpty)
    }

    @Test("failed queue preserves complete submissions across relaunch")
    func failedQueueSurvivesRelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = makeProfile()
        let store = FileProfileStore(fileURL: directory.appendingPathComponent("profiles.json"))
        try store.saveProfiles([profile])
        let client = StubRPCClient()
        await client.setAddTorrentError(URLError(.notConnectedToInternet))
        let factory = StubRPCClientFactory { _ in client }
        let model = RemoteAppModel(profileStore: store, credentialStore: MemoryCredentialStore(password: "secret"), rpcClientFactory: factory.make(config:))
        let id = UUID(), next = UUID()
        let selection = TorrentAddFileSelection(filesWanted: [0], filesUnwanted: [1], priorityHigh: [0])
        let plan = TorrentAddNamingPlan(rootName: "Spider Noir", pathRenames: [TorrentPathRename(path: "Spider-Noir/01.mkv", name: "Episode 1.mkv")])
        let data = Data("d4:infod4:name11:Spider-Noiree".utf8)
        for job in [id, next] {
            #expect(model.prepareTorrentAddition(id: job, sourceID: profile.id, name: "Spider-Noir", size: 100,
                fileCount: 2, downloadDirectory: "/nas/movies", namingPlan: plan, data: data,
                fileSelection: selection, sourceURL: directory.appendingPathComponent("source.torrent")))
        }
        #expect(!(await model.retryTorrentAddition(id)))
        let restored = RemoteAppModel(profileStore: store, credentialStore: MemoryCredentialStore(password: "secret"), rpcClientFactory: factory.make(config:))
        #expect(restored.allTorrentRecords.count == 1)
        #expect(restored.allTorrentRecords.allSatisfy { $0.additionPhase == .failed })
        let saved = try store.loadTorrentAddQueue()
        #expect(saved.count == 1)
        #expect(saved[0].data == data)
        #expect(saved[0].fileSelection == selection)
        #expect(saved[0].namingPlan == plan)
        #expect(saved[0].sourceID == profile.id)
        #expect(saved[0].downloadDirectory == "/nas/movies")
        #expect(!(await restored.retryTorrentAddition(id)))
        #expect(restored.allTorrentRecords.filter { $0.isAdding }.count == 1)
        await client.setAddTorrentError(nil)
        #expect(await restored.retryTorrentAddition(id))
        #expect(try store.loadTorrentAddQueue().isEmpty)
        #expect(await client.addedFiles.last?.data == data)
        #expect(await client.addedFiles.last?.selection == selection)
    }

    @Test("a lost add reply is recovered from the server and finishes Smart Rename without re-adding")
    func lateAcceptedAdditionKeepsNamingPlan() async throws {
        let profile = makeProfile(), client = StubRPCClient()
        let data = Data("d4:infod4:name11:Spider-Noiree".utf8)
        // Use an identity derived from the original metainfo, not its display name.
        let expectedHash = "aeddfc3b841a0eb14bbb58bc1517c9a78ec5e4b9"
        await client.configureQueuedAdd(hash: expectedHash, visible: false, acceptsBeforeThrow: true)
        await client.setAddTorrentError(URLError(.timedOut))
        let model = makeModel(profile: profile, factory: StubRPCClientFactory { _ in client })
        let id = UUID()
        model.prepareTorrentAddition(id: id, sourceID: profile.id, name: "Spider-Noir", size: 100, fileCount: 1,
            downloadDirectory: "/nas", namingPlan: TorrentAddNamingPlan(rootName: "Spider Noir", pathRenames: []), data: data)
        #expect(!(await model.retryTorrentAddition(id)))
        #expect(model.acceptedAdditionIDs.isEmpty)
        #expect(model.allTorrentRecords.first?.additionPhase == .failed)
        await model.refresh(sourceID: profile.id)
        await client.waitForRename()
        #expect(await model.retryTorrentAddition(id))
        #expect(model.acceptedAdditionIDs == [id])
        #expect(await client.addedFiles.count == 1)
        #expect(await client.renamedPaths == [TorrentPathRename(path: "Spider-Noir", name: "Spider Noir")])
        #expect(model.allTorrentRecords.filter { $0.hashString == expectedHash }.count == 1)
        #expect(!model.allTorrentRecords.contains(where: { $0.isAdding }))
    }

    @Test("retry resumes failed renames without repeating the add or completed children")
    func retryContinuesAcceptedRename() async throws {
        let profile = makeProfile(), client = StubRPCClient()
        await client.setRenameFailurePath("Spider-Noir")
        let model = makeModel(profile: profile, factory: StubRPCClientFactory { _ in client })
        let id = UUID(), child = TorrentPathRename(path: "Spider-Noir/Old.mkv", name: "New.mkv")
        model.prepareTorrentAddition(id: id, sourceID: profile.id, name: "Spider-Noir", size: 100, fileCount: 1,
            downloadDirectory: nil, namingPlan: TorrentAddNamingPlan(rootName: "Spider Noir", pathRenames: [child]), data: Data([1]))
        #expect(!(await model.retryTorrentAddition(id)))
        #expect(model.acceptedAdditionIDs == [id])
        #expect(model.allTorrentRecords.first?.additionPhase == .failed)
        await client.setRenameFailurePath(nil)
        #expect(await model.retryTorrentAddition(id))
        #expect(await client.addedFiles.count == 1)
        #expect(await client.renamedPaths.filter { $0 == child }.count == 1)
        #expect(!model.allTorrentRecords.contains(where: { $0.isAdding }))
    }

    @Test("download locally keeps the submission but uses the Mac destination")
    func failedRemoteAdditionDownloadsLocally() async throws {
        let profile = makeProfile(), client = StubRPCClient(), local = StubLocalTransmissionSession()
        await client.setAddTorrentError(URLError(.cannotConnectToHost))
        let model = makeModel(profiles: [profile], factory: StubRPCClientFactory { _ in client }, localSession: local)
        let id = UUID(), data = Data([1, 2, 3])
        let selection = TorrentAddFileSelection(filesUnwanted: [1])
        let plan = TorrentAddNamingPlan(rootName: "Local movie", pathRenames: [])
        model.prepareTorrentAddition(id: id, sourceID: profile.id, name: "Movie", size: 100, fileCount: 2,
            downloadDirectory: "/nas/Ultra/Movies", namingPlan: plan, data: data, fileSelection: selection)
        #expect(!(await model.retryTorrentAddition(id)))
        #expect(await model.downloadTorrentAdditionLocally(id))
        #expect(model.selectedSourceID == model.localSourceID)
        #expect(await local.addedFiles.first?.data == data)
        #expect(await local.addedFiles.first?.selection == selection)
        #expect(await local.addedFiles.first?.directory == "/Users/me/Downloads")
        #expect(await local.renamedPaths == [TorrentPathRename(path: "Local", name: "Local movie")])
        #expect(await client.addedFiles.count == 1)
    }

    @Test("concurrent retry clicks share one model-owned add")
    func concurrentRetryUsesOneRequest() async throws {
        let profile = makeProfile(), client = StubRPCClient()
        await client.holdAdd()
        let model = makeModel(profile: profile, factory: StubRPCClientFactory { _ in client })
        let id = UUID()
        model.prepareTorrentAddition(id: id, sourceID: profile.id, name: "Movie", size: 100, fileCount: 1,
            downloadDirectory: nil, namingPlan: nil, data: Data([1]))
        let first = Task { await model.retryTorrentAddition(id) }
        await client.waitForAdd()
        let second = Task { await model.retryTorrentAddition(id) }
        await Task.yield()
        await client.releaseAdd()
        #expect(await first.value)
        #expect(await second.value)
        #expect(await client.addedFiles.count == 1)
    }

    @Test("a queue write failure retains the row and prevents any RPC submission")
    func unsavedQueueDoesNotSubmit() async throws {
        let profile = makeProfile(), client = StubRPCClient()
        let store = MemoryProfileStore(profiles: [profile])
        store.rejectQueueWrites()
        let model = RemoteAppModel(profileStore: store, credentialStore: MemoryCredentialStore(password: ""),
            rpcClientFactory: { _ in client })
        #expect(!(await model.addTorrentFile(Data([1]), downloadDirectory: nil)))
        #expect(model.allTorrentRecords.first?.additionPhase == .failed)
        #expect(await client.addedFiles.isEmpty)
        let id = try #require(model.allTorrentRecords.first?.additionID)
        #expect(!(await model.retryTorrentAddition(id)))
        #expect(await client.addedFiles.isEmpty)
        model.cancelTorrentAddition(id)
        #expect(model.allTorrentRecords.count == 1)
    }

    @Test("an applied rename with a lost reply is confirmed rather than reported failed")
    func queuedRenameLostReply() async {
        let profile = makeProfile(), client = StubRPCClient()
        await client.setRenameBehavior(error: URLError(.timedOut), appliesBeforeThrow: true)
        let model = makeModel(profile: profile, factory: StubRPCClientFactory { _ in client })
        #expect(await model.addTorrentFile(Data([1]), downloadDirectory: nil,
            namingPlan: TorrentAddNamingPlan(rootName: "Spider Noir", pathRenames: [])))
        #expect(!model.allTorrentRecords.contains { $0.isAdding })
        #expect(await client.addedFiles.count == 1)
    }

    @Test("manual duplicate names still rename while Smart Rename leaves preexisting duplicates alone")
    func duplicateNamingChoices() async {
        for manual in [false, true] {
            let profile = makeProfile(), client = StubRPCClient()
            await client.setAddTorrentWasDuplicate(true)
            let model = makeModel(profile: profile, factory: StubRPCClientFactory { _ in client })
            #expect(await model.addTorrentFile(Data([1]), torrentName: manual ? "Chosen name" : nil,
                downloadDirectory: nil, namingPlan: manual ? nil : TorrentAddNamingPlan(rootName: "Smart name", pathRenames: [])))
            #expect(await client.renamedPaths.count == (manual ? 1 : 0))
        }
    }

    @Test("file priority updates before the server responds and rolls back on rejection", arguments: [false, true])
    func immediateFilePriority(rejected: Bool) async throws {
        let profile = makeProfile()
        let client = StubRPCClient()
        let model = makeModel(profile: profile, factory: StubRPCClientFactory { _ in client })
        await model.refresh(sourceID: profile.id)
        let torrent = try #require(model.torrentRecords.first?.summary)
        await model.loadDetails(for: torrent, sourceID: profile.id)
        model.setVisibleTorrentDetailSections([.files], forHashString: torrent.hashString)
        await model.loadDetailSection(.files, forHashString: torrent.hashString)
        let original = try #require(model.selectedTorrentDetails?.fileStats.first)
        await client.holdFilePriority(rejected: rejected)
        let request = Task { await model.setFilePriority(torrent, fileIndices: [0], priority: 1, sourceID: profile.id) }
        await client.waitForFilePriorityCall()
        #expect(model.selectedTorrentDetails?.fileStats.first?.priority == 1)
        #expect(model.selectedTorrentDetails?.fileStats.first?.bytesCompleted == original.bytesCompleted)
        await client.releaseFilePriority()
        await request.value
        #expect(model.selectedTorrentDetails?.fileStats.first?.priority == (rejected ? original.priority : 1))
    }

    @Test("native reorder updates immediately and can move to the queue end")
    func optimisticReorder() async throws {
        let profile = makeProfile()
        let client = StubRPCClient()
        let model = makeModel(profile: profile, factory: StubRPCClientFactory { _ in client })
        await model.refresh(sourceID: profile.id)
        let second = TorrentSummary(id: 2, hashString: "hash-2", name: "Second", status: 0,
            percentDone: 0.5, rateDownload: 0, rateUpload: 0, sizeWhenDone: 100,
            leftUntilDone: 50, eta: -1, uploadRatio: 0, peersConnected: nil, downloadDir: nil)
        await client.setRecentlyActiveUpdate(.delta(changed: [second], removedIDs: []))
        await model.refresh(sourceID: profile.id)
        await client.holdQueuePosition(error: nil)
        let task = Task { await model.reorder(["hash-1"], before: [], sourceID: profile.id) }
        #expect(await client.waitForQueuePositionCall())
        #expect(model.torrentRecords.map(\.hashString) == ["hash-2", "hash-1"])
        await client.releaseQueuePosition()
        await task.value
        #expect(model.torrentRecords.map(\.hashString) == ["hash-2", "hash-1"])
    }

    @Test("reordered source order survives stale polls and cache restoration")
    func reorderedSourceOrderPersistsAcrossStalePolls() async throws {
        let profile = makeProfile()
        let store = MemoryProfileStore(profiles: [profile])
        let client = StubRPCClient()
        let factory = StubRPCClientFactory { _ in client }
        func makeStoredModel() -> RemoteAppModel {
            RemoteAppModel(profileStore: store,
                credentialStore: MemoryCredentialStore(password: "secret"),
                rpcClientFactory: factory.make(config:))
        }
        let second = TorrentSummary(id: 2, hashString: "hash-2", name: "Second", status: 0,
            percentDone: 0.5, rateDownload: 0, rateUpload: 0, sizeWhenDone: 100,
            leftUntilDone: 50, eta: -1, uploadRatio: 0, peersConnected: nil, downloadDir: nil)
        let staleServerOrder = [
            TorrentSummary(id: 1, hashString: "hash-1", name: "Spider-Noir", status: 4,
                percentDone: 0.5, rateDownload: 1024, rateUpload: 0, sizeWhenDone: 100,
                leftUntilDone: 50, eta: 60, uploadRatio: 0, peersConnected: 1, downloadDir: "/downloads"),
            second,
        ]

        let model = makeStoredModel()
        await model.refresh(sourceID: profile.id)
        await client.setRecentlyActiveUpdate(.full(staleServerOrder))
        await model.refresh(sourceID: profile.id)
        model.setApplicationActive(false)
        await model.waitForTorrentCacheWrites()
        #expect(try store.loadTorrentCache().first?.torrents.map(\.hashString) == ["hash-1", "hash-2"])
        let task = Task { await model.reorder(["hash-1"], before: [], sourceID: profile.id) }
        #expect(await client.waitForQueuePositionCall())
        await client.releaseQueuePosition()
        await task.value
        #expect(model.torrentRecords.map(\.hashString) == ["hash-2", "hash-1"])

        // The next poll still reports its old order; the current source order stays local.
        await model.refresh(sourceID: profile.id)
        #expect(model.torrentRecords.map(\.hashString) == ["hash-2", "hash-1"])
        model.setApplicationActive(false)
        await model.waitForTorrentCacheWrites()
        #expect(try store.loadTorrentCache().first?.torrents.map(\.hashString) == ["hash-2", "hash-1"])

        let restored = makeStoredModel()
        #expect(restored.torrentRecords.map(\.hashString) == ["hash-2", "hash-1"])
    }

    @Test("a rejected reorder stays local and retries its saved order after relaunch")
    func rejectedReorderRetriesAfterRelaunch() async throws {
        let profile = makeProfile()
        let store = MemoryProfileStore(profiles: [profile])
        let client = StubRPCClient()
        let factory = StubRPCClientFactory { _ in client }
        func makeStoredModel() -> RemoteAppModel {
            RemoteAppModel(profileStore: store,
                credentialStore: MemoryCredentialStore(password: "secret"),
                rpcClientFactory: factory.make(config:))
        }
        let model = makeStoredModel()
        await model.refresh(sourceID: profile.id)
        let second = TorrentSummary(id: 2, hashString: "hash-2", name: "Second", status: 0,
            percentDone: 0.5, rateDownload: 0, rateUpload: 0, sizeWhenDone: 100,
            leftUntilDone: 50, eta: -1, uploadRatio: 0, peersConnected: nil, downloadDir: nil)
        await client.setRecentlyActiveUpdate(.delta(changed: [second], removedIDs: []))
        await model.refresh(sourceID: profile.id)
        model.setApplicationActive(false)
        await client.holdQueuePosition(error: TestError.failed)
        let task = Task { await model.reorder(["hash-2"], before: ["hash-1"], sourceID: profile.id) }
        #expect(await client.waitForQueuePositionCall())
        #expect(model.torrentRecords.map(\.hashString) == ["hash-2", "hash-1"])
        await client.releaseQueuePosition()
        await task.value
        #expect(model.torrentRecords.map(\.hashString) == ["hash-2", "hash-1"])
        #expect(model.errorMessage != nil)
        #expect(try store.loadTorrentCache().first?.pendingQueueOrder == ["hash-2", "hash-1"])

        let restored = makeStoredModel()
        #expect(restored.torrentRecords.map(\.hashString) == ["hash-2", "hash-1"])
        await client.setFetchTorrents([
            TorrentSummary(id: 1, hashString: "hash-1", name: "Spider-Noir", status: 4,
                percentDone: 0.5, rateDownload: 1024, rateUpload: 0, sizeWhenDone: 100,
                leftUntilDone: 50, eta: 60, uploadRatio: 0, peersConnected: 1, downloadDir: "/downloads"),
            second,
        ])
        await client.holdQueuePosition(error: nil)
        let refresh = Task { await restored.refresh(sourceID: profile.id) }
        #expect(await client.waitForQueuePositionCall())
        await client.releaseQueuePosition()
        await refresh.value
        for _ in 0..<100 where (try? store.loadTorrentCache().first?.pendingQueueOrder) != nil {
            await Task.yield()
        }

        #expect(restored.torrentRecords.map(\.hashString) == ["hash-2", "hash-1"])
        #expect(await client.queuePositionMap == ["hash-2": 0, "hash-1": 1])
        #expect(try store.loadTorrentCache().first?.pendingQueueOrder == nil)
    }

    @Test("an in-flight older reorder cannot overwrite a newer drag")
    func newerReorderWinsAfterOlderRequestCompletes() async throws {
        let profile = makeProfile()
        let client = StubRPCClient()
        let model = makeModel(profile: profile, factory: StubRPCClientFactory { _ in client })
        await model.refresh(sourceID: profile.id)
        let second = TorrentSummary(id: 2, hashString: "hash-2", name: "Second", status: 0,
            percentDone: 0.5, rateDownload: 0, rateUpload: 0, sizeWhenDone: 100,
            leftUntilDone: 50, eta: -1, uploadRatio: 0, peersConnected: nil, downloadDir: nil)
        let third = TorrentSummary(id: 3, hashString: "hash-3", name: "Third", status: 0,
            percentDone: 0.5, rateDownload: 0, rateUpload: 0, sizeWhenDone: 100,
            leftUntilDone: 50, eta: -1, uploadRatio: 0, peersConnected: nil, downloadDir: nil)
        await client.setRecentlyActiveUpdate(.delta(changed: [second, third], removedIDs: []))
        await model.refresh(sourceID: profile.id)

        await client.holdQueuePosition(error: nil)
        let older = Task { await model.reorder(["hash-1"], before: [], sourceID: profile.id) }
        #expect(await client.waitForQueuePositionCall())
        let newer = Task { await model.reorder(["hash-3"], before: ["hash-2"], sourceID: profile.id) }
        for _ in 0..<100 where model.torrentRecords.map(\.hashString) != ["hash-3", "hash-2", "hash-1"] {
            await Task.yield()
        }
        #expect(model.torrentRecords.map(\.hashString) == ["hash-3", "hash-2", "hash-1"])

        await client.releaseQueuePosition()
        await older.value
        await newer.value
        #expect(model.torrentRecords.map(\.hashString) == ["hash-3", "hash-2", "hash-1"])
        #expect(await client.queuePositionMap == ["hash-3": 0, "hash-2": 1, "hash-1": 2])
        #expect(await client.maximumActiveQueuePositionCalls == 1)
    }

    @Test("all sources retain separate identities and source-scoped deltas")
    func allSourcesKeepSeparateRecords() async throws {
        let first = makeProfile()
        let second = RemoteProfile(id: UUID(), name: "Second", rpcURL: URL(string: "http://second.test:9091/transmission/rpc")!, username: "")
        let firstClient = StubRPCClient()
        let secondClient = StubRPCClient()
        let factory = StubRPCClientFactory { config in
            config.profile.id == first.id ? firstClient : secondClient
        }
        let model = makeModel(profiles: [first, second], factory: factory)
        await model.refreshAllSources()
        let firstRecord = try #require(model.allTorrentRecords.first { $0.sourceID == first.id })
        let secondRecord = try #require(model.allTorrentRecords.first { $0.sourceID == second.id })
        #expect(firstRecord.hashString == secondRecord.hashString)
        #expect(firstRecord.id != secondRecord.id)
        #expect(model.allTorrentRecords.count == 3)

        await firstClient.setRecentlyActiveUpdate(.delta(changed: [], removedIDs: [1]))
        await model.refresh(sourceID: first.id)
        #expect(!model.allTorrentRecords.contains { $0.sourceID == first.id })
        #expect(model.allTorrentRecords.first { $0.sourceID == second.id } === secondRecord)
    }

    @Test("source failure preserves its records and other sources keep refreshing")
    func failedSourcePreservesLibrary() async throws {
        let profile = makeProfile()
        let client = StubRPCClient()
        let factory = StubRPCClientFactory { _ in client }
        let local = StubLocalTransmissionSession()
        let model = makeModel(profiles: [profile], factory: factory, localSession: local)
        await model.refreshAllSources()
        let record = try #require(model.allTorrentRecords.first { $0.sourceID == profile.id })
        await client.setFetchTorrentsError(TestError.failed)
        await model.refreshAllSources()
        #expect(model.allTorrentRecords.first { $0.sourceID == profile.id } === record)
        let state = try #require(model.sources.first { $0.id == profile.id })
        #expect(state.isSessionStale)
        #expect(state.refreshErrorMessage != nil)
        #expect(await local.fetchSnapshotCount == 2)
    }

    @Test("torrent commands use their explicit owner and refresh nonselected sources")
    func commandsUseExplicitSource() async throws {
        let profile = makeProfile()
        let factory = StubRPCClientFactory()
        let model = makeModel(profile: profile, factory: factory)
        await model.refresh()
        let record = try #require(model.torrentRecords.first)
        let client = try #require(factory.clients.first)
        model.selectedProfileID = model.localSourceID
        await model.stop(record.summary, sourceID: record.sourceID)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await client.stoppedIDs == [record.hashString])
        #expect(await client.fetchTorrentsCount == 2)
        #expect(model.selectedSourceID == model.localSourceID)
    }

    @Test("same-hash inspector selection reloads from the new source")
    func inspectorUsesSourceIdentity() async throws {
        let first = makeProfile()
        let second = RemoteProfile(id: UUID(), name: "Second", rpcURL: URL(string: "http://second.test:9091/transmission/rpc")!, username: "")
        let firstClient = StubRPCClient()
        let secondClient = StubRPCClient()
        let factory = StubRPCClientFactory { config in
            config.profile.id == first.id ? firstClient : secondClient
        }
        let model = makeModel(profiles: [first, second], factory: factory)
        await model.refreshAllSources()
        let record = try #require(model.allTorrentRecords.first { $0.sourceID == first.id })
        await model.loadDetails(for: record.summary, sourceID: first.id)
        await model.loadDetails(for: record.summary, sourceID: second.id)
        #expect(await firstClient.fetchTorrentDetailsCount == 1)
        #expect(await secondClient.fetchTorrentDetailsCount == 1)
    }

    @Test("reuses pooled client per profile")
    func reusesPooledClientPerProfile() async throws {
        let profile = makeProfile()
        let factory = StubRPCClientFactory()
        let model = makeModel(profile: profile, factory: factory)

        await model.refresh()
        await model.refresh()

        #expect(factory.createdCount == 1)
        let client = try #require(factory.clients.first)
        #expect(await client.fetchTorrentsCount == 2)
        #expect(await client.fetchSessionStatsCount == 1)
        #expect(await client.fetchFreeSpaceCount == 1)
    }

    @Test("saving profile invalidates pooled client")
    func savingProfileInvalidatesPooledClient() async throws {
        let profile = makeProfile()
        let factory = StubRPCClientFactory()
        let model = makeModel(profile: profile, factory: factory)

        await model.refresh()
        model.saveProfile(profile, password: "new")
        await model.refresh()

        #expect(factory.createdCount == 2)
    }

    @Test("deleting profile invalidates client and clears remote state")
    func deletingProfileInvalidatesClient() async throws {
        let profile = makeProfile()
        let factory = StubRPCClientFactory()
        let model = makeModel(profile: profile, factory: factory)

        await model.refresh()
        #expect(model.torrents.isEmpty == false)

        model.deleteProfile(profile)

        #expect(model.selectedSourceProfile == nil)
        #expect(model.torrents.isEmpty)
        #expect(model.stats == nil)
    }

    @Test("concurrent refreshes coalesce into one trailing refresh")
    func concurrentRefreshesCoalesceWithTrailingRefresh() async throws {
        let profile = makeProfile()
        let factory = StubRPCClientFactory { _ in
            StubRPCClient(fetchDelay: .milliseconds(120))
        }
        let model = makeModel(profile: profile, factory: factory)

        async let first: Void = model.refresh()
        async let second: Void = model.refresh()
        async let third: Void = model.refresh()
        _ = await (first, second, third)

        #expect(factory.createdCount == 1)
        let client = try #require(factory.clients.first)
        #expect(await client.fetchTorrentsCount == 2)
    }

    @Test("command bursts debounce into one refresh")
    func commandBurstsDebounceRefresh() async throws {
        let profile = makeProfile()
        let factory = StubRPCClientFactory()
        let model = makeModel(profile: profile, factory: factory)
        await model.refresh()
        let torrent = try #require(model.torrents.first)
        let client = try #require(factory.clients.first)

        await model.start(torrent)
        await model.stop(torrent)
        try await Task.sleep(for: .milliseconds(300))

        #expect(await client.fetchTorrentsCount == 2)
    }

    @Test("polling backs off while inactive")
    func pollingBacksOffWhileInactive() async {
        let profile = makeProfile()
        let model = makeModel(profile: profile, factory: StubRPCClientFactory())
        await model.refresh()

        #expect(model.currentAutoRefreshInterval == RemoteAppModel.activeAutoRefreshInterval)
        model.setApplicationActive(false)
        #expect(model.currentAutoRefreshInterval == RemoteAppModel.quietAutoRefreshInterval)
    }

    @Test("completion identifies the season only when the series has siblings", arguments: [false, true])
    func seasonCompletionTitle(hasSibling: Bool) async throws {
        let profile = makeProfile(), store = MemoryProfileStore(profiles: [makeProfile()])
        let client = StubRPCClient(), notifier = RecordingTorrentCompletionNotifier()
        try store.saveTorrentDisplayNames([
            TorrentRecord.identity(sourceID: profile.id, hashString: "hash-1"):
                TorrentStoredDisplayName(rootName: "Spider-Noir", displayName: "Walking Dead", season: .init(title: "Walking Dead", season: 3))
        ])
        let model = RemoteAppModel(profileStore: store, credentialStore: MemoryCredentialStore(password: "secret"),
            rpcClientFactory: StubRPCClientFactory { _ in client }.make(config:), completionNotifier: notifier,
            completionPollingInterval: .seconds(60))
        await model.refresh()
        #expect(model.prepareTorrentAddition(id: UUID(), sourceID: UUID(), name: "Walking Dead", size: 1,
            fileCount: 2, downloadDirectory: nil,
            namingPlan: .init(rootName: "Walking Dead", pathRenames: [], displayName: "Walking Dead", season: .init(title: "Walking Dead", season: 2))))
        if hasSibling {
            #expect(model.prepareTorrentAddition(id: UUID(), sourceID: profile.id, name: "Walking Dead", size: 1,
                fileCount: 2, downloadDirectory: nil,
                namingPlan: .init(rootName: "Walking Dead", pathRenames: [], displayName: "Walking Dead", season: .init(title: "Walking Dead", season: 4))))
        }
        await client.setInspectorProgress(percentDone: 1, fileBytesCompleted: 100)
        await model.checkWatchedTorrentCompletions()
        #expect(notifier.completedDisplayNames == [hasSibling ? "Walking Dead 3" : "Walking Dead"])
        #expect(notifier.completedTorrentNames == ["Spider-Noir"])
        await model.checkWatchedTorrentCompletions()
        #expect(notifier.completedDisplayNames.count == 1)
    }

    @Test("newly added torrents notify once and stop watching after completion")
    func watchesAddedTorrentUntilCompletion() async throws {
        let profile = makeProfile()
        let factory = StubRPCClientFactory()
        let notifier = RecordingTorrentCompletionNotifier()
        let model = makeModel(profile: profile, factory: factory, completionNotifier: notifier)

        let didAdd = await model.addTorrentFile(Data([0x01]), downloadDirectory: nil)

        #expect(didAdd)
        #expect(notifier.authorizationRequestCount == 1)
        #expect(model.isCompletionWatcherRunning)

        let client = try #require(factory.clients.first)
        await client.setInspectorProgress(percentDone: 1, fileBytesCompleted: 100)
        await model.checkWatchedTorrentCompletions()

        #expect(notifier.completedTorrentNames == ["Spider-Noir"])
        #expect(model.isCompletionWatcherRunning == false)
    }

    @Test("existing local downloads still notify when Glass loses focus")
    func existingLocalDownloadCompletion() async {
        let local = StubLocalTransmissionSession()
        let notifier = RecordingTorrentCompletionNotifier()
        let model = makeModel(profiles: [], factory: StubRPCClientFactory(), localSession: local, completionNotifier: notifier)
        await local.setCompletionProgress(0.5)
        await model.refresh(sourceID: model.localSourceID)
        #expect(model.isCompletionWatcherRunning)
        model.setApplicationActive(false)
        await local.setCompletionProgress(1, doneDate: 1_700_000_000)
        await model.checkWatchedTorrentCompletions()
        #expect(notifier.completedTorrentNames == ["Local"])
        #expect(notifier.completionDates == [1_700_000_000])
        #expect(!model.isCompletionWatcherRunning)
        #expect(await local.addedFiles.isEmpty)
    }

    @Test("existing remote downloads notify once across refreshes")
    func existingRemoteDownloadCompletion() async throws {
        let client = StubRPCClient(), notifier = RecordingTorrentCompletionNotifier()
        let model = makeModel(profile: makeProfile(), factory: StubRPCClientFactory { _ in client }, completionNotifier: notifier)
        await model.refresh()
        #expect(model.isCompletionWatcherRunning)
        await client.setInspectorProgress(percentDone: 1, fileBytesCompleted: 100)
        await model.checkWatchedTorrentCompletions()
        await model.refresh()
        await model.checkWatchedTorrentCompletions()
        #expect(notifier.completedTorrentNames == ["Spider-Noir"])
    }

    @Test("cached local downloads resume completion tracking after a fresh launch")
    func restoredLocalDownloadCompletion() async throws {
        let store = MemoryProfileStore(profiles: []), local = StubLocalTransmissionSession()
        await local.setCompletionProgress(0.5)
        let snapshot = try await local.fetchSnapshot()
        try store.saveTorrentCache([CachedTorrentList(profileID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, torrents: snapshot.torrents)])
        let notifier = RecordingTorrentCompletionNotifier()
        let model = RemoteAppModel(profileStore: store, credentialStore: MemoryCredentialStore(password: "secret"),
            localSessionFactory: { local }, completionNotifier: notifier, completionPollingInterval: .seconds(60))
        #expect(!model.isCompletionWatcherRunning)
        await model.refresh(sourceID: model.localSourceID)
        #expect(model.isCompletionWatcherRunning)
        await local.setCompletionProgress(1)
        await model.checkWatchedTorrentCompletions()
        #expect(notifier.completedTorrentNames == ["Local"])
    }

    @Test("already completed local downloads do not replay notifications on launch")
    func completedLocalDownloadBaseline() async {
        let local = StubLocalTransmissionSession(), notifier = RecordingTorrentCompletionNotifier()
        await local.setCompletionProgress(1)
        let model = makeModel(profiles: [], factory: StubRPCClientFactory(), localSession: local, completionNotifier: notifier)
        await model.refresh(sourceID: model.localSourceID)
        await model.checkWatchedTorrentCompletions()
        #expect(!model.isCompletionWatcherRunning)
        #expect(notifier.completedTorrentNames.isEmpty)
        #expect(notifier.authorizationRequestCount == 0)
    }

    @Test("completed local baselines with partial overall progress do not notify on repeated launches", arguments: [false, true])
    func partialCompletedLocalBaseline(hasDoneDate: Bool) async {
        let local = StubLocalTransmissionSession(), notifier = RecordingTorrentCompletionNotifier()
        await local.setCompletionProgress(0.5, doneDate: hasDoneDate ? 1_700_000_000 : nil,
            leftUntilDone: hasDoneDate ? 50 : 0)
        for _ in 0..<2 {
            let model = makeModel(profiles: [], factory: StubRPCClientFactory(), localSession: local, completionNotifier: notifier)
            await model.refresh(sourceID: model.localSourceID)
            #expect(!model.isCompletionWatcherRunning)
            await model.checkWatchedTorrentCompletions()
        }
        #expect(notifier.completedTorrentNames.isEmpty)
    }

    @Test("removing a local download retires its watch and allows a fresh download")
    func removedLocalDownloadRetiresWatch() async throws {
        let local = StubLocalTransmissionSession(), notifier = RecordingTorrentCompletionNotifier()
        let model = makeModel(profiles: [], factory: StubRPCClientFactory(), localSession: local, completionNotifier: notifier)
        await local.setCompletionProgress(0.5)
        await model.refresh(sourceID: model.localSourceID)
        let torrent = try #require(model.allTorrentRecords.first?.summary)
        #expect(await model.remove([torrent], deleteData: false, sourceID: model.localSourceID))
        #expect(!model.isCompletionWatcherRunning)
        await local.setCompletionProgress(1)
        await model.checkWatchedTorrentCompletions()
        #expect(notifier.completedTorrentNames.isEmpty)
        await local.setCompletionProgress(0.5)
        await model.refresh(sourceID: model.localSourceID)
        await local.setCompletionProgress(1)
        await model.checkWatchedTorrentCompletions()
        #expect(notifier.completedTorrentNames == ["Local"])
    }

    @Test("activating Glass does not clear unseen completion notifications")
    func activationKeepsUnseenNotifications() {
        let notifier = RecordingTorrentCompletionNotifier()
        let model = makeModel(profile: makeProfile(), factory: StubRPCClientFactory(), completionNotifier: notifier)
        model.setApplicationActive(false)
        model.setApplicationActive(true)
        #expect(notifier.badgeClearCount == 0)
    }

    @Test("a duplicate import does not duplicate an existing completion watch")
    func doesNotWatchDuplicateTorrent() async throws {
        let profile = makeProfile()
        let factory = StubRPCClientFactory()
        let notifier = RecordingTorrentCompletionNotifier()
        let model = makeModel(profile: profile, factory: factory, completionNotifier: notifier)
        await model.refresh()
        let client = try #require(factory.clients.first)
        await client.setAddTorrentWasDuplicate(true)

        let didAdd = await model.addTorrentFile(Data([0x01]), downloadDirectory: nil)

        #expect(didAdd)
        #expect(notifier.authorizationRequestCount == 1)
        #expect(model.isCompletionWatcherRunning)
        await client.setInspectorProgress(percentDone: 1, fileBytesCompleted: 100)
        await model.checkWatchedTorrentCompletions()
        #expect(notifier.completedTorrentNames == ["Spider-Noir"])
    }

    @Test("quitting saves the cache and closes the existing local engine without reopening it")
    func shutdownClosesLocalSession() async throws {
        let local = StubLocalTransmissionSession()
        let store = MemoryProfileStore(profiles: [])
        let model = RemoteAppModel(profileStore: store, credentialStore: MemoryCredentialStore(password: "secret"),
            rpcClientFactory: StubRPCClientFactory().make(config:), localSessionFactory: { local })
        await model.refresh(sourceID: model.localSourceID)
        let requests = await local.fetchSnapshotCount
        await model.shutdownLocalSession()
        #expect(await local.shutdownCount == 1)
        #expect(try store.loadTorrentCache().contains { $0.profileID == model.localSourceID })
        await model.refresh(sourceID: model.localSourceID)
        #expect(await local.fetchSnapshotCount == requests)
    }

    @Test("an obsolete file response cannot replace newer files or leave a spinner pending")
    func ignoresObsoleteFileResponse() async throws {
        let profile = makeProfile(), client = StubRPCClient()
        let model = makeModel(profile: profile, factory: StubRPCClientFactory { _ in client })
        await model.refresh()
        let torrent = try #require(model.torrents.first)
        await model.loadDetails(for: torrent)
        model.setVisibleTorrentDetailSections([.files], forHashString: torrent.hashString)
        await client.setInspectorProgress(percentDone: 0.1, fileBytesCompleted: 10)
        await client.pauseNextFileResponse()
        let older = Task { await model.loadDetailSection(.files, forHashString: torrent.hashString) }
        await client.waitForPausedFileResponse()
        await client.setInspectorProgress(percentDone: 0.9, fileBytesCompleted: 90)
        await model.loadDetailSection(.files, forHashString: torrent.hashString, force: true, showsLoadingIndicator: false)
        await client.releaseFileResponse()
        await older.value
        #expect(model.selectedTorrentDetails?.files.first?.bytesCompleted == 90)
        #expect(model.loadingTorrentDetailSections.isEmpty)
    }

    @Test("file visibility requested while core details load is fulfilled without another click")
    func earlyFileVisibilityIsNotLost() async throws {
        let profile = makeProfile(), client = StubRPCClient(detailDelay: .milliseconds(60))
        let model = makeModel(profile: profile, factory: StubRPCClientFactory { _ in client })
        await model.refresh()
        let torrent = try #require(model.torrents.first)
        let loading = Task { await model.loadDetails(for: torrent) }
        while !model.isLoadingTorrentDetails { await Task.yield() }
        model.setVisibleTorrentDetailSections([.files], forHashString: torrent.hashString)
        await loading.value
        #expect(model.readyTorrentDetails(forHashString: torrent.hashString, sourceID: profile.id, including: [.files])?.files.count == 1)
    }

    @Test("inspector publishes a selection only when its files are ready and source matches")
    func inspectorWaitsForFiles() async throws {
        let profile = makeProfile()
        let factory = StubRPCClientFactory()
        let model = makeModel(profile: profile, factory: factory)
        await model.refresh()
        let torrent = try #require(model.torrents.first)
        await model.loadDetails(for: torrent)
        #expect(model.readyTorrentDetails(forHashString: torrent.hashString, sourceID: profile.id, including: [.files]) == nil)

        model.setVisibleTorrentDetailSections([.files], forHashString: torrent.hashString)
        await model.loadDetailSection(.files, forHashString: torrent.hashString)
        let ready = try #require(model.readyTorrentDetails(forHashString: torrent.hashString, sourceID: profile.id, including: [.files]))
        #expect(ready.files.first?.name == "Episode.mkv")
        #expect(model.readyTorrentDetails(forHashString: torrent.hashString, sourceID: UUID(), including: [.files]) == nil)
        #expect(model.readyTorrentDetails(forHashString: "another-torrent", sourceID: profile.id, including: [.files]) == nil)
    }

    @Test("loads only visible torrent detail sections")
    func loadsOnlyVisibleTorrentDetailSections() async throws {
        let profile = makeProfile()
        let factory = StubRPCClientFactory()
        let model = makeModel(profile: profile, factory: factory)
        await model.refresh()
        let torrent = try #require(model.torrents.first)
        let client = try #require(factory.clients.first)

        await model.loadDetails(for: torrent)
        model.setVisibleTorrentDetailSections([.files], forHashString: torrent.hashString)
        await model.loadDetailSection(.files, forHashString: torrent.hashString)

        #expect(await client.fetchTorrentDetailsCount == 1)
        #expect(await client.fetchTorrentFilesCount == 1)
        #expect(await client.fetchTorrentPeersCount == 0)
        #expect(model.selectedTorrentDetails?.files.first?.name == "Episode.mkv")
    }

    @Test("refresh updates selected inspector details and visible sections")
    func refreshUpdatesSelectedInspectorDetails() async throws {
        let profile = makeProfile()
        let factory = StubRPCClientFactory()
        let model = makeModel(profile: profile, factory: factory)
        await model.refresh()
        let torrent = try #require(model.torrents.first)
        let client = try #require(factory.clients.first)

        await model.loadDetails(for: torrent)
        model.setVisibleTorrentDetailSections([.files], forHashString: torrent.hashString)
        await model.loadDetailSection(.files, forHashString: torrent.hashString)
        await client.setInspectorProgress(percentDone: 0.75, fileBytesCompleted: 75)

        await model.refresh()

        #expect(model.selectedTorrentDetails?.percentDone == 0.75)
        #expect(model.selectedTorrentDetails?.files.first?.bytesCompleted == 75)
        #expect(model.loadingTorrentDetailSections.isEmpty)
        #expect(await client.fetchTorrentPeersCount == 0)
    }

    @Test("a newly selected torrent never publishes the previous torrent's files")
    func inspectorSelectionReadiness() async throws {
        let profile = makeProfile()
        let client = StubRPCClient(detailDelay: .milliseconds(120))
        let factory = StubRPCClientFactory { _ in client }
        let model = makeModel(profile: profile, factory: factory)
        await model.refresh()
        let first = try #require(model.torrents.first)
        await model.loadDetails(for: first)
        model.setVisibleTorrentDetailSections([.files], forHashString: first.hashString)
        await model.loadDetailSection(.files, forHashString: first.hashString)
        #expect(model.readyTorrentDetails(forHashString: first.hashString, sourceID: profile.id, including: [.files]) != nil)
        let second = TorrentSummary(id: 2, hashString: "hash-2", name: "Second", status: 0, percentDone: 0,
            rateDownload: 0, rateUpload: 0, sizeWhenDone: 100, leftUntilDone: 100, eta: -1, uploadRatio: 0,
            peersConnected: nil, downloadDir: "/downloads")
        let loading = Task { await model.loadDetails(for: second) }
        for _ in 0..<100 {
            if model.isLoadingTorrentDetails { break }
            await Task.yield()
        }
        #expect(model.isLoadingTorrentDetails)
        #expect(model.readyTorrentDetails(forHashString: first.hashString, sourceID: profile.id, including: [.files]) == nil)
        #expect(model.readyTorrentDetails(forHashString: second.hashString, sourceID: profile.id, including: [.files]) == nil)
        await loading.value
        // The already-visible files section now loads with the new selection.
        #expect(model.readyTorrentDetails(forHashString: second.hashString, sourceID: profile.id, including: [.files])?.hashString == second.hashString)
        model.setVisibleTorrentDetailSections([.files], forHashString: second.hashString)
        await model.loadDetailSection(.files, forHashString: second.hashString)
        #expect(model.readyTorrentDetails(forHashString: second.hashString, sourceID: profile.id, including: [.files])?.hashString == second.hashString)
    }

    @Test("changing selection cancels obsolete detail work")
    func changingSelectionCancelsDetails() async throws {
        let profile = makeProfile()
        let client = StubRPCClient(detailDelay: .milliseconds(120))
        let factory = StubRPCClientFactory { _ in client }
        let model = makeModel(profile: profile, factory: factory)
        await model.refresh()
        let firstTorrent = try #require(model.torrents.first)
        let secondTorrent = TorrentSummary(
            id: 2,
            hashString: "hash-2",
            name: "Second",
            status: TransmissionTorrentStatus.downloading.rawValue,
            percentDone: 0.25,
            rateDownload: 1,
            rateUpload: 0,
            sizeWhenDone: 100,
            leftUntilDone: 75,
            eta: 60,
            uploadRatio: 0,
            peersConnected: 1,
            downloadDir: "/downloads"
        )

        async let firstLoad: Void = model.loadDetails(for: firstTorrent)
        try await Task.sleep(for: .milliseconds(20))
        await model.loadDetails(for: secondTorrent)
        _ = await firstLoad

        #expect(await client.cancelledTorrentDetailsCount == 1)
        #expect(model.selectedTorrentDetails?.hashString == "hash-2")
    }

    @Test("torrent refresh does not invalidate sidebar-facing observation")
    func torrentRefreshDoesNotInvalidateSidebarObservation() async {
        let profile = makeProfile()
        let factory = StubRPCClientFactory()
        let model = makeModel(profile: profile, factory: factory)
        let invalidated = LockedFlag()

        withObservationTracking {
            _ = model.profiles
            _ = model.selectedProfileID
        } onChange: {
            invalidated.set()
        }

        await model.refresh()

        #expect(invalidated.value == false)
    }

    @Test("identical refresh does not republish torrents")
    func identicalRefreshDoesNotRepublishTorrents() async {
        let profile = makeProfile()
        let factory = StubRPCClientFactory()
        let model = makeModel(profile: profile, factory: factory)
        await model.refresh()
        let invalidated = LockedFlag()

        withObservationTracking {
            _ = model.torrents
        } onChange: {
            invalidated.set()
        }

        await model.refresh()

        #expect(invalidated.value == false)
    }

    @Test("section observation ignores progress telemetry but follows completion and metadata")
    func sectionObservation() {
        func summary(progress: Double, metadata: Double = 1) -> TorrentSummary {
            TorrentSummary(id: 1, hashString: "section-observation", name: "Movie", status: 4,
                percentDone: progress, metadataPercentComplete: metadata, rateDownload: 1, rateUpload: 0,
                sizeWhenDone: 100, leftUntilDone: progress == 1 ? 0 : 50, eta: 60,
                uploadRatio: 0, peersConnected: 1, downloadDir: "/downloads")
        }
        let record = TorrentRecord(summary(progress: 0.5), sourceID: UUID())
        let changed = LockedFlag()
        withObservationTracking {
            _ = record.isUnfinished
        } onChange: { changed.set() }
        record.apply(summary(progress: 0.75))
        #expect(!changed.value)
        record.apply(summary(progress: 1))
        #expect(changed.value)
        #expect(!record.isUnfinished)
        record.apply(summary(progress: 1, metadata: 0.5))
        #expect(record.isUnfinished)
    }

    @Test("telemetry refresh mutates one stable torrent record without republishing structure")
    func telemetryRefreshKeepsStableRecord() async throws {
        let profile = makeProfile()
        let factory = StubRPCClientFactory()
        let model = makeModel(profile: profile, factory: factory)
        await model.refresh()
        let client = try #require(factory.clients.first)
        let originalRecord = try #require(model.torrentRecords.first)
        let originalRevision = model.torrentStructureRevision
        let structureInvalidated = LockedFlag()

        withObservationTracking {
            _ = model.torrentRecords
            _ = model.torrentStructureRevision
        } onChange: {
            structureInvalidated.set()
        }

        await client.setTorrentRateDownload(4096)
        await model.refresh()

        let updatedRecord = try #require(model.torrentRecords.first)
        #expect(updatedRecord === originalRecord)
        #expect(updatedRecord.summary.rateDownload == 4096)
        #expect(model.torrentStructureRevision == originalRevision)
        #expect(structureInvalidated.value == false)
    }

    @Test("recently-active removal deletes the matching stable record")
    func recentlyActiveRemovalDeletesRecord() async throws {
        let profile = makeProfile()
        let factory = StubRPCClientFactory()
        let model = makeModel(profile: profile, factory: factory)
        await model.refresh()
        let client = try #require(factory.clients.first)

        await client.setRecentlyActiveUpdate(.delta(changed: [], removedIDs: [1]))
        await model.refresh()

        #expect(model.torrentRecords.isEmpty)
        #expect(model.torrents.isEmpty)
    }

    @Test("automatic cache keeps every recent server and expires two-month-old entries despite the legacy toggle")
    func automaticCacheExpiry() async throws {
        let profiles = (0..<6).map { index in RemoteProfile(id: UUID(), name: "Server \(index)", rpcURL: URL(string: "http://server\(index)/rpc")!, username: "") }
        let store = MemoryProfileStore(profiles: profiles)
        try store.savePreferences(GlassRemotePreferences(isTorrentCachingEnabled: false, cachedServerLimit: 1))
        let cached = TorrentSummary(id: 55, hashString: "cached", name: "Cached", status: 0, percentDone: 1, rateDownload: 0, rateUpload: 0, sizeWhenDone: 100, leftUntilDone: 0, eta: -1, uploadRatio: 0, peersConnected: nil, downloadDir: nil)
        try store.saveTorrentCache(profiles.enumerated().map { index, profile in
            CachedTorrentList(profileID: profile.id, torrents: [cached], refreshedAt: index == 5 ? Calendar.current.date(byAdding: .month, value: -3, to: Date())! : Date())
        })
        let client = StubRPCClient()
        await client.setFetchTorrentsError(TestError.failed)
        let model = RemoteAppModel(profileStore: store, credentialStore: MemoryCredentialStore(password: "secret"), rpcClientFactory: { _ in client })
        for profile in profiles { await model.refresh(sourceID: profile.id) }
        #expect(model.preferences.isTorrentCachingEnabled)
        for profile in profiles.prefix(5) { #expect(model.sources.first { $0.id == profile.id }?.records.first?.hashString == "cached") }
        #expect(model.sources.first { $0.id == profiles[5].id }?.records.isEmpty == true)
    }

    @Test("refresh defers torrent cache persistence")
    func refreshDefersTorrentCachePersistence() async {
        let profile = makeProfile()
        let factory = StubRPCClientFactory()
        let store = MemoryProfileStore(profiles: [profile])
        let model = RemoteAppModel(
            profileStore: store,
            credentialStore: MemoryCredentialStore(password: "secret"),
            rpcClientFactory: factory.make(config:)
        )

        await model.refresh()

        #expect(store.torrentCacheSaveCount == 0)
    }

    @Test("invalid filesystem rename is rejected before contacting Transmission", arguments: [" Either / Or ", ".", ".."])
    func renameRejectsInvalidPath(name: String) async throws {
        let factory = StubRPCClientFactory()
        let model = makeModel(profile: makeProfile(), factory: factory)
        await model.refresh()
        let torrent = try #require(model.torrents.first)
        let client = try #require(factory.clients.first)
        #expect(await model.rename(torrent, to: name) == false)
        #expect(await client.renamedPaths.isEmpty)
        #expect(model.torrents.first?.name == torrent.name)
        #expect(model.errorMessage?.contains("cannot contain /") == true)
    }

    @Test("rename accepts a confirmed change after an RPC error")
    func renameAcceptsConfirmedChangeAfterRPCError() async throws {
        let profile = makeProfile()
        let factory = StubRPCClientFactory()
        let model = makeModel(profile: profile, factory: factory)
        await model.refresh()
        let torrent = try #require(model.torrents.first)
        let client = try #require(factory.clients.first)
        await client.setRenameBehavior(error: TestError.failed, appliesBeforeThrow: true)

        let didRename = await model.rename(torrent, to: "Spider-Gwen")

        #expect(didRename)
        #expect(model.errorMessage == nil)
        #expect(model.torrents.first?.name == "Spider-Gwen")
    }

    @Test("refresh failures are inline state instead of alert errors")
    func refreshFailuresAreInlineStateInsteadOfAlertErrors() async throws {
        let profile = makeProfile()
        let failingClient = StubRPCClient()
        await failingClient.setFetchTorrentsError(TestError.failed)
        let factory = StubRPCClientFactory { _ in failingClient }
        let model = makeModel(profile: profile, factory: factory)

        await model.refresh()

        #expect(model.errorMessage == nil)
        #expect(model.refreshErrorMessage != nil)
        #expect(model.torrents.isEmpty)
    }

    @Test("trashes source torrent only after successful add")
    func trashesSourceTorrentOnlyAfterSuccessfulAdd() async throws {
        let profile = makeProfile()
        let sourceURL = URL(fileURLWithPath: "/tmp/source.torrent")
        let disposer = RecordingTorrentSourceFileDisposer()
        let failingClient = StubRPCClient()
        await failingClient.setAddTorrentError(TestError.failed)
        let factory = StubRPCClientFactory { _ in failingClient }
        let model = makeModel(profile: profile, factory: factory, disposer: disposer)

        let failed = await model.addTorrentFile(
            Data([0x01]),
            downloadDirectory: nil,
            sourceURL: sourceURL,
            trashSourceOnSuccess: true
        )
        #expect(failed == false)
        #expect(disposer.trashedURLs.isEmpty)

        let succeedingClient = StubRPCClient()
        factory.makeClient = { _ in succeedingClient }
        model.saveProfile(profile, password: "secret")

        let succeeded = await model.addTorrentFile(
            Data([0x02]),
            downloadDirectory: nil,
            sourceURL: sourceURL,
            trashSourceOnSuccess: true
        )
        #expect(succeeded)
        #expect(disposer.trashedURLs == [sourceURL])
    }

    @Test("local source refresh uses local session and not RPC")
    func localSourceRefreshUsesLocalSessionAndNotRPC() async throws {
        let factory = StubRPCClientFactory()
        let localSession = StubLocalTransmissionSession()
        let model = makeModel(profiles: [], factory: factory, localSession: localSession)

        await model.refresh()

        #expect(model.isLocalSourceSelected)
        #expect(model.torrents.isEmpty == false)
        #expect(factory.createdCount == 0)
        #expect(await localSession.fetchSnapshotCount == 1)
    }

    @Test("local source imports torrent files and trashes source after success")
    func localSourceImportsTorrentFilesAndTrashesSourceAfterSuccess() async throws {
        let sourceURL = URL(fileURLWithPath: "/tmp/local-source.torrent")
        let disposer = RecordingTorrentSourceFileDisposer()
        let factory = StubRPCClientFactory()
        let localSession = StubLocalTransmissionSession()
        let model = makeModel(profiles: [], factory: factory, disposer: disposer, localSession: localSession)

        let succeeded = await model.addTorrentFile(
            Data([0x03]),
            downloadDirectory: "/Users/me/Downloads",
            sourceURL: sourceURL,
            trashSourceOnSuccess: true
        )

        #expect(succeeded)
        #expect(disposer.trashedURLs == [sourceURL])
        #expect(model.downloadDirectoriesForSelectedProfile() == ["/Users/me/Downloads"])
        #expect(await localSession.addTorrentFileCount == 1)
        #expect(factory.createdCount == 0)
    }

    @Test("local source moves torrent data to the selected directory")
    func localSourceMovesTorrentData() async throws {
        let localSession = StubLocalTransmissionSession()
        let model = makeModel(
            profiles: [],
            factory: StubRPCClientFactory(),
            localSession: localSession
        )
        await model.refresh()
        let torrent = try #require(model.torrents.first)

        let moved = await model.moveLocalData(torrent, to: "/Users/me/Movies")

        #expect(moved)
        #expect(await localSession.movedData == ["local-hash": "/Users/me/Movies"])
        #expect(model.downloadDirectoriesForSelectedProfile().first == "/Users/me/Movies")
    }

    @Test("torrent file dialog can target a source other than the sidebar selection")
    func torrentFileCanTargetAnotherSource() async {
        let profile = makeProfile()
        let factory = StubRPCClientFactory()
        let localSession = StubLocalTransmissionSession()
        let model = makeModel(profiles: [profile], factory: factory, localSession: localSession)

        #expect(model.selectedSourceID == profile.id)

        let succeeded = await model.addTorrentFile(
            Data([0x04]),
            downloadDirectory: "/Users/me/Torrents",
            sourceID: model.localSourceID
        )
        model.setDownloadDirectory("/Users/me/Torrents", isFavorite: true, for: model.localSourceID)

        #expect(succeeded)
        #expect(await localSession.addTorrentFileCount == 1)
        #expect(factory.createdCount == 0)
        #expect(model.downloadDirectories(for: model.localSourceID) == ["/Users/me/Torrents"])
        #expect(model.favoriteDownloadDirectories(for: model.localSourceID) == ["/Users/me/Torrents"])
    }

    @Test("auto clean renames selected paths before the torrent root")
    func autoCleanRenamesChildrenBeforeRoot() async throws {
        let profile = makeProfile()
        let client = StubRPCClient()
        let factory = StubRPCClientFactory { _ in client }
        let model = makeModel(profile: profile, factory: factory)
        let child = TorrentPathRename(path: "Spider-Noir/Show.S02E20.mkv", name: "S02E20.mkv")

        let succeeded = await model.addTorrentFile(
            Data([0x05]),
            downloadDirectory: nil,
            namingPlan: TorrentAddNamingPlan(rootName: "Spider Noir", pathRenames: [child])
        )

        #expect(succeeded)
        #expect(await client.renamedPaths == [
            child,
            TorrentPathRename(path: "Spider-Noir", name: "Spider Noir")
        ])
    }

    @Test("a flat season root keeps its source-scoped display name across restart without caching")
    func flatSeasonNameSurvivesRestart() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = makeProfile()
        let otherProfile = RemoteProfile(name: "Other", rpcURL: URL(string: "http://other.test:9091/transmission/rpc")!, username: "")
        let store = FileProfileStore(fileURL: directory.appendingPathComponent("profiles.json"))
        try store.saveProfiles([profile, otherProfile])
        try store.savePreferences(GlassRemotePreferences(isTorrentCachingEnabled: false))
        let client = StubRPCClient()
        let factory = StubRPCClientFactory { _ in client }
        let model = RemoteAppModel(profileStore: store, credentialStore: MemoryCredentialStore(password: "secret"), rpcClientFactory: factory.make(config:))
        #expect(await model.addTorrentFile(
            Data([0x05]), torrentName: "Fargo 4", downloadDirectory: "/Volumes/and",
            namingPlan: TorrentAddNamingPlan(rootName: "Fargo", pathRenames: [], displayName: "Fargo 4")
        ))
        await model.refresh()
        let record = try #require(model.torrentRecords.first)
        #expect(record.summary.name == "Fargo")
        #expect(record.displayName == "Fargo 4")
        #expect(await client.renamedPaths == [TorrentPathRename(path: "Spider-Noir", name: "Fargo")])

        let restored = RemoteAppModel(profileStore: store, credentialStore: MemoryCredentialStore(password: "secret"), rpcClientFactory: factory.make(config:))
        await restored.refresh()
        let restoredRecord = try #require(restored.torrentRecords.first)
        #expect(restoredRecord.summary.name == "Fargo")
        #expect(restoredRecord.displayName == "Fargo 4")
        restored.selectedProfileID = otherProfile.id
        await restored.refresh()
        #expect(try #require(restored.torrentRecords.first).displayName == nil)
        restored.selectedProfileID = profile.id
        #expect(await restored.rename(restoredRecord.summary, to: "Fargo Four"))
        #expect(restoredRecord.summary.name == "Fargo")
        #expect(restoredRecord.displayName == "Fargo Four")
        #expect(await client.renamedPaths.count == 1)
        #expect(try store.loadTorrentDisplayNames()[restoredRecord.id]?.displayName == "Fargo Four")
        try await client.renamePath(id: restoredRecord.hashString, path: "Fargo", name: "External name")
        await restored.refresh()
        #expect(restoredRecord.summary.name == "External name")
        #expect(restoredRecord.displayName == nil)
        #expect(await restored.remove(restoredRecord.summary, deleteData: false))
        #expect(try store.loadTorrentDisplayNames().isEmpty)
    }
}

private func magnetFixture() -> (Data, String) {
    let name = "Example.Movie.2020.1080p.mkv"
    let data = Data("d4:infod6:lengthi100e4:name\(name.utf8.count):\(name)ee".utf8)
    let hash = TorrentMetainfoIdentity.hashes(in: data).filter { $0.count == 40 }.sorted().first!
    return (data, "magnet:?xt=urn:btih:" + hash + "&dn=Example.Movie.2020.1080p.mkv")
}

@MainActor
private func makeModel(
    profile: RemoteProfile,
    factory: StubRPCClientFactory,
    disposer: RecordingTorrentSourceFileDisposer = RecordingTorrentSourceFileDisposer(),
    completionNotifier: (any TorrentCompletionNotifying)? = nil
) -> RemoteAppModel {
    RemoteAppModel(
        profileStore: MemoryProfileStore(profiles: [profile]),
        credentialStore: MemoryCredentialStore(password: "secret"),
        torrentSourceFileDisposer: disposer,
        rpcClientFactory: factory.make(config:),
        completionNotifier: completionNotifier,
        completionPollingInterval: .seconds(60)
    )
}

@MainActor
private func makeModel(
    profiles: [RemoteProfile],
    factory: StubRPCClientFactory,
    disposer: RecordingTorrentSourceFileDisposer = RecordingTorrentSourceFileDisposer(),
    localSession: StubLocalTransmissionSession = StubLocalTransmissionSession(),
    completionNotifier: (any TorrentCompletionNotifying)? = nil
) -> RemoteAppModel {
    RemoteAppModel(
        profileStore: MemoryProfileStore(profiles: profiles),
        credentialStore: MemoryCredentialStore(password: "secret"),
        torrentSourceFileDisposer: disposer,
        rpcClientFactory: factory.make(config:),
        localSessionFactory: { localSession },
        completionNotifier: completionNotifier,
        completionPollingInterval: .seconds(60)
    )
}

private func makeProfile() -> RemoteProfile {
    RemoteProfile(
        id: UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!,
        name: "Ultra",
        rpcURL: URL(string: "http://192.168.1.1:9091/transmission/rpc")!,
        username: "admin"
    )
}

private enum TestError: Error {
    case failed
}

@MainActor
private final class RecordingTorrentCompletionNotifier: TorrentCompletionNotifying {
    private(set) var authorizationRequestCount = 0
    private(set) var completedTorrentNames: [String] = []
    private(set) var completedDisplayNames: [String] = []
    private(set) var completionDates: [Int?] = []
    private(set) var badgeClearCount = 0

    func requestAuthorization() {
        authorizationRequestCount += 1
    }

    func notifyTorrentCompleted(name: String) {
        completedTorrentNames.append(name)
    }

    func notifyTorrentCompleted(name: String, displayName: String, fileCount: Int?, filePath: String?, sourceID: UUID, hashString: String, downloadDirectory: String?, completionDate: Int?) {
        completedTorrentNames.append(name)
        completedDisplayNames.append(displayName)
        completionDates.append(completionDate)
    }

    func clearBadge() {
        badgeClearCount += 1
    }
}

private final class StubRPCClientFactory: @unchecked Sendable {
    private let lock = NSLock()
    var makeClient: @Sendable (TransmissionRPCConfig) -> StubRPCClient
    private(set) var clients: [StubRPCClient] = []
    private(set) var configs: [TransmissionRPCConfig] = []

    init(makeClient: @escaping @Sendable (TransmissionRPCConfig) -> StubRPCClient = { _ in StubRPCClient() }) {
        self.makeClient = makeClient
    }

    var createdCount: Int {
        lock.withLock { clients.count }
    }

    func make(config: TransmissionRPCConfig) -> any TransmissionRPCServicing {
        let client = makeClient(config)
        lock.withLock {
            configs.append(config)
            clients.append(client)
        }
        return client
    }
}

private actor StubRPCClient: TransmissionRPCServicing {
    private(set) var removedIDs: [String] = []
    private(set) var removalDataFlags: [Bool] = []
    private let fetchDelay: Duration?
    private let detailDelay: Duration?
    private var fetchTorrentsError: (any Error)?
    private var addTorrentError: (any Error)?
    private var renameError: (any Error)?
    private var renameAppliesBeforeThrow = false
    private var torrentName = "Spider-Noir"
    private var torrentRateDownload: Double = 1024
    private var inspectorPercentDone = 0.5
    private var inspectorFileBytesCompleted: UInt64 = 50
    private var recentlyActiveUpdate: TorrentCollectionUpdate?
    private var fetchTorrentsOverride: [TorrentSummary]?
    private var holdingQueuePosition = false
    private var queuePositionError: (any Error)?
    private var queuePositionContinuation: CheckedContinuation<Void, Never>?
    private var queuePositionWaiter: CheckedContinuation<Bool, Never>?
    private var didRequestQueuePosition = false
    private(set) var queuePositionMap: [String: Int] = [:]
    private var activeQueuePositionCalls = 0
    private(set) var maximumActiveQueuePositionCalls = 0
    private var holdingFilePriority = false
    private var rejectFilePriority = false
    private var filePriorityContinuation: CheckedContinuation<Void, Never>?
    private var filePriorityWaiter: CheckedContinuation<Void, Never>?
    private var didRequestFilePriority = false

    func holdFilePriority(rejected: Bool) {
        holdingFilePriority = true
        rejectFilePriority = rejected
        didRequestFilePriority = false
    }
    func waitForFilePriorityCall() async {
        if didRequestFilePriority { return }
        await withCheckedContinuation { filePriorityWaiter = $0 }
    }
    func releaseFilePriority() {
        holdingFilePriority = false
        filePriorityContinuation?.resume()
        filePriorityContinuation = nil
    }

    func holdQueuePosition(error: (any Error)?) {
        holdingQueuePosition = true
        queuePositionError = error
        didRequestQueuePosition = false
    }
    func waitForQueuePositionCall() async -> Bool {
        if didRequestQueuePosition { return true }
        return await withCheckedContinuation { continuation in
            queuePositionWaiter = continuation
            Task {
                try? await Task.sleep(for: .seconds(8))
                self.timeoutQueuePositionWaiter()
            }
        }
    }
    private func timeoutQueuePositionWaiter() {
        queuePositionWaiter?.resume(returning: false)
        queuePositionWaiter = nil
    }
    func releaseQueuePosition() {
        holdingQueuePosition = false
        queuePositionContinuation?.resume()
        queuePositionContinuation = nil
    }
    func setQueuePosition(ids: [String], position: Int) async throws {
        didRequestQueuePosition = true
        activeQueuePositionCalls += 1
        maximumActiveQueuePositionCalls = max(maximumActiveQueuePositionCalls, activeQueuePositionCalls)
        defer { activeQueuePositionCalls -= 1 }
        queuePositionWaiter?.resume(returning: true)
        queuePositionWaiter = nil
        if holdingQueuePosition { await withCheckedContinuation { queuePositionContinuation = $0 } }
        if let queuePositionError { throw queuePositionError }
        for id in ids { queuePositionMap[id] = position }
    }

    private var torrentHash = "hash-1"
    private var torrentVisible = true
    private var acceptsAddBeforeThrow = false
    private var repairFiles: [String]?
    private var repairFilesOffline = false
    func setRepairFiles(_ files: [String], offline: Bool = false) { repairFiles = files; repairFilesOffline = offline }
    private var renameFailurePath: String?
    private var holdingAdd = false
    private var addContinuation: CheckedContinuation<Void, Never>?
    private var addWaiter: CheckedContinuation<Void, Never>?
    private var renameWaiter: CheckedContinuation<Void, Never>?
    private(set) var addedFiles: [(data: Data, directory: String?, selection: TorrentAddFileSelection?)] = []
    func configureQueuedAdd(hash: String, visible: Bool, acceptsBeforeThrow: Bool) {
        torrentHash = hash; torrentVisible = visible; acceptsAddBeforeThrow = acceptsBeforeThrow
    }
    func setRenameFailurePath(_ path: String?) { renameFailurePath = path }
    func holdAdd() { holdingAdd = true }
    func waitForAdd() async {
        if !addedFiles.isEmpty { return }
        await withCheckedContinuation { addWaiter = $0 }
    }
    func releaseAdd() { holdingAdd = false; addContinuation?.resume(); addContinuation = nil }
    func waitForRename() async {
        if !renamedPaths.isEmpty { return }
        await withCheckedContinuation { renameWaiter = $0 }
    }
    private var addTorrentWasDuplicate = false
    private(set) var fetchTorrentsCount = 0
    private(set) var fetchSessionStatsCount = 0
    private(set) var fetchFreeSpaceCount = 0
    private(set) var fetchTorrentDetailsCount = 0
    private(set) var fetchTorrentFilesCount = 0
    private(set) var fetchTorrentPeersCount = 0
    private(set) var cancelledTorrentDetailsCount = 0
    private(set) var renamedPaths: [TorrentPathRename] = []
    private(set) var stoppedIDs: [String] = []
    private(set) var startRequests: [[String]] = []
    private(set) var stopRequests: [[String]] = []
    private var torrentFetchWaiter: (count: Int, continuation: CheckedContinuation<Void, Never>)?

    func waitForTorrentFetch(count: Int) async {
        guard fetchTorrentsCount < count else { return }
        await withCheckedContinuation { torrentFetchWaiter = (count, $0) }
    }

    init(fetchDelay: Duration? = nil, detailDelay: Duration? = nil) {
        self.fetchDelay = fetchDelay
        self.detailDelay = detailDelay
    }

    func setAddTorrentError(_ error: (any Error)?) {
        addTorrentError = error
    }

    func setAddTorrentWasDuplicate(_ wasDuplicate: Bool) {
        addTorrentWasDuplicate = wasDuplicate
    }

    func setFetchTorrentsError(_ error: (any Error)?) {
        fetchTorrentsError = error
    }

    func setRenameBehavior(error: (any Error)?, appliesBeforeThrow: Bool) {
        renameError = error
        renameAppliesBeforeThrow = appliesBeforeThrow
    }

    func setTorrentRateDownload(_ rate: Double) {
        torrentRateDownload = rate
    }

    func setInspectorProgress(percentDone: Double, fileBytesCompleted: UInt64) {
        inspectorPercentDone = percentDone
        inspectorFileBytesCompleted = fileBytesCompleted
    }

    func setRecentlyActiveUpdate(_ update: TorrentCollectionUpdate?) {
        recentlyActiveUpdate = update
    }
    func setFetchTorrents(_ torrents: [TorrentSummary]?) {
        fetchTorrentsOverride = torrents
    }

    func testConnection() async throws {}

    func fetchDefaultDownloadDirectory() async throws -> String? {
        "/downloads"
    }

    func fetchDefaultFreeSpace() async throws -> ServerFreeSpace? {
        fetchFreeSpaceCount += 1
        return ServerFreeSpace(path: "/downloads", sizeBytes: 1024)
    }

    func fetchSessionStats() async throws -> SessionStats {
        fetchSessionStatsCount += 1
        return try JSONDecoder().decode(
            SessionStats.self,
            from: #"{"downloadSpeed":1,"uploadSpeed":2}"#.data(using: .utf8)!
        )
    }

    func fetchSessionSettings() async throws -> TransmissionSessionSettings {
        try JSONDecoder().decode(
            TransmissionSessionSettings.self,
            from: #"{"version":"test"}"#.data(using: .utf8)!
        )
    }

    func setSessionSettings(_ patch: TransmissionSessionSettingsPatch) async throws {}

    func fetchTorrents() async throws -> [TorrentSummary] {
        fetchTorrentsCount += 1
        if let waiter = torrentFetchWaiter, fetchTorrentsCount >= waiter.count {
            torrentFetchWaiter = nil
            waiter.continuation.resume()
        }
        if let fetchDelay {
            try await Task.sleep(for: fetchDelay)
        }
        if let fetchTorrentsError {
            throw fetchTorrentsError
        }
        if let fetchTorrentsOverride { return fetchTorrentsOverride }
        guard torrentVisible else { return [] }
        return [
            TorrentSummary(
                id: 1,
                hashString: torrentHash,
                name: torrentName,
                status: TransmissionTorrentStatus.downloading.rawValue,
                percentDone: 0.5,
                rateDownload: torrentRateDownload,
                rateUpload: 0,
                sizeWhenDone: 100,
                leftUntilDone: 50,
                eta: 60,
                uploadRatio: 0,
                peersConnected: 1,
                downloadDir: "/downloads",
                queuePosition: 0
            )
        ]
    }

    func fetchRecentlyActiveTorrents() async throws -> TorrentCollectionUpdate {
        if let recentlyActiveUpdate {
            return recentlyActiveUpdate
        }
        return .full(try await fetchTorrents())
    }

    func fetchTorrentDetails(hashString: String) async throws -> TorrentDetails {
        fetchTorrentDetailsCount += 1
        if let detailDelay {
            do {
                try await Task.sleep(for: detailDelay)
            } catch {
                cancelledTorrentDetailsCount += 1
                throw error
            }
        }
        return TorrentDetails(
            id: 1,
            hashString: hashString,
            name: "Spider-Noir",
            percentDone: inspectorPercentDone
        )
    }

    private var holdNextFileResponse = false
    private var fileResponseGate: CheckedContinuation<Void, Never>?
    func pauseNextFileResponse() { holdNextFileResponse = true }
    func waitForPausedFileResponse() async { while fileResponseGate == nil { await Task.yield() } }
    func releaseFileResponse() { fileResponseGate?.resume(); fileResponseGate = nil }

    func fetchTorrentFiles(hashString: String) async throws -> TorrentDetails {
        fetchTorrentFilesCount += 1
        if hashString.hasPrefix("show-"), let number = Int(hashString.dropFirst(5)) {
            return TorrentDetails(id: number, hashString: hashString, name: "Show",
                files: ["01", "02"].map { TorrentFile(name: "Show/S0\(number)E\($0).mkv", length: 50, bytesCompleted: 0) })
        }
        let capturedBytes = inspectorFileBytesCompleted
        if holdNextFileResponse {
            holdNextFileResponse = false
            await withCheckedContinuation { fileResponseGate = $0 }
        }
        if repairFilesOffline { throw URLError(.notConnectedToInternet) }
        if let repairFiles {
            return TorrentDetails(id: 1, hashString: hashString, name: torrentName,
                files: repairFiles.map { TorrentFile(name: $0, length: 100, bytesCompleted: 50) })
        }
        return TorrentDetails(
            id: 1,
            hashString: hashString,
            name: torrentName,
            files: [
                TorrentFile(
                    name: "Episode.mkv",
                    length: 100,
                    bytesCompleted: capturedBytes
                )
            ],
            fileStats: [TorrentFileStats(bytesCompleted: capturedBytes, wanted: true, priority: 0)]
        )
    }

    func fetchTorrentPeers(hashString: String) async throws -> TorrentDetails {
        fetchTorrentPeersCount += 1
        return TorrentDetails(id: 1, hashString: hashString, name: "Spider-Noir")
    }

    func addMagnet(_ magnet: String, downloadDirectory: String?) async throws -> TorrentAddResult? {
        TorrentAddResult(hashString: "hash-1", name: torrentName, wasDuplicate: false)
    }

    func addTorrentFile(
        data: Data,
        torrentName: String?,
        downloadDirectory: String?,
        fileSelection: TorrentAddFileSelection?
    ) async throws -> TorrentAddResult? {
        addedFiles.append((data, downloadDirectory, fileSelection))
        addWaiter?.resume(); addWaiter = nil
        if holdingAdd { await withCheckedContinuation { addContinuation = $0 } }
        if acceptsAddBeforeThrow { torrentVisible = true }
        if let addTorrentError { throw addTorrentError }
        torrentVisible = true
        return TorrentAddResult(
            hashString: torrentHash,
            name: torrentName ?? self.torrentName,
            wasDuplicate: addTorrentWasDuplicate
        )
    }

    func start(ids: [String]) async throws { startRequests.append(ids) }
    func stop(ids: [String]) async throws {
        stopRequests.append(ids)
        stoppedIDs.append(contentsOf: ids)
    }
    func remove(ids: [String], deleteLocalData: Bool) async throws { removedIDs += ids; removalDataFlags.append(deleteLocalData) }
    func verify(ids: [String]) async throws {}
    func reannounce(ids: [String]) async throws {}
    func queueMoveTop(ids: [String]) async throws {}
    func queueMoveUp(ids: [String]) async throws {}
    func queueMoveDown(ids: [String]) async throws {}
    func queueMoveBottom(ids: [String]) async throws {}
    func renamePath(id: String, path: String, name: String) async throws {
        renamedPaths.append(TorrentPathRename(path: path, name: name))
        renameWaiter?.resume(); renameWaiter = nil
        if renameFailurePath == path { throw TestError.failed }
        if let files = repairFiles, renameError == nil || renameAppliesBeforeThrow {
            let parent = (path as NSString).deletingLastPathComponent
            repairFiles = files.map { $0 == path ? (parent.isEmpty ? name : parent + "/" + name) : $0 }
            if let renameError { throw renameError }
            return
        }
        if renameAppliesBeforeThrow {
            torrentName = name
        }
        if let renameError {
            throw renameError
        }
        torrentName = name
    }
    func setFileWanted(ids: [String], fileIndices: [Int], wanted: Bool) async throws {}
    func setFilePriority(ids: [String], fileIndices: [Int], priority: Int) async throws {
        didRequestFilePriority = true
        filePriorityWaiter?.resume()
        filePriorityWaiter = nil
        if holdingFilePriority { await withCheckedContinuation { filePriorityContinuation = $0 } }
        if rejectFilePriority { throw TestError.failed }
    }
    func setTorrentPriority(ids: [String], priority: Int) async throws {}
}

private actor StubLocalTransmissionSession: LocalTransmissionServicing {
    private(set) var shutdownCount = 0
    func shutdown() { shutdownCount += 1 }

    private var completionProgress: Double?
    private var completionDate: Int?
    private var completionRemaining: UInt64?
    func setCompletionProgress(_ value: Double, doneDate: Int? = nil, leftUntilDone: UInt64? = nil) {
        completionProgress = value
        completionDate = doneDate
        completionRemaining = leftUntilDone
    }
    private var metadata = Data()
    private var holdsMetadata = false
    private var metadataContinuation: CheckedContinuation<Void, Error>?
    private var metadataWaiter: CheckedContinuation<Void, Never>?
    private(set) var metadataRequestCount = 0
    func setMetadata(_ data: Data, held: Bool) { metadata = data; holdsMetadata = held }
    func waitForMetadataRequest() async {
        if metadataRequestCount > 0 { return }
        await withCheckedContinuation { metadataWaiter = $0 }
    }
    func releaseMetadata() {
        holdsMetadata = false
        metadataContinuation?.resume(); metadataContinuation = nil
    }
    private func cancelMetadata() {
        metadataContinuation?.resume(throwing: CancellationError()); metadataContinuation = nil
    }
    func resolveMagnetMetainfo(_ magnet: String) async throws -> Data {
        try Task.checkCancellation()
        metadataRequestCount += 1
        metadataWaiter?.resume(); metadataWaiter = nil
        if holdsMetadata {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { metadataContinuation = $0 }
            } onCancel: { Task { await self.cancelMetadata() } }
        }
        try Task.checkCancellation()
        return metadata
    }

    private(set) var fetchSnapshotCount = 0
    private(set) var addedFiles: [(data: Data, directory: String?, selection: TorrentAddFileSelection?)] = []
    private(set) var renamedPaths: [TorrentPathRename] = []
    private(set) var addTorrentFileCount = 0
    private(set) var movedData: [String: String] = [:]
    func locateData(id: String, at folder: String) async throws {}

    func fetchSnapshot() async throws -> TorrentProviderSnapshot {
        fetchSnapshotCount += 1
        return TorrentProviderSnapshot(
            stats: try JSONDecoder().decode(
                SessionStats.self,
                from: #"{"downloadSpeed":1,"uploadSpeed":2}"#.data(using: .utf8)!
            ),
            torrents: [makeLocalTorrent()],
            freeSpace: ServerFreeSpace(path: "/Users/me/Downloads", sizeBytes: 1024)
        )
    }

    func fetchDefaultDownloadDirectory() async throws -> String? {
        "/Users/me/Downloads"
    }

    func fetchSessionSettings() async throws -> TransmissionSessionSettings {
        try JSONDecoder().decode(
            TransmissionSessionSettings.self,
            from: #"{"version":"local-test","download-dir":"/Users/me/Downloads"}"#.data(using: .utf8)!
        )
    }

    func setSessionSettings(_ patch: TransmissionSessionSettingsPatch) async throws {}

    func fetchTorrentDetails(hashString: String) async throws -> TorrentDetails {
        TorrentDetails(id: 7, hashString: hashString, name: "Local", percentDone: completionProgress, sizeWhenDone: 100, leftUntilDone: completionRemaining, doneDate: completionDate)
    }

    func addMagnet(_ magnet: String, downloadDirectory: String?) async throws -> TorrentAddResult? {
        TorrentAddResult(hashString: "local-hash", name: "Local", wasDuplicate: false)
    }

    func addTorrentFile(
        data: Data,
        torrentName: String?,
        downloadDirectory: String?,
        fileSelection: TorrentAddFileSelection?
    ) async throws -> TorrentAddResult? {
        addTorrentFileCount += 1
        addedFiles.append((data, downloadDirectory, fileSelection))
        return TorrentAddResult(hashString: "local-hash", name: torrentName ?? "Local", wasDuplicate: false)
    }

    func start(ids: [String]) async throws {}
    func stop(ids: [String]) async throws {}
    func remove(ids: [String], deleteLocalData: Bool) async throws {}
    func verify(ids: [String]) async throws {}
    func reannounce(ids: [String]) async throws {}
    func queueMoveTop(ids: [String]) async throws {}
    func queueMoveUp(ids: [String]) async throws {}
    func queueMoveDown(ids: [String]) async throws {}
    func queueMoveBottom(ids: [String]) async throws {}
    func moveData(id: String, to downloadDirectory: String) async throws {
        movedData[id] = downloadDirectory
    }
    func renamePath(id: String, path: String, name: String) async throws { renamedPaths.append(TorrentPathRename(path: path, name: name)) }
    func setFileWanted(ids: [String], fileIndices: [Int], wanted: Bool) async throws {}
    func setFilePriority(ids: [String], fileIndices: [Int], priority: Int) async throws {}
    func setTorrentPriority(ids: [String], priority: Int) async throws {}

    private func makeLocalTorrent() -> TorrentSummary {
        TorrentSummary(
            id: 7,
            hashString: "local-hash",
            name: "Local",
            status: TransmissionTorrentStatus.downloading.rawValue,
            percentDone: completionProgress ?? 0.1,
            rateDownload: 3,
            rateUpload: 4,
            sizeWhenDone: 100,
            leftUntilDone: completionRemaining ?? completionProgress.map { UInt64(100 * (1 - $0)) } ?? 90,
            eta: 60,
            uploadRatio: 0,
            peersConnected: 2,
            downloadDir: "/Users/me/Downloads",
            queuePosition: 0,
            doneDate: completionDate
        )
    }
}

private final class MemoryProfileStore: ProfileStore, @unchecked Sendable {
    private let lock = NSLock()
    private var profiles: [RemoteProfile]
    private var preferences = GlassRemotePreferences()
    private var torrentCache: [CachedTorrentList] = []
    private var torrentCacheSaveCounter = 0
    private var addQueue: [TorrentAddQueueEntry] = []
    private var refusesQueueWrites = false
    func rejectQueueWrites() { lock.withLock { refusesQueueWrites = true } }
    private var history: [DownloadDirectoryHistory] = []
    private var displayNames: [String: TorrentStoredDisplayName] = [:]

    init(profiles: [RemoteProfile]) {
        self.profiles = profiles
    }

    func loadTorrentAddQueue() throws -> [TorrentAddQueueEntry] { lock.withLock { addQueue } }
    func saveTorrentAddQueue(_ queue: [TorrentAddQueueEntry]) throws {
        try lock.withLock {
            if refusesQueueWrites { throw TestError.failed }
            addQueue = queue
        }
    }

    func loadProfiles() throws -> [RemoteProfile] {
        lock.withLock { profiles }
    }

    func saveProfiles(_ profiles: [RemoteProfile]) throws {
        lock.withLock {
            self.profiles = profiles
        }
    }

    func loadPreferences() throws -> GlassRemotePreferences {
        lock.withLock { preferences }
    }

    func savePreferences(_ preferences: GlassRemotePreferences) throws {
        lock.withLock {
            self.preferences = preferences
        }
    }

    func loadTorrentCache() throws -> [CachedTorrentList] {
        lock.withLock { torrentCache }
    }

    func saveTorrentCache(_ cache: [CachedTorrentList]) throws {
        lock.withLock {
            torrentCache = cache
            torrentCacheSaveCounter += 1
        }
    }

    var torrentCacheSaveCount: Int {
        lock.withLock { torrentCacheSaveCounter }
    }

    func loadDownloadDirectoryHistory() throws -> [DownloadDirectoryHistory] {
        lock.withLock { history }
    }

    func saveDownloadDirectoryHistory(_ history: [DownloadDirectoryHistory]) throws {
        lock.withLock {
            self.history = history
        }
    }

    func loadTorrentDisplayNames() throws -> [String: TorrentStoredDisplayName] {
        lock.withLock { displayNames }
    }

    func saveTorrentDisplayNames(_ names: [String: TorrentStoredDisplayName]) throws {
        lock.withLock { displayNames = names }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = false

    var value: Bool {
        lock.withLock { storage }
    }

    func set() {
        lock.withLock {
            storage = true
        }
    }
}

private final class MemoryCredentialStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var password: String

    init(password: String) {
        self.password = password
    }

    func password(for profileID: UUID) throws -> String {
        lock.withLock { password }
    }

    func savePassword(_ password: String, for profileID: UUID) throws {
        lock.withLock {
            self.password = password
        }
    }

    func deletePassword(for profileID: UUID) throws {
        lock.withLock {
            password = ""
        }
    }
}

private final class RecordingTorrentSourceFileDisposer: TorrentSourceFileDisposing, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var trashedURLs: [URL] = []

    func trashTorrentFileIfNeeded(_ url: URL?, matching data: Data?) {
        guard let url else { return }
        lock.withLock {
            trashedURLs.append(url)
        }
    }
}


@MainActor @Suite("Queued existing-file naming repairs", .serialized)
struct ExistingFileNameRepairTests {
    @Test func sourceRefreshAutomaticallyResumesRepairWithLostReply() async throws {
        let profile = makeProfile(), client = StubRPCClient()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = FileProfileStore(fileURL: folder.appendingPathComponent("profiles.json"))
        try store.saveProfiles([profile])
        await client.setRepairFiles(["The Walking Dead/S07E01 — ] Hd1080.mkv", "The Walking Dead/S07E02.mkv"])
        await client.setRenameBehavior(error: URLError(.timedOut), appliesBeforeThrow: true)
        let initial = RemoteAppModel(profileStore: store, credentialStore: MemoryCredentialStore(password: ""), rpcClientFactory: { _ in client })
        let torrent = try #require(try await client.fetchTorrents().first)
        _ = try initial.queueFileNameRepair(torrent, sourceID: profile.id)
        let restarted = RemoteAppModel(profileStore: store, credentialStore: MemoryCredentialStore(password: ""), rpcClientFactory: { _ in client })
        await restarted.refresh(sourceID: profile.id)
        for _ in 0..<100 {
            if try store.loadTorrentAddQueue().isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try store.loadTorrentAddQueue().isEmpty)
        #expect(await client.renamedPaths.count == 1)
        #expect(await client.addedFiles.isEmpty)
        #expect(await client.startRequests.isEmpty)
    }


    @Test func offlineAndPartialRepairSurviveRelaunchWithoutAddingOrStarting() async throws {
        let profile = makeProfile(), client = StubRPCClient()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = FileProfileStore(fileURL: folder.appendingPathComponent("profiles.json"))
        try store.saveProfiles([profile])
        let files = ["The Walking Dead/S07E01 — ] Hd1080.mkv", "The Walking Dead/S07E02 — ] Hd1080.mkv"]
        await client.setRepairFiles(files, offline: true)
        func model() -> RemoteAppModel {
            RemoteAppModel(profileStore: store, credentialStore: MemoryCredentialStore(password: ""),
                rpcClientFactory: { _ in client })
        }
        let initial = model()
        let torrent = TorrentSummary(id: 1, hashString: "hash-1", name: "The Walking Dead", status: 0,
            percentDone: 0.5, rateDownload: 0, rateUpload: 0, sizeWhenDone: 200, leftUntilDone: 100,
            eta: -1, uploadRatio: 0, peersConnected: nil, downloadDir: "/share")
        let id = try initial.queueFileNameRepair(torrent, sourceID: profile.id)
        #expect(try initial.queueFileNameRepair(torrent, sourceID: profile.id) == id)
        #expect(!(await initial.retryTorrentAddition(id)))
        #expect(try store.loadTorrentAddQueue().first?.fileNameRepair == true)
        #expect(await client.addedFiles.isEmpty)
        await client.setRepairFiles(files)
        await client.setRenameFailurePath(files[1])
        let retry = model()
        #expect(!(await retry.retryTorrentAddition(id)))
        #expect(try store.loadTorrentAddQueue().first?.completedRenames.count == 1)
        await client.setRenameFailurePath(nil)
        let recovered = model()
        #expect(await recovered.retryTorrentAddition(id))
        #expect(try store.loadTorrentAddQueue().isEmpty)
        #expect(await client.renamedPaths.filter { $0.path == files[0] }.count == 1)
        #expect(await client.startRequests.isEmpty)
        #expect(await client.stopRequests.isEmpty)
        #expect(await client.removedIDs.isEmpty)
        #expect(await client.addedFiles.isEmpty)
    }
}
