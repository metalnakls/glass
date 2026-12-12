import Foundation
import GlassRemoteCore
import GlassRemoteServices

/// Finder presentation for completed MKVs. Uses the same authorized SMB mapping
/// as previews; no payload renames, folder crawls, or mount/login prompts.
@MainActor
final class TorrentFinderMetadata {
    private let queue = DispatchQueue(label: "Glass.finder-metadata", qos: .utility)
    private var attempts: [String: Date] = [:]

    func run(model: RemoteAppModel) async {
        while model.isApplicationActive && !Task.isCancelled {
            for source in model.sources {
                let local = source.id == model.localSourceID
                let link = local ? nil : TorrentThumbnailService.shared.link(for: source.id)
                guard local || link != nil else { continue }
                let now = Date.now
                // Compute each identity once and sort only work that is actually due.
                let due = source.records.compactMap { record -> (summary: TorrentSummary, key: String, last: Date)? in
                    let summary = record.summary
                    guard !record.isAdding, summary.percentDone > 0, summary.downloadDir != nil else { return nil }
                    let key = key(summary, sourceID: source.id, link: link)
                    let last = attempts[key] ?? .distantPast
                    guard now.timeIntervalSince(last) >= (summary.isCompleted ? 300 : 30) else { return nil }
                    return (summary, key, last)
                }.sorted { $0.last < $1.last }
                for (summary, key, _) in due.prefix(32) {
                    guard !Task.isCancelled, model.isApplicationActive else { return }
                    guard let directory = summary.downloadDir else { continue }
                    let files = try? await model.fetchFilesOnly(hashString: summary.hashString, sourceID: source.id)
                    guard !Task.isCancelled else { return }
                    attempts[key] = .now
                    guard let files else { continue }
                    await apply(files: files, directory: directory, link: link)
                }
            }
            // Bound history; old entries can safely be checked again.
            if attempts.count > 4096 { attempts = attempts.filter { Date.now.timeIntervalSince($0.value) < 300 } }
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
        }
    }

    private func key(_ summary: TorrentSummary, sourceID: UUID, link: TorrentThumbnailFolderLink?) -> String {
        "\(sourceID)|\(summary.hashString)|\(summary.downloadDir ?? "")|\(summary.name)|\(summary.isCompleted)|\(link?.localPath ?? "")|\(link?.remoteRoot ?? "")"
    }

    private func apply(files: [TorrentFile], directory: String, link: TorrentThumbnailFolderLink?) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                defer { continuation.resume() }
                var scope: URL?
                defer { scope?.stopAccessingSecurityScopedResource() }
                let root: URL
                if let link {
                    var stale = false
                    guard let resolved = try? URL(resolvingBookmarkData: link.bookmark,
                        options: [.withSecurityScope, .withoutUI, .withoutMounting],
                        relativeTo: nil, bookmarkDataIsStale: &stale),
                        !stale, resolved.startAccessingSecurityScopedResource() else { return }
                    root = resolved
                    scope = resolved
                } else {
                    root = URL(fileURLWithPath: directory, isDirectory: true)
                }
                for file in files where Self.shouldHideExtension(file) {
                    guard let url = TorrentThumbnailFolderLink.fileURL(remoteRoot: link?.remoteRoot ?? directory,
                        localRoot: root, directory: directory, filePath: file.name) else { continue }
                    // A failed/offline SMB write is retried on a later pass.
                    try? Self.hideExtension(at: url, expectedSize: file.length)
                }
            }
        }
    }

    nonisolated static func shouldHideExtension(_ file: TorrentFile) -> Bool {
        file.length > 0 && file.bytesCompleted >= file.length &&
            URL(fileURLWithPath: file.name).pathExtension.lowercased() == "mkv" &&
            TorrentThumbnailInput.isSafeRelativePath(file.name)
    }

    nonisolated static func hideExtension(at url: URL, expectedSize: UInt64) throws {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .hasHiddenExtensionKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size >= 0, UInt64(size) == expectedSize,
              values.hasHiddenExtension != true else { return }
        var changes = URLResourceValues()
        changes.hasHiddenExtension = true
        var target = url
        try target.setResourceValues(changes)
    }
}
