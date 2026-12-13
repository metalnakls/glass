import Foundation
import GlassRemoteCore
@testable import GlassRemoteServices
@testable import GlassRemoteUI
import Testing

@MainActor
@Suite("Torrent library presentation")
struct TorrentListPresentationTests {
    @Test("Season identities group queued, active and completed siblings before sectioning")
    func mixedStatusSeasonGroup() throws {
        let source = UUID()
        let records = (1...3).map { number in
            let summary = TorrentSummary(id: number, hashString: "season-\(number)", name: "The Walking Dead",
                status: number == 2 ? TransmissionTorrentStatus.downloading.rawValue : TransmissionTorrentStatus.stopped.rawValue,
                percentDone: Double(number - 1) / 2, rateDownload: 0, rateUpload: 0, sizeWhenDone: 100,
                leftUntilDone: UInt64((3 - number) * 50), eta: -1, uploadRatio: 0, peersConnected: nil, downloadDir: "/library")
            return TorrentRecord(summary, sourceID: source, season: .init(title: summary.name, season: number))
        }
        let rows = TorrentListRowPresentation.rows(records: records, pendingRenameNames: [:], expandedGroupIDs: [])
        #expect(rows.count == 1)
        let group = try #require(rows.first)
        #expect(group.groupMemberIDs == records.map(\.id))
        #expect(TorrentListSection.sections(for: rows).map(\.id) == ["unfinished"])
    }

    @Test("a lone season keeps the series title until a group supplies season labels", arguments: [false, true])
    func standaloneSeasonTitle(pending: Bool) throws {
        let source = UUID()
        let files = [TorrentFile(name: "S04E01.mkv", length: 1, bytesCompleted: 0)]
        let plan = try #require(TorrentNameCleaner.plan(rootName: "Walking Dead 4", files: files, selectedFileIndices: [0]))
        let record = TorrentRecord(filterRecord(source, season: 4, complete: false, rawName: plan.rootName).summary,
            sourceID: source, displayName: plan.displayName, season: plan.season,
            isAdding: pending, additionID: pending ? UUID() : nil)
        let rows = TorrentListRowPresentation.rows(records: [record], pendingRenameNames: [:], expandedGroupIDs: [])
        if case let .torrent(_, title) = try #require(rows.first).kind {
            #expect(title == "Walking Dead")
        } else { Issue.record("One season must remain a standalone row") }
        let renamed = TorrentListRowPresentation.rows(records: [record], pendingRenameNames: [record.id: "Custom Title"], expandedGroupIDs: [])
        if case let .torrent(_, title) = try #require(renamed.first).kind {
            #expect(title == "Custom Title")
        }
    }

    @Test("queued and failed seasons retain their group and actionable child identity")
    func queuedSeasonsStayGrouped() throws {
        let source = UUID()
        let existing = [filterRecord(source, season: 1, complete: true), filterRecord(source, season: 2, complete: true)]
        let pending = TorrentRecord(filterRecord(source, season: 3, complete: false, rawName: "Fargo").summary,
            sourceID: source, displayName: "Fargo", season: TorrentSeasonDescriptor(title: "Fargo", season: 3),
            isAdding: true, additionID: UUID())
        let records = existing + [pending]
        var stableGroupID: String?
        for phase in [TorrentAdditionPhase.queued, .failed] {
            pending.updateAddition(phase: phase, error: phase == .failed ? "RPC unavailable" : nil)
            let rows = TorrentListRowPresentation.rows(records: records, pendingRenameNames: [:], expandedGroupIDs: [])
            let group = try #require(rows.first)
            #expect(rows.count == 1)
            #expect(group.groupMemberIDs == records.map(\.id))
            if let stableGroupID { #expect(group.id == stableGroupID) }
            stableGroupID = group.id
            #expect(group.selectedGroup?.torrents.map(\.hashString) == existing.map(\.hashString))
            let expanded = TorrentListRowPresentation.rows(records: records, pendingRenameNames: [:], expandedGroupIDs: [group.id])
            #expect(expanded.map(\.id) == [group.id] + records.map(\.id))
            let child = try #require(expanded.first { $0.id == pending.id })
            if case let .torrent(record, name) = child.kind {
                #expect(record === pending)
                #expect(name == "Season 3")
                #expect(record.additionPhase == phase)
            } else { Issue.record("Pending season must remain a child row") }
            for filter in [TorrentGroup.all, .downloading, .completed] {
                #expect(TorrentLibraryFilter.records(records, group: filter).map(\.id) == records.map(\.id))
            }
        }
    }

    @Test("pending-only groups have no provider selection")
    func queuedOnlyGroupHasNoProviderSelection() {
        let source = UUID()
        let records = (1...2).map { season in
            TorrentRecord(filterRecord(source, season: season, complete: false).summary,
                sourceID: source, isAdding: true, additionID: UUID())
        }
        let rows = TorrentListRowPresentation.rows(records: records, pendingRenameNames: [:], expandedGroupIDs: [])
        #expect(rows.count == 1)
        #expect(rows.first?.groupMemberIDs?.count == 2)
        #expect(rows.first?.selectedGroup == nil)
    }

    @Test("one snapshot supplies native indices, section boundaries and selection neighbors")
    func sharedLayoutBoundaries() throws {
        let source = UUID()
        let complete = filterRecord(source, season: 1, complete: true)
        let partial = filterRecord(source, season: 2, complete: false)
        let movie = filterRecord(source, season: 3, complete: true, rawName: "Finished Movie.mkv")
        let collapsedRows = TorrentListRowPresentation.rows(records: [movie, complete, partial], pendingRenameNames: [:], expandedGroupIDs: [])
        let groupID = try #require(collapsedRows.first { !$0.isTorrent }?.id)
        let collapsed = TorrentListLayout(rows: collapsedRows)
        #expect(collapsed.nativeRowIDs == [nil, groupID, nil, movie.id])
        #expect(collapsed.headerIndices == ["unfinished": 0, "finished": 2])
        #expect(collapsed.nextRowIDs.isEmpty)

        let expandedRows = TorrentListRowPresentation.rows(records: [movie, complete, partial], pendingRenameNames: [:], expandedGroupIDs: [groupID])
        let expanded = TorrentListLayout(rows: expandedRows)
        #expect(expanded.nativeRowIDs == [nil, groupID, complete.id, partial.id, nil, movie.id])
        #expect(expanded.headerIndices == ["unfinished": 0, "finished": 4])
        #expect(collapsed.sections.allSatisfy { !$0.allowsStickyHeader })
        #expect(expanded.sections.first { $0.id == "unfinished" }?.allowsStickyHeader == true)
        #expect(expanded.sections.first { $0.id == "finished" }?.allowsStickyHeader == false)
        let loading = try #require(expanded.sections.first { $0.id == "unfinished" })
        let standalone = try #require(collapsedRows.first { $0.isTorrent })
        let short = TorrentListSection(id: loading.id, title: loading.title, rows: [loading.rows[0], standalone])
        #expect(!short.allowsStickyHeader)
        let anotherMovie = filterRecord(source, season: 4, complete: false, rawName: "Another Movie.mkv")
        let anotherRow = TorrentListRowPresentation(id: anotherMovie.id, kind: .torrent(record: anotherMovie, displayName: nil))
        let long = TorrentListSection(id: loading.id, title: loading.title, rows: short.rows + [anotherRow])
        #expect(long.allowsStickyHeader)
        for lowercase in [false, true] {
            let entries = expanded.entries(lowercase: lowercase)
            #expect(entries.count == expanded.nativeRowIDs.count)
            for (id, index) in expanded.rowIndices { #expect(entries[index].id == id) }
            for (id, index) in expanded.headerIndices { #expect(entries[index].id == "section:" + id) }
        }
        #expect(expanded.showsSeparator(after: groupID, selection: nil))
        #expect(expanded.showsSeparator(after: complete.id, selection: nil))
        #expect(!expanded.showsSeparator(after: partial.id, selection: nil))
        #expect(!expanded.showsSeparator(after: movie.id, selection: nil))
        #expect(!expanded.showsSeparator(after: groupID, selection: complete.id))
        #expect(!expanded.showsSeparator(after: complete.id, selection: complete.id))
        #expect(expanded.showsSeparator(after: complete.id, selection: "unmounted"))
        #expect(expanded.movingFolderIDs == [complete.id, partial.id])
        let high = filterRecord(source, season: 10, complete: false, rawName: "High.mkv", priority: 1, added: 40)
        let old = filterRecord(source, season: 11, complete: false, rawName: "Old.mkv", priority: 0, added: 10)
        let new = filterRecord(source, season: 12, complete: false, rawName: "New.mkv", priority: 0, added: 20)
        let earlier = filterRecord(source, season: 13, complete: true, rawName: "Earlier.mkv", added: 30, done: 100)
        let latest = filterRecord(source, season: 14, complete: true, rawName: "Latest.mkv", added: 5, done: 200)
        let sortRows = TorrentListRowPresentation.rows(records: [new, earlier, old, latest, high, complete, partial], pendingRenameNames: [:], expandedGroupIDs: [groupID])
        let sorted = TorrentListLayout(rows: sortRows, sorting: TorrentListSorting(loading: .priority, completed: .lastDownloaded))
        #expect(sorted.sections.first { $0.id == "unfinished" }?.rows.map(\.id) == [high.id, old.id, new.id, groupID, complete.id, partial.id])
        #expect(sorted.sections.first { $0.id == "finished" }?.rows.map(\.id) == [latest.id, earlier.id])
        #expect(TorrentListLayout(rows: sortRows).sections.first { $0.id == "finished" }?.rows.map(\.id) == [earlier.id, latest.id])
    }

    @Test("draft rows share the native identity space without moving real rows")
    func draftRowsKeepLayoutAligned() throws {
        let source = UUID()
        let complete = filterRecord(source, season: 1, complete: true)
        let rows = TorrentListRowPresentation.rows(records: [complete], pendingRenameNames: [:], expandedGroupIDs: [])
        let draft = TorrentAddDraft(id: UUID(), magnet: "magnet:?xt=urn:btih:draft")
        let layout = TorrentListLayout(rows: rows, drafts: [draft])

        #expect(layout.sections.map(\.id) == ["unfinished", "finished"])
        #expect(layout.sections.first?.drafts.map(\.id) == [draft.id])
        #expect(layout.sections.first?.allowsStickyHeader == false)
        #expect(layout.rows.map(\.id) == [complete.id])
        #expect(layout.nativeRowIDs == [nil, "draft:\(draft.id.uuidString)", nil, complete.id])
        #expect(layout.headerIndices == ["unfinished": 0, "finished": 2])
        #expect(layout.rowIndices["draft:\(draft.id.uuidString)"] == 1)
        #expect(layout.rowIndices[complete.id] == 3)
        let entries = layout.entries(lowercase: false)
        #expect(entries.count == layout.nativeRowIDs.count)
        #expect(entries[1].selectionTag == "draft:\(draft.id.uuidString)")
        #expect(entries[3].selectionTag == complete.id)
        #expect(layout.showsSeparator(after: complete.id, selection: nil) == false)
    }

    @Test("draft separators and selection use the same native row neighbors")
    func draftNeighbors() throws {
        let first = TorrentAddDraft(id: UUID(), magnet: "magnet:?dn=First")
        let second = TorrentAddDraft(id: UUID(), magnet: "magnet:?dn=Second")
        let record = filterRecord(UUID(), season: 1, complete: false)
        let rows = TorrentListRowPresentation.rows(records: [record], pendingRenameNames: [:], expandedGroupIDs: [])
        let layout = TorrentListLayout(rows: rows, drafts: [first, second])
        #expect(layout.nextRowIDs[first.listID] == second.listID)
        #expect(layout.nextRowIDs[second.listID] == record.id)
        #expect(layout.showsSeparator(after: first.listID, selection: nil))
        #expect(!layout.showsSeparator(after: first.listID, selection: second.listID))
        #expect(layout.entries(lowercase: false)[1].selectionTag == first.listID)
    }

    @Test("server queue telemetry cannot reorder the visible library")
    func queueTelemetryKeepsOrder() throws {
        let source = UUID()
        func record(_ id: Int, queue: Int) -> TorrentRecord {
            TorrentRecord(TorrentSummary(id: id, hashString: "q-\(id)", name: id == 1 ? "Wolf" : "Click", status: 0,
                percentDone: 0.5, rateDownload: 0, rateUpload: 0, sizeWhenDone: 100,
                leftUntilDone: 50, eta: -1, uploadRatio: 0, peersConnected: nil, downloadDir: nil,
                queuePosition: queue), sourceID: source)
        }
        let first = record(1, queue: 8)
        let second = record(2, queue: 0)
        let rows = TorrentListRowPresentation.rows(records: [first, second], pendingRenameNames: [:], expandedGroupIDs: [])
        #expect(rows.map(\.id) == [first.id, second.id])
        let updated = record(1, queue: 20)
        #expect(!first.apply(updated.summary, displayName: nil))
        #expect(first.summary.queuePosition == 20)
    }

    @Test("unfinished section keeps completed siblings in their expanded group")
    func unfinishedSectionsKeepGroupsTogether() throws {
        let source = UUID()
        let complete = filterRecord(source, season: 1, complete: true)
        let partial = filterRecord(source, season: 2, complete: false)
        let finished = filterRecord(source, season: 3, complete: true, rawName: "Finished Movie.mkv")
        let records = [finished, complete, partial]
        let collapsed = TorrentListRowPresentation.rows(records: records, pendingRenameNames: [:], expandedGroupIDs: [])
        let groupID = try #require(collapsed.first { !$0.isTorrent }?.id)
        let rows = TorrentListRowPresentation.rows(records: records, pendingRenameNames: [:], expandedGroupIDs: [groupID])
        let sections = TorrentListSection.sections(for: rows)
        #expect(sections.map(\.id) == ["unfinished", "finished"])
        #expect(sections.map(\.title) == ["Loading", "Completed"])
        #expect(TorrentListSection.sections(for: rows, lowercase: true).map(\.title) == ["loading", "completed"])
        #expect(sections[0].rows.map(\.id) == [groupID, complete.id, partial.id])
        #expect(sections[1].rows.map(\.id) == [finished.id])
        #expect(Set(sections.flatMap { $0.rows.map(\.id) }).count == rows.count)
    }

    @Test("paused zero percent torrents have their own Queue section")
    func pausedZeroPercentQueueSection() throws {
        let source = UUID()
        let pausedAtZero = TorrentRecord(TorrentSummary(
            id: 1, hashString: "queued", name: "Queued", status: TransmissionTorrentStatus.stopped.rawValue,
            percentDone: 0, rateDownload: 0, rateUpload: 0, sizeWhenDone: 100,
            leftUntilDone: 100, eta: -1, uploadRatio: 0, peersConnected: nil, downloadDir: nil
        ), sourceID: source)
        let pausedPartway = TorrentRecord(TorrentSummary(
            id: 2, hashString: "paused-partway", name: "Paused partway", status: TransmissionTorrentStatus.stopped.rawValue,
            percentDone: 0.25, rateDownload: 0, rateUpload: 0, sizeWhenDone: 100,
            leftUntilDone: 75, eta: -1, uploadRatio: 0, peersConnected: nil, downloadDir: nil
        ), sourceID: source)
        let downloadingAtZero = TorrentRecord(TorrentSummary(
            id: 3, hashString: "downloading-zero", name: "Downloading", status: TransmissionTorrentStatus.downloading.rawValue,
            percentDone: 0, rateDownload: 10, rateUpload: 0, sizeWhenDone: 100,
            leftUntilDone: 100, eta: 10, uploadRatio: 0, peersConnected: nil, downloadDir: nil
        ), sourceID: source)
        let rows = TorrentListRowPresentation.rows(records: [pausedAtZero, pausedPartway, downloadingAtZero], pendingRenameNames: [:], expandedGroupIDs: [])
        let sections = TorrentListSection.sections(for: rows)

        #expect(sections.map(\.id) == ["queued", "unfinished"])
        #expect(sections.map(\.title) == ["Queue", "Loading"])
        #expect(sections.first?.rows.map(\.id) == [pausedAtZero.id])
        #expect(sections.last?.rows.map(\.id) == [pausedPartway.id, downloadingAtZero.id])
        #expect(TorrentListSection.sections(for: rows, lowercase: true).first?.title == "queue")
    }

    @Test("a grouped series stays in one section when expanded")
    func queueSectionKeepsMixedGroupsTogether() throws {
        let source = UUID()
        let queued = TorrentRecord(TorrentSummary(
            id: 1, hashString: "fargo-1", name: "Fargo 1", status: TransmissionTorrentStatus.stopped.rawValue,
            percentDone: 0, rateDownload: 0, rateUpload: 0, sizeWhenDone: 100,
            leftUntilDone: 100, eta: -1, uploadRatio: 0, peersConnected: nil, downloadDir: nil
        ), sourceID: source)
        let active = TorrentRecord(TorrentSummary(
            id: 2, hashString: "fargo-2", name: "Fargo 2", status: TransmissionTorrentStatus.downloading.rawValue,
            percentDone: 0.25, rateDownload: 10, rateUpload: 0, sizeWhenDone: 100,
            leftUntilDone: 75, eta: 10, uploadRatio: 0, peersConnected: nil, downloadDir: nil
        ), sourceID: source)
        let records = [queued, active]
        let collapsed = TorrentListRowPresentation.rows(records: records, pendingRenameNames: [:], expandedGroupIDs: [])
        let groupID = try #require(collapsed.first?.groupMemberIDs != nil ? collapsed.first?.id : nil)
        #expect(TorrentListSection.sections(for: collapsed).map(\.id) == ["unfinished"])

        let expanded = TorrentListRowPresentation.rows(records: records, pendingRenameNames: [:], expandedGroupIDs: [groupID])
        let sections = TorrentListSection.sections(for: expanded)
        #expect(sections.map(\.id) == ["unfinished"])
        #expect(sections.first?.rows.map(\.id) == expanded.map(\.id))

        let complete = TorrentRecord(TorrentSummary(
            id: 3, hashString: "fargo-3", name: "Fargo 3", status: TransmissionTorrentStatus.stopped.rawValue,
            percentDone: 1, rateDownload: 0, rateUpload: 0, sizeWhenDone: 100,
            leftUntilDone: 0, eta: -1, uploadRatio: 0, peersConnected: nil, downloadDir: nil
        ), sourceID: source)
        let withCompletedSibling = [queued, complete]
        let completedSiblingRows = TorrentListRowPresentation.rows(records: withCompletedSibling, pendingRenameNames: [:], expandedGroupIDs: [])
        let completedSiblingGroupID = try #require(completedSiblingRows.first?.groupMemberIDs != nil ? completedSiblingRows.first?.id : nil)
        #expect(TorrentListSection.sections(for: completedSiblingRows).map(\.id) == ["unfinished"])
        let expandedCompletedSiblingRows = TorrentListRowPresentation.rows(
            records: withCompletedSibling, pendingRenameNames: [:], expandedGroupIDs: [completedSiblingGroupID])
        #expect(TorrentListSection.sections(for: expandedCompletedSiblingRows).map(\.id) == ["unfinished"])
        #expect(TorrentListSection.sections(for: expandedCompletedSiblingRows).first?.rows.map(\.id) == expandedCompletedSiblingRows.map(\.id))
    }

    @Test("live queue membership changes invalidate list structure without identity changes")
    func liveQueueMembershipInvalidatesStructure() {
        let source = UUID()
        func summary(status: Int, progress: Double) -> TorrentSummary {
            TorrentSummary(id: 1, hashString: "live-queue", name: "Live queue", status: status,
                percentDone: progress, rateDownload: 0, rateUpload: 0, sizeWhenDone: 100,
                leftUntilDone: progress == 1 ? 0 : 100, eta: -1, uploadRatio: 0,
                peersConnected: nil, downloadDir: nil)
        }
        let record = TorrentRecord(summary(status: TransmissionTorrentStatus.stopped.rawValue, progress: 0), sourceID: source)
        func input() -> TorrentListStructureInput {
            return TorrentListStructureInput(
                revision: 1, recordIDs: [record.id], pendingRenameNames: [:],
                unfinishedIDs: record.isUnfinished ? [record.id] : [],
                queuedIDs: TorrentListSection.queueCandidateIDs(in: [record])
            )
        }

        let pausedAtZero = input()
        #expect(pausedAtZero.queuedIDs == [record.id])
        _ = record.apply(summary(status: TransmissionTorrentStatus.downloading.rawValue, progress: 0), displayName: nil)
        let runningAtZero = input()
        #expect(runningAtZero.recordIDs == pausedAtZero.recordIDs)
        #expect(runningAtZero.unfinishedIDs == pausedAtZero.unfinishedIDs)
        #expect(runningAtZero.queuedIDs.isEmpty)
        #expect(runningAtZero != pausedAtZero)

        _ = record.apply(summary(status: TransmissionTorrentStatus.stopped.rawValue, progress: 0.25), displayName: nil)
        let pausedPartway = input()
        #expect(pausedPartway.recordIDs == pausedAtZero.recordIDs)
        #expect(pausedPartway.unfinishedIDs == pausedAtZero.unfinishedIDs)
        #expect(pausedPartway.queuedIDs.isEmpty)
        #expect(pausedPartway != pausedAtZero)
        #expect(pausedPartway == runningAtZero)
    }

    @Test("completion keeps torrent identities in one list and removes the loading title")
    func completionPreservesFlatIdentity() throws {
        let source = UUID()
        let loading = filterRecord(source, season: 1, complete: false, rawName: "Loading Movie.mkv")
        let completed = filterRecord(source, season: 2, complete: true, rawName: "Completed Movie.mkv")
        func entries() -> [TorrentListEntry] {
            TorrentListEntry.entries(for: TorrentListRowPresentation.rows(records: [loading, completed], pendingRenameNames: [:], expandedGroupIDs: []), lowercase: false)
        }
        let before = entries().map(\.id)
        let done = filterRecord(source, season: 1, complete: true, rawName: "Loading Movie.mkv")
        _ = loading.apply(done.summary, displayName: nil)
        let after = entries().map(\.id)
        #expect(before.contains("section:unfinished"))
        #expect(!after.contains("section:unfinished"))
        #expect(after == ["section:finished", loading.id, completed.id])
        #expect(Set(before.filter { !$0.hasPrefix("section:") }) == Set(after.filter { !$0.hasPrefix("section:") }))
    }

    @Test("group completion follows member completion even with rounded engine progress")
    func groupCompletionAndStorageErrors() {
        func torrent(_ id: Int, progress: Double, error: Int? = nil) -> TorrentSummary {
            TorrentSummary(id: id, hashString: "member-\(id)", name: "Season \(id)", status: 0,
                percentDone: progress, rateDownload: 0, rateUpload: 0, sizeWhenDone: 100,
                leftUntilDone: 1, eta: -1, uploadRatio: 0, peersConnected: nil, downloadDir: "/downloads",
                error: error, errorString: error == 3 ? "No data found!" : nil)
        }
        let finished = TorrentNameSequenceGroup(id: "group", displayName: "Show", torrents: [torrent(1, progress: 1), torrent(2, progress: 1)])
        #expect(finished.summary.isCompleted)
        let mixed = TorrentNameSequenceGroup(id: "group", displayName: "Show", torrents: [torrent(1, progress: 1), torrent(2, progress: 0.99)])
        #expect(!mixed.summary.isCompleted)
        let unavailable = TorrentNameSequenceGroup(id: "group", displayName: "Show", torrents: [torrent(1, progress: 1), torrent(2, progress: 1, error: 3)])
        #expect(!unavailable.summary.hasStorageError)
        #expect(unavailable.summary.errorString == nil)
        #expect(unavailable.locationErrors.isEmpty)
        let missing = TorrentNameSequenceGroup(id: "group", displayName: "Show", torrents: [torrent(1, progress: 1, error: 3), torrent(2, progress: 1, error: 3)])
        #expect(missing.summary.hasStorageError)
        #expect(missing.summary.errorString == "No data found!")
        #expect(missing.locationErrors.count == 2)
    }

    @Test("unfinished live seasons override missing completed seasons and seeding siblings")
    func groupTransferStatePriority() {
        func season(_ id: Int, progress: Double, status: Int = 0, error: Int? = nil) -> TorrentSummary {
            TorrentSummary(id: id, hashString: "season-\(id)", name: "Fargo \(id)", status: status,
                percentDone: progress, rateDownload: 0, rateUpload: 0, sizeWhenDone: 100,
                leftUntilDone: progress == 1 ? 0 : 100, eta: -1, uploadRatio: 0,
                peersConnected: nil, downloadDir: "/downloads", error: error)
        }
        let dead = [season(1, progress: 1, error: 3), season(2, progress: 1, error: 3)]
        let paused = season(3, progress: 0)
        let downloading = season(4, progress: 0.2, status: 4)
        let seeding = season(5, progress: 1, status: 6)
        let pausedGroup = TorrentNameSequenceGroup(id: "group", displayName: "Fargo", torrents: dead + [paused, seeding])
        #expect(!pausedGroup.summary.hasStorageError)
        #expect(pausedGroup.summary.isUnfinished)
        #expect(!pausedGroup.summary.canStopTransfer)
        #expect(pausedGroup.transferTorrents.map(\.id) == [3])
        let active = TorrentNameSequenceGroup(id: "group", displayName: "Fargo", torrents: dead + [paused, downloading])
        #expect(!active.summary.hasStorageError)
        #expect(active.summary.canStopTransfer)
        #expect(active.summary.isDownloading)
        let missingOnly = TorrentNameSequenceGroup(id: "group", displayName: "Fargo", torrents: dead)
        #expect(missingOnly.summary.hasStorageError)
        #expect(missingOnly.summary.isCompleted)
    }

    @Test("same torrents on two sources form independent groups")
    func groupsKeepTheirSource() throws {
        let first = UUID()
        let second = UUID()
        let records = [first, second].flatMap { sourceID in
            [record(sourceID, season: 1), record(sourceID, season: 2)]
        }
        let defaultRows = TorrentListRowPresentation.rows(records: records, pendingRenameNames: [:], expandedGroupIDs: [])
        let groups = defaultRows.filter { !$0.isTorrent }
        #expect(groups.count == 2)
        #expect(defaultRows.count == 2)
        #expect(groups.allSatisfy { $0.groupIsExpanded == false })
        let rows = TorrentListRowPresentation.rows(
            records: records, pendingRenameNames: [:], expandedGroupIDs: Set(groups.map(\.id))
        )
        #expect(Set(rows.map(\.id)).count == rows.count)
        for group in groups {
            let members = try #require(group.groupMemberIDs)
            #expect(members.count == 2)
            #expect(members.allSatisfy { id in records.first { $0.id == id }?.sourceID == group.sourceID })
            #expect(group.selectedGroup?.torrents.count == 2)
        }

        let collapsed = TorrentListRowPresentation.rows(
            records: records, pendingRenameNames: [:], expandedGroupIDs: [groups[1].id]
        )
        #expect(collapsed.filter { $0.isTorrent && $0.sourceID == first }.isEmpty)
        #expect(collapsed.filter { $0.isTorrent && $0.sourceID == second }.count == 2)
    }

    @Test("a pending rename changes only the record on its source")
    func renameKeepsItsSource() throws {
        let first = record(UUID(), season: 1)
        let second = record(UUID(), season: 1)
        let rows = TorrentListRowPresentation.rows(
            records: [first, second], pendingRenameNames: [first.id: "Renamed"], expandedGroupIDs: []
        )
        guard case let .torrent(_, firstName) = try #require(rows.first { $0.id == first.id }).kind,
              case let .torrent(_, secondName) = try #require(rows.first { $0.id == second.id }).kind else {
            Issue.record("Expected individual torrent rows")
            return
        }
        #expect(firstName == "Renamed")
        #expect(secondName == nil)
    }

    @Test("season folders keep a series group title and short child names")
    func seasonFolderNamesInLibrary() throws {
        let sourceID = UUID()
        let seasons = [4, 5].map { season in
            TorrentRecord(TorrentSummary(
                id: season, hashString: "fargo-\(season)", name: "Season \(season)",
                status: TransmissionTorrentStatus.stopped.rawValue, percentDone: 0,
                rateDownload: 0, rateUpload: 0, sizeWhenDone: 100, leftUntilDone: 100,
                eta: -1, uploadRatio: 0, peersConnected: nil, downloadDir: "/Volumes/and/Fargo"
            ), sourceID: sourceID)
        }
        let loneRows = TorrentListRowPresentation.rows(records: [seasons[0]], pendingRenameNames: [:], expandedGroupIDs: [])
        guard case let .torrent(_, loneName) = try #require(loneRows.first).kind else {
            Issue.record("Expected a lone season torrent")
            return
        }
        #expect(loneName == "Fargo 4")
        let collapsed = TorrentListRowPresentation.rows(records: seasons, pendingRenameNames: [:], expandedGroupIDs: [])
        let group = try #require(collapsed.first)
        #expect(collapsed.count == 1)
        #expect(group.selectedGroup?.displayName == "Fargo")
        let expanded = TorrentListRowPresentation.rows(records: seasons, pendingRenameNames: [:], expandedGroupIDs: [group.id])
        let names = expanded.compactMap { row -> String? in
            guard case let .torrent(_, name) = row.kind else { return nil }
            return name
        }
        #expect(names == ["Season 4", "Season 5"])
    }

    @Test("seasons sharing one flat root retain grouping with short child names")
    func flatSeasonFolderNames() throws {
        let sourceID = UUID()
        let seasons = [4, 5].map { season in
            TorrentRecord(TorrentSummary(
                id: season, hashString: "fargo-\(season)", name: "Fargo",
                status: TransmissionTorrentStatus.stopped.rawValue, percentDone: 0,
                rateDownload: 0, rateUpload: 0, sizeWhenDone: 100, leftUntilDone: 100,
                eta: -1, uploadRatio: 0, peersConnected: nil, downloadDir: "/Volumes/and"
            ), sourceID: sourceID, displayName: "Fargo \(season)")
        }
        let collapsed = TorrentListRowPresentation.rows(records: seasons, pendingRenameNames: [:], expandedGroupIDs: [])
        let group = try #require(collapsed.first)
        #expect(collapsed.count == 1)
        #expect(group.selectedGroup?.displayName == "Fargo")
        let expanded = TorrentListRowPresentation.rows(records: seasons, pendingRenameNames: [:], expandedGroupIDs: [group.id])
        let names = expanded.compactMap { row -> String? in
            guard case let .torrent(_, name) = row.kind else { return nil }
            return name
        }
        #expect(names == ["Season 4", "Season 5"])
        #expect(seasons.allSatisfy { $0.summary.name == "Fargo" && $0.summary.downloadDir == "/Volumes/and" })
    }

    @Test("unfinished filter keeps the complete group, including finished siblings")
    func unfinishedFilterKeepsGroups() throws {
        let source = UUID()
        let complete = filterRecord(source, season: 3, complete: true)
        let stopped = filterRecord(source, season: 4, complete: false)
        let filtered = TorrentLibraryFilter.records([complete, stopped], group: .downloading)
        #expect(filtered.map(\.id) == [complete.id, stopped.id])
        let rows = TorrentListRowPresentation.rows(records: filtered, pendingRenameNames: [:], expandedGroupIDs: [])
        let group = try #require(rows.first)
        #expect(rows.count == 1)
        #expect(group.selectedGroup?.displayName == "Fargo")
        #expect(group.selectedGroup?.torrents.count == 2)
        #expect(TorrentLibraryFilter.records([complete, stopped], group: .completed).isEmpty)
    }

    @Test("finished series disappear without affecting another source's unfinished series")
    func filterKeepsSourceBoundaries() {
        let first = UUID()
        let second = UUID()
        let done = [3, 4].map { filterRecord(first, season: $0, complete: true) }
        let unfinished = [filterRecord(second, season: 3, complete: true), filterRecord(second, season: 4, complete: false)]
        let all = done + unfinished
        #expect(TorrentLibraryFilter.records(all, group: .downloading).map(\.id) == unfinished.map(\.id))
        #expect(TorrentLibraryFilter.records(all, group: .completed).map(\.id) == done.map(\.id))
        #expect(TorrentLibraryFilter.records(all, group: .all).map(\.id) == all.map(\.id))
    }

    @Test("filter preserves aliases and excludes downloads already finished in full")
    func filterUsesAliasesAndActiveState() throws {
        let source = UUID()
        let first = filterRecord(source, season: 4, complete: true, rawName: "Fargo", displayName: "Fargo 4")
        let second = filterRecord(source, season: 5, complete: false, rawName: "Fargo", displayName: "Fargo 5")
        #expect(TorrentLibraryFilter.records([first, second], group: .downloading).count == 2)
        let active = filterRecord(source, season: 1, complete: true, downloading: true)
        #expect(TorrentLibraryFilter.records([active], group: .downloading).isEmpty)
        let lone = filterRecord(source, season: 2, complete: false, rawName: "Movie.mkv")
        #expect(TorrentLibraryFilter.records([lone], group: .downloading).count == 1)
    }

    private func filterRecord(_ source: UUID, season: Int, complete: Bool, downloading: Bool = false,
                              rawName: String? = nil, displayName: String? = nil, priority: Int? = nil, added: Int? = nil, done: Int? = nil) -> TorrentRecord {
        TorrentRecord(TorrentSummary(id: season, hashString: "fargo-\(season)", name: rawName ?? "Fargo \(season)",
            status: downloading ? TransmissionTorrentStatus.downloading.rawValue : TransmissionTorrentStatus.stopped.rawValue,
            percentDone: complete ? 1 : 0.5, rateDownload: 0, rateUpload: 0,
            sizeWhenDone: 100, leftUntilDone: complete ? 0 : 50, eta: -1, uploadRatio: 0,
            peersConnected: nil, downloadDir: "/downloads", bandwidthPriority: priority, addedDate: added, doneDate: done), sourceID: source, displayName: displayName)
    }

    private func record(_ sourceID: UUID, season: Int) -> TorrentRecord {
        TorrentRecord(TorrentSummary(
            id: season, hashString: "season-\(season)", name: "Example Season \(season)",
            status: TransmissionTorrentStatus.stopped.rawValue, percentDone: 0.5,
            rateDownload: 0, rateUpload: 0, sizeWhenDone: 100, leftUntilDone: 50,
            eta: -1, uploadRatio: 0, peersConnected: nil, downloadDir: nil
        ), sourceID: sourceID)
    }
}
