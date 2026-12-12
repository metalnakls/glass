import AppKit
import Foundation
import OSLog
import GlassRemoteCore
import ServiceManagement

/// Coordinate the independent Downloads helper and its installation mode.
@MainActor
public enum GlassBackgroundService {
    public static let isAvailable = true
    private static var service: SMAppService { .loginItem(identifier: "tsmc.glass.worker") }
    private static var version: String? { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String }
    private static var previousService: SMAppService { .agent(plistName: "tsmc.glass.background.plist") }
    public static var isEnabled: Bool {
        if UserDefaults.standard.bool(forKey: "GlassBackground.launchAgentInstalled") {
            return UserDefaults.standard.bool(forKey: "GlassBackground.enabled")
        }
        return service.status == .enabled
    }
    public static var requiresApproval: Bool { isAvailable && service.status == .requiresApproval }

    public static func setEnabled(_ enabled: Bool) throws {
        if UserDefaults.standard.bool(forKey: "GlassBackground.launchAgentInstalled") {
            // A notification alone cannot reach an unloaded LaunchAgent.
            if enabled { try recoverMissingDownloadsWorker() }
            DistributedNotificationCenter.default().postNotificationName(
                .init("tsmc.glass.worker.enabled"), object: enabled ? "true" : "false", deliverImmediately: true)
            UserDefaults.standard.set(enabled, forKey: "GlassBackground.enabled")
            return
        }
        if enabled, service.status != .enabled { try service.register() }
        else if !enabled, service.status != .notRegistered { try service.unregister() }
        UserDefaults.standard.set(enabled, forKey: "GlassBackground.enabled")
        if enabled { UserDefaults.standard.set(version, forKey: "GlassBackground.workerVersion") }
        if requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    /// Reconcile the installer-managed worker before the first window opens.
    public static func recoverDownloadsWorkerOnLaunch() throws {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: "GlassBackground.launchAgentInstalled"),
              defaults.bool(forKey: "GlassBackground.enabled") else { return }
        try recoverMissingDownloadsWorker()
    }

    private static func recoverMissingDownloadsWorker() throws {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let label = bundleID + ".downloads"

        let domain = "gui/\(getuid())"
        // A loaded KeepAlive job can be between processes. Only launchd's
        // service-not-found result authorizes a new registration.
        guard try launchctl(["print", domain + "/" + label]).status == 113 else { return }
        let overrides = try launchctl(["print-disabled", domain])
        guard overrides.status == 0 else { return }
        for line in overrides.output.split(separator: "\n") {
            let fields = line.components(separatedBy: "=>").map { $0.trimmingCharacters(in: .whitespaces) }
            if fields.count == 2, fields[0] == "\"\(label)\"", ["disabled", "true"].contains(fields[1]) { return }
        }

        let name = label + ".plist"
        // Foundation resolves the current user's home to the app container.
        guard let directory = getpwuid(getuid())?.pointee.pw_dir else { return }
        let legacyPlist = URL(fileURLWithPath: String(cString: directory))
            .appendingPathComponent("Library/LaunchAgents").appendingPathComponent(name)
        let agent = SMAppService.agent(plistName: name)
        guard SMAppService.statusForLegacyPlist(at: legacyPlist) != .requiresApproval,
              agent.status != .requiresApproval else { return }
        try agent.register()
    }

    private static func launchctl(_ arguments: [String]) throws -> (status: Int32, output: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        try task.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return (task.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    public static func removeLaunchAgent() throws {
        UserDefaults.standard.set(false, forKey: "GlassBackground.enabled")
        try retireRecoveredAgent()
    }

    private static func retireRecoveredAgent() throws {
        guard let identifier = Bundle.main.bundleIdentifier else { return }
        let agent = SMAppService.agent(plistName: identifier + ".downloads.plist")
        if agent.status == .enabled { try agent.unregister() }
    }

    public static func useLaunchAgent() throws {
        try retireRecoveredAgent()
        if service.status != .notRegistered && service.status != .notFound { try service.unregister() }
        if previousService.status != .notRegistered && previousService.status != .notFound { try previousService.unregister() }
        UserDefaults.standard.set(true, forKey: "GlassBackground.launchAgentInstalled")
        UserDefaults.standard.set(true, forKey: "GlassBackground.enabled")
    }

    public static func offerIfNeeded() {
        if UserDefaults.standard.bool(forKey: "GlassBackground.launchAgentInstalled") { return }
        #if !DEBUG
        // Unsigned distribution uses the user-installed LaunchAgent. SMAppService
        // accepts registration but launchd rejects its ad-hoc executable.
        return
        #endif
        // Retire the legacy launchd job explicitly. Reusing its label also
        // reuses the saved signing requirement for the old UI executable.
        let migrateEnabledJob = previousService.status == .enabled
        if previousService.status != .notRegistered && previousService.status != .notFound {
            do { try previousService.unregister() }
            catch {
                Logger(subsystem: "tsmc.glass", category: "background").error("Retire old worker: \(error.localizedDescription)")
                return
            }
        }
        let installedUpdate = isEnabled && UserDefaults.standard.string(forKey: "GlassBackground.workerVersion") != version
        if migrateEnabledJob || installedUpdate || (service.status == .notRegistered && UserDefaults.standard.bool(forKey: "GlassBackground.enabled")) {
            do {
                if installedUpdate { try service.unregister() }
                try setEnabled(true)
            } catch {
                Logger(subsystem: "tsmc.glass", category: "background")
                    .error("Background access setup failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        guard !UserDefaults.standard.bool(forKey: "GlassBackground.offered") else { return }
        UserDefaults.standard.set(true, forKey: "GlassBackground.offered")
        let alert = NSAlert()
        alert.messageText = glassText("Allow background work?")
        alert.informativeText = glassText("Glass can Smart Rename torrent files in Downloads even while the app is closed. You can disable this in Tune or Login Items.")
        alert.addButton(withTitle: glassText("Allow"))
        alert.addButton(withTitle: glassText("Not now"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try setEnabled(true)
        } catch {
            let failure = NSAlert(error: error)
            failure.runModal()
        }
    }

    public static func run() async {
        guard isAvailable else { return }
        await GlassBackgroundWorker.shared.run()
    }
}


private actor GlassBackgroundWorker {
    static let shared = GlassBackgroundWorker()
    private var fingerprints: [String: Date] = [:]
    private var directorySource: DispatchSourceFileSystemObject?
    private var scanning = false
    private var scanTask: Task<Void, Never>?
    private let logger = Logger(subsystem: "tsmc.glass", category: "background")
    // The bounded self-test also ships in releases; arbitrary watch-directory overrides remain debug-only.
    private let diagnosticDirectory: URL? = {
        let arguments = CommandLine.arguments
        if arguments.contains("--background-worker-self-test") {
            return FileManager.default.temporaryDirectory.appendingPathComponent("GlassWorkerCheck-" + UUID().uuidString, isDirectory: true)
        }
        #if DEBUG
        if let index = arguments.firstIndex(of: "--background-worker-directory"), arguments.indices.contains(index + 1) {
            return URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
        }
        #endif
        return nil
    }()
    private var downloads: URL? { diagnosticDirectory ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first }

    func run() async {
        if CommandLine.arguments.contains("--background-worker-self-test"), let diagnosticDirectory {
            do {
                let contents = diagnosticDirectory.appendingPathExtension("contents")
                try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
                try FileManager.default.createSymbolicLink(at: diagnosticDirectory, withDestinationURL: contents)
                defer {
                    try? FileManager.default.removeItem(at: diagnosticDirectory)
                    try? FileManager.default.removeItem(at: contents)
                }
                let name = "The.People.vs.Larry.Flynt.1996.1080p.BluRay.mkv"
                var data = Data("d4:infod6:lengthi100e4:name\(name.utf8.count):\(name)12:piece lengthi16384e6:pieces20:".utf8)
                data.append(Data(repeating: 48, count: 20))
                data.append(Data("ee".utf8))
                let original = diagnosticDirectory.appendingPathComponent("Original long name.torrent")
                try data.write(to: original)
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -5)], ofItemAtPath: original.path)
                await scanDownloads()
                let names = try FileManager.default.contentsOfDirectory(atPath: diagnosticDirectory.path)
                guard names == ["The People vs Larry Flynt.torrent"] else {
                    print("Worker rename failed: \(names)")
                    exit(1)
                }
                let renamed = diagnosticDirectory.appendingPathComponent(names[0])
                var finderInfo = [UInt8](repeating: 0, count: 32)
                let length = getxattr(renamed.path, "com.apple.FinderInfo", &finderInfo, finderInfo.count, 0, XATTR_NOFOLLOW)
                let hasCustomIcon = length >= 10 && finderInfo[8] & 0x04 != 0
                guard try Data(contentsOf: renamed) == data, !hasCustomIcon else {
                    print("Worker changed file contents or installed a custom icon")
                    exit(1)
                }
                let policy = await MainActor.run { NSRunningApplication.current.activationPolicy }
                guard policy == .prohibited else {
                    print("Worker became a foreground-capable process after renaming: \(policy.rawValue)")
                    exit(1)
                }
                print("Worker rename, native document icon, byte preservation, and prohibited activation passed: \(names[0])")
                exit(0)
            } catch { print("Worker check failed: \(error.localizedDescription)"); exit(1) }
        }
        let launchedVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        while !Task.isCancelled {
            // The installer points launchd at the stable app path. After an
            // update, let KeepAlive start the new executable rather than leaving
            // the old worker resident until the next login.
            if ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == "tsmc.glass.downloads",
               let data = try? Data(contentsOf: Bundle.main.bundleURL.appendingPathComponent("Contents/Info.plist")),
               let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
               let installedVersion = info["CFBundleVersion"] as? String,
               installedVersion != launchedVersion { exit(0) }
            if directorySource == nil { watchDownloads() }
            await scanDownloads()
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
        }
    }

    private func watchDownloads() {
        guard let downloads else { return }
        let descriptor = open(downloads.path, O_EVTONLY)
        guard descriptor >= 0 else {
            logger.error("Downloads watcher could not open directory: errno \(errno)")
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete], queue: .global(qos: .utility))
        source.setEventHandler { @Sendable [weak self] in
            Task { await self?.scheduleScan() }
        }
        source.setCancelHandler { @Sendable in close(descriptor) }
        directorySource = source
        source.resume()
    }

    private func scheduleScan() {
        scanTask?.cancel()
        scanTask = Task {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            scanTask = nil
            await scanDownloads()
        }
    }

    private func scanDownloads() async {
        guard UserDefaults.standard.object(forKey: "GlassWorker.enabled") as? Bool != false,
              let downloads = downloads?.resolvingSymlinksInPath() else { return }
        guard !scanning else { scheduleScan(); return }
        scanning = true
        defer { scanning = false }
        let entries: [URL]
        do {
            // This is a flat scan. The sandbox's standard Downloads URL is a
            // symlink, which a recursive DirectoryEnumerator refuses to follow.
            entries = try FileManager.default.contentsOfDirectory(at: downloads,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles])
        } catch {
            logger.error("Downloads listing failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        var present = Set<String>()
        var candidates = 0
        var readable = 0
        var processed = 0
        for url in entries {
            guard !Task.isCancelled else { return }
            guard url.pathExtension.lowercased() == "torrent" else { continue }
            present.insert(url.path)
            candidates += 1
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true, let count = values.fileSize, count > 0, count <= 8 * 1_024 * 1_024,
                  let modified = values.contentModificationDate, fingerprints[url.path] != modified else { continue }
            // Ignore files still being written; their next directory event schedules another pass.
            guard modified.timeIntervalSinceNow < -1 else { scheduleScan(); continue }
            let data: Data
            do {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                data = try handle.read(upToCount: 8 * 1_024 * 1_024 + 1) ?? Data()
            } catch {
                logger.error("Torrent read failed: \(error.localizedDescription, privacy: .public)")
                continue
            }
            readable += 1
            guard data.count <= 8 * 1_024 * 1_024,
                  !TorrentMetainfoIdentity.hashes(in: data).isEmpty else {
                logger.notice("Skipping invalid torrent metainfo")
                continue
            }
            let preview = TorrentFilePreview(data: data, fallbackURL: url)
            guard !Task.isCancelled else { return }
            let plan = TorrentNameCleaner.plan(rootName: preview.name, files: preview.files,
                selectedFileIndices: Set(preview.files.indices))
            let title = plan?.season.map { "\($0.title) \($0.season)" } ?? plan?.rootName ?? preview.name
            let displayTitle = TorrentExtensionPolicy.name(title, hiding: TorrentExtensionPolicy.hiddenExtension(paths: [title]))
            let safeTitle = String(displayTitle.replacingOccurrences(of: "/", with: "-")
                .replacingOccurrences(of: ":", with: "-").prefix(180))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !safeTitle.isEmpty, !safeTitle.hasPrefix(".") else { continue }
            var target = downloads.appendingPathComponent(safeTitle).appendingPathExtension("torrent")
            var copy = 1
            while target != url && FileManager.default.fileExists(atPath: target.path) {
                copy += 1
                target = downloads.appendingPathComponent("\(safeTitle) (\(copy))").appendingPathExtension("torrent")
            }
            do {
                if target != url {
                    try DownloadsTorrentRename.move(url, to: target)
                }
                var values = URLResourceValues()
                values.hasHiddenExtension = true
                var mutableTarget = target
                try mutableTarget.setResourceValues(values)
                fingerprints[target.path] = modified
                present.insert(target.path)
                processed += 1
            } catch { logger.error("Torrent rename failed: \(error.localizedDescription, privacy: .public)") }
            await Task.yield()
        }
        fingerprints = fingerprints.filter { present.contains($0.key) }
        logger.info("Downloads scan: \(candidates) torrents, \(readable) read, \(processed) processed")
    }
}
