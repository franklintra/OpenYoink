import AppKit
import Network
import SwiftUI
import OSLog
import UniformTypeIdentifiers
import UserNotifications

/// Fork: what the menu bar shows about the depot share queue.
struct ShareActivity: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case uploading
        case waitingForNetwork
        case paused
        /// The last share failed; stays until dismissed or the next share.
        case failed
    }

    var phase: Phase
    var fileName: String
    /// 0…1 while uploading.
    var fraction: Double?
    var secondsRemaining: Double?
    /// Files in the queue, the current one included.
    var queuedCount: Int
    /// Large enough (over 20 MB, or running for 2 s) to show in the menu bar.
    var showsProgress: Bool
}

/// Fork: checks a file before it is shared. Only what the user picked goes
/// out: no symbolic link or Finder alias (at the top or inside a folder), no
/// device or socket, no path with "..". A Finder alias is a regular file of a
/// few hundred bytes, so without this check its bookmark data went out under
/// the original's name (a "PDF" that no viewer could open, 2026-12-13).
enum ShareInputCheck {
    /// The same check off the main actor: a folder is walked file by file.
    static func problemAsync(with url: URL) async -> String? {
        await Task.detached(priority: .userInitiated) { problem(with: url) }.value
    }

    static func problem(with url: URL) -> String? {
        guard url.isFileURL, url.path.hasPrefix("/") else { return "pas un fichier local" }
        if url.pathComponents.contains("..") { return "chemin refusé" }
        if let link = symlinkComponent(of: url.path) { return "lien symbolique refusé : \(link)" }
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isAliasFileKey, .isDirectoryKey, .isRegularFileKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return "fichier introuvable" }
        if values.isSymbolicLink == true { return "lien symbolique refusé" }
        if values.isAliasFile == true { return aliasRefusal }
        if values.isDirectory == true { return folderProblem(url) }
        if values.isRegularFile != true { return "ni fichier ni dossier" }
        return nil
    }

    /// The system's own root links (/tmp, /var, /etc → /private/…), which
    /// only root can change.
    private static let systemLinks: Set<String> = ["/tmp", "/var", "/etc"]

    /// The first component of `path` that is a symbolic link, if any: a
    /// folder above the file swapped for a link since it was picked.
    static func symlinkComponent(of path: String) -> String? {
        var current = ""
        for part in path.split(separator: "/") {
            current += "/" + part
            if systemLinks.contains(current) { continue }
            var info = stat()
            guard lstat(current, &info) == 0 else { return nil }
            if (info.st_mode & S_IFMT) == S_IFLNK { return current }
        }
        return nil
    }

    static let aliasRefusal = "alias Finder refusé : partage le fichier d'origine"

    private static func folderProblem(_ folder: URL) -> String? {
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isAliasFileKey, .isDirectoryKey, .isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in false }
        ) else { return "dossier illisible" }
        for case let item as URL in enumerator {
            guard let values = try? item.resourceValues(forKeys: Set(keys)) else {
                return "dossier illisible"
            }
            if values.isSymbolicLink == true { return "le dossier contient un lien symbolique" }
            if values.isAliasFile == true { return "le dossier contient un alias Finder" }
            if values.isDirectory != true && values.isRegularFile != true {
                return "le dossier contient un fichier spécial"
            }
        }
        return nil
    }
}

/// Fork: the two share actions, from Finder (Services) and from the shelf.
///
/// - share.tranie.org (images and videos): handed to Snapzy with
///   `snapzy://share?path=…`. Snapzy saves a copy, uploads it to the Immich
///   album, queues it offline, copies the link and notifies.
/// - depot.tranie.org (any file; a folder is zipped first): uploaded here
///   through a persisted queue, then the links are copied and a notification
///   says "Lien copié".
@MainActor
final class ShareCoordinator: NSObject {
    static let shared = ShareCoordinator()

    /// The menu bar item listens here.
    var onActivityChange: ((ShareActivity?) -> Void)?

    private let logger = Log.make(category: "Share")
    private let queueStore = DepotShareQueueStore()
    private var queue = DepotShareQueueFile()
    private var isRunning = false
    /// Set after the depot refused the account: retrying would count toward
    /// copyparty's wrong-password ban. A new share request clears it.
    private var isPausedAfterRefusal = false
    private var isNetworkAvailable = true
    private var pathMonitor: NWPathMonitor?
    private var retryTimer: Timer?
    private var thresholdTimer: Timer?
    private weak var transferStore: TransferStore?
    private var didStart = false

    // The running upload.
    private var runningTask: Task<Void, Never>?
    private var runningJobID: UUID?
    private var runningStartedAt: Date?
    private var bytesSent: Int64 = 0
    private var bytesTotal: Int64 = 0
    private var cancelledJobIDs: Set<UUID> = []
    private var consecutiveRefusals = 0
    private var lastReportedPercent = -1
    /// Bytes of the running folder: finished files, plus each file in flight.
    private var folderDoneBytes: Int64 = 0
    private var inFlightBytes: [String: Int64] = [:]
    /// Shown in the menu bar until dismissed or the next share.
    private(set) var lastFailure: String?
    private var snapzyAckObserver: NSObjectProtocol?
    private var snapzyAckDeadline: Task<Void, Never>?
    private var snapzyPendingAcks = 0

    static let parallelUploads = 3
    /// Snapzy posts this (distributed notification, no payload) when it
    /// accepts a `snapzy://share` handoff.
    static let snapzyAckName = Notification.Name("com.franklintra.snapzy.share.received")

    static let menuBarByteThreshold: Int64 = 20 * 1_024 * 1_024
    static let menuBarDelay: TimeInterval = 2

    // MARK: - Lifecycle

    func start(transferStore: TransferStore) {
        guard !didStart else { return }
        didStart = true
        self.transferStore = transferStore
        queue = queueStore.load()
        removeOrphanStagedFiles()
        UNUserNotificationCenter.current().delegate = self

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let satisfied = path.status == .satisfied
            Task { @MainActor in ShareCoordinator.shared.networkChanged(available: satisfied) }
        }
        monitor.start(queue: DispatchQueue(label: "com.franklintra.openyoink.share-path"))
        pathMonitor = monitor

        // Server down, Wi-Fi up: try again every two minutes while work waits.
        retryTimer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { _ in
            Task { @MainActor in ShareCoordinator.shared.processQueue() }
        }
        processQueue()
    }

    private func networkChanged(available: Bool) {
        let cameBack = available && !isNetworkAvailable
        isNetworkAvailable = available
        if cameBack { processQueue() }
        refreshStatus()
    }

    /// A zip left by a crash or a cancelled share that no job points to.
    private func removeOrphanStagedFiles() {
        let root = DepotSharePaths.stagingRoot()
        for folder in [DepotSharePaths.root(), root] {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        }
        let wanted = Set(queue.jobs.compactMap { $0.stagedPath == nil ? nil : $0.id.uuidString })
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        for entry in entries where !wanted.contains(entry) {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(entry))
        }
    }

    // MARK: - share.tranie.org through Snapzy

    static func isImageOrMovie(_ url: URL) -> Bool {
        guard let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
            ?? UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .image) || type.conforms(to: .movie)
    }

    /// `snapzy://share?path=<path>`, every byte outside ASCII letters, digits,
    /// "-._~/" percent-encoded, so the path cannot add a query item or a
    /// fragment. No shell is involved: NSWorkspace opens the URL.
    static func snapzyShareURL(for fileURL: URL) -> URL? {
        guard fileURL.isFileURL, fileURL.path.hasPrefix("/") else { return nil }
        var allowed = DepotShareClient.unreservedASCII
        allowed.insert("/")
        guard let encoded = fileURL.path.addingPercentEncoding(withAllowedCharacters: allowed) else {
            return nil
        }
        return URL(string: "snapzy://share?path=\(encoded)")
    }

    func shareToImmich(_ urls: [URL]) {
        lastFailure = nil
        var refused: [String] = []
        let media = urls.filter { url in
            let didAccess = url.startAccessingSecurityScopedResource()
            defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
            // A folder is refused before the input check would walk it.
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            if isDirectory || !Self.isImageOrMovie(url) {
                refused.append("\(url.lastPathComponent) : ni photo ni vidéo")
                return false
            }
            if let problem = ShareInputCheck.problem(with: url) {
                refused.append("\(url.lastPathComponent) : \(problem)")
                return false
            }
            return true
        }
        guard !media.isEmpty || !refused.isEmpty else { return }
        guard let probe = URL(string: "snapzy://share"),
              NSWorkspace.shared.urlForApplication(toOpen: probe) != nil else {
            fail(title: "Snapzy est introuvable", body: "Le partage sur share.tranie.org passe par Snapzy.")
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        if !media.isEmpty { expectSnapzyAck(count: media.count) }
        for url in media {
            guard let handoff = Self.snapzyShareURL(for: url) else {
                refused.append("\(url.lastPathComponent) : chemin refusé")
                continue
            }
            let name = url.lastPathComponent
            NSWorkspace.shared.open(handoff, configuration: configuration) { _, error in
                guard let error else { return }
                let message = error.localizedDescription
                Task { @MainActor in
                    ShareCoordinator.shared.fail(title: "Échec du partage", body: "\(name) : \(message)")
                }
            }
        }
        if !refused.isEmpty {
            fail(title: "Partage sur share.tranie.org", body: "Ignoré : " + refused.joined(separator: ", "))
        }
    }

    /// A Snapzy without the share route opens the URL and does nothing, so
    /// wait for its acknowledgement and say so when none comes.
    private func expectSnapzyAck(count: Int) {
        snapzyPendingAcks += count
        if snapzyAckObserver == nil {
            snapzyAckObserver = DistributedNotificationCenter.default().addObserver(
                forName: Self.snapzyAckName, object: nil, queue: .main
            ) { _ in
                Task { @MainActor in ShareCoordinator.shared.snapzyAcknowledged() }
            }
        }
        snapzyAckDeadline?.cancel()
        snapzyAckDeadline = Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            ShareCoordinator.shared.snapzyAckTimedOut()
        }
    }

    private func snapzyAcknowledged() {
        snapzyPendingAcks = max(0, snapzyPendingAcks - 1)
        guard snapzyPendingAcks == 0 else { return }
        snapzyAckDeadline?.cancel()
        snapzyAckDeadline = nil
    }

    private func snapzyAckTimedOut() {
        guard snapzyPendingAcks > 0 else { return }
        snapzyPendingAcks = 0
        snapzyAckDeadline = nil
        fail(title: "Snapzy n'est pas à jour",
             body: "Snapzy n'a pas pris le partage sur share.tranie.org. Installez la version de Snapzy qui gère snapzy://share.")
    }

    /// A failure the user must see: a notification (if allowed) and the
    /// menu bar item, which keeps it until dismissed.
    func fail(title: String, body: String) {
        lastFailure = "\(title) : \(body)"
        notify(title: title, body: body)
        refreshStatus()
    }

    func dismissFailure() {
        lastFailure = nil
        refreshStatus()
    }

    // MARK: - depot.tranie.org

    /// Queues the files for the depot. Each URL must be readable now (a
    /// Services pasteboard grant, or a resolved security-scoped bookmark);
    /// the queue keeps a bookmark, or a zip for a folder.
    func shareToDepot(_ urls: [URL], expiryMinutes: Int, zipLink: Bool = false) {
        let fileURLs = urls.filter(\.isFileURL)
        guard !fileURLs.isEmpty else { return }
        isPausedAfterRefusal = false
        consecutiveRefusals = 0
        lastFailure = nil
        let batchID = UUID()
        Task { @MainActor in
            var jobs: [DepotShareJob] = []
            var failures: [String] = []
            for url in fileURLs {
                do {
                    jobs.append(try await self.makeJob(for: url, batchID: batchID, expiryMinutes: expiryMinutes,
                                                       zipLink: zipLink))
                } catch let JobError.refused(reason) {
                    failures.append("\(url.lastPathComponent) : \(reason)")
                } catch {
                    failures.append("\(url.lastPathComponent) : \(error.localizedDescription)")
                    self.logger.error("Could not queue a file: \(error.localizedDescription, privacy: .public)")
                }
            }
            self.queue.batches.append(DepotShareBatch(id: batchID, total: fileURLs.count,
                                                      links: [], failures: failures, createdAt: Date()))
            self.queue.jobs.append(contentsOf: jobs)
            self.queueStore.save(self.queue)
            self.finishBatchIfDone(batchID)
            self.processQueue()
        }
    }

    enum JobError: Error {
        case sourceGone
        case refused(String)
    }

    private func makeJob(for url: URL, batchID: UUID, expiryMinutes: Int,
                         zipLink: Bool) async throws -> DepotShareJob {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
        if url.lastPathComponent.hasPrefix(".") { throw JobError.refused("fichier caché refusé") }
        if let problem = await ShareInputCheck.problemAsync(with: url) { throw JobError.refused(problem) }
        let id = UUID()
        let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
        if isDirectory {
            let folderName = url.lastPathComponent.precomposedStringWithCanonicalMapping
            let (files, bytes) = try await Self.listFolder(url)
            guard !files.isEmpty else { throw JobError.refused("dossier vide") }
            if files.count > DepotShareClient.treeUploadFileLimit {
                // Many small files: one zip, expanded by the depot's hook.
                let staged = try await Self.zipFolder(url, id: id,
                                                      zipName: folderName + DepotShareClient.expandSuffix)
                let size = (try? staged.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
                return DepotShareJob(id: id, batchID: batchID, name: folderName,
                                     bookmark: nil, stagedPath: staged.path, remotePath: nil,
                                     createdAt: Date(), attempts: 0, expiryMinutes: expiryMinutes,
                                     byteCount: size.map(Int64.init), expandOnServer: true,
                                     wantsZipLink: zipLink)
            }
            let bookmark = try url.bookmarkData(options: [.withSecurityScope],
                                                includingResourceValuesForKeys: nil, relativeTo: nil)
            return DepotShareJob(id: id, batchID: batchID, name: folderName,
                                 bookmark: bookmark, stagedPath: nil, remotePath: nil,
                                 createdAt: Date(), attempts: 0, expiryMinutes: expiryMinutes,
                                 byteCount: bytes, folderFiles: files, uploadedFiles: [],
                                 wantsZipLink: zipLink)
        }
        let bookmark = try url.bookmarkData(options: [.withSecurityScope],
                                            includingResourceValuesForKeys: nil, relativeTo: nil)
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        // Finder hands decomposed (NFD) names; the depot runs on Linux, where
        // NFD and NFC are different names, and browsers expect NFC.
        return DepotShareJob(id: id, batchID: batchID,
                             name: url.lastPathComponent.precomposedStringWithCanonicalMapping,
                             bookmark: bookmark, stagedPath: nil, remotePath: nil,
                             createdAt: Date(), attempts: 0, expiryMinutes: expiryMinutes,
                             byteCount: size.map(Int64.init))
    }

    /// Zips a folder in-process (NSFileCoordinator's "for uploading" copy),
    /// so it works inside the sandbox, and keeps the zip, owner-only, in the
    /// queue folder.
    /// The regular files of a folder, relative and NFC, without dotfiles,
    /// .DS_Store, Icon files or anything inside a hidden folder. The input
    /// check already refused symbolic links.
    private nonisolated static func listFolder(_ folder: URL) async throws -> ([String], Int64) {
        try await Task.detached(priority: .utility) { try listFolderNow(folder) }.value
    }

    private nonisolated static func listFolderNow(_ folder: URL) throws -> ([String], Int64) {
        do {
            let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
            guard let enumerator = FileManager.default.enumerator(
                at: folder, includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles], errorHandler: { _, _ in false }
            ) else { throw JobError.refused("dossier illisible") }
            let base = folder.standardizedFileURL.resolvingSymlinksInPath().path
            var files: [String] = []
            var bytes: Int64 = 0
            for case let item as URL in enumerator {
                let name = item.lastPathComponent
                if name.hasPrefix(".") || name == "Icon\r" || name == "desktop.ini" {
                    continue
                }
                let values = try item.resourceValues(forKeys: Set(keys))
                if values.isSymbolicLink == true { throw JobError.refused("le dossier contient un lien symbolique") }
                guard values.isRegularFile == true else { continue }
                let path = item.standardizedFileURL.resolvingSymlinksInPath().path
                guard path.hasPrefix(base + "/") else { throw JobError.refused("chemin refusé") }
                let relative = String(path.dropFirst(base.count + 1)).precomposedStringWithCanonicalMapping
                guard DepotShareClient.isSafeRelativePath(relative) else {
                    throw JobError.refused("nom de fichier refusé : \(relative)")
                }
                files.append(relative)
                bytes += Int64(values.fileSize ?? 0)
            }
            return (files.sorted(), bytes)
        }
    }

    private nonisolated static func zipFolder(_ folder: URL, id: UUID, zipName: String) async throws -> URL {
        try await Task.detached(priority: .utility) {
            let manager = FileManager.default
            try manager.createDirectory(at: DepotSharePaths.stagingRoot(), withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            let directory = DepotSharePaths.stagingDirectory(for: id)
            try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            let destination = directory.appendingPathComponent(zipName)
            var coordinationError: NSError?
            var copyError: (any Error)?
            NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading,
                                           error: &coordinationError) { zipURL in
                do {
                    try manager.copyItem(at: zipURL, to: destination)
                    try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
                } catch {
                    copyError = error
                }
            }
            if let error = coordinationError ?? copyError {
                try? manager.removeItem(at: directory)
                throw error
            }
            return destination
        }.value
    }

    func processQueue() {
        guard didStart, !isRunning, !isPausedAfterRefusal, isNetworkAvailable,
              let job = queue.jobs.first else {
            refreshStatus()
            return
        }
        isRunning = true
        runningJobID = job.id
        runningStartedAt = Date()
        bytesSent = 0
        bytesTotal = job.byteCount ?? 0
        lastReportedPercent = -1
        thresholdTimer?.invalidate()
        thresholdTimer = Timer.scheduledTimer(withTimeInterval: Self.menuBarDelay, repeats: false) { _ in
            Task { @MainActor in ShareCoordinator.shared.refreshStatus() }
        }
        refreshStatus()
        runningTask = Task { @MainActor in
            let keepGoing = await self.run(job)
            self.isRunning = false
            self.runningTask = nil
            self.runningJobID = nil
            self.runningStartedAt = nil
            self.thresholdTimer?.invalidate()
            // After a transient failure, wait for the path monitor or the
            // timer instead of hammering the depot.
            if keepGoing { self.processQueue() } else { self.refreshStatus() }
        }
    }

    // MARK: - Cancel (menu bar)

    func cancelCurrentUpload() {
        guard let id = runningJobID else { return }
        cancelledJobIDs.insert(id)
        runningTask?.cancel()
    }

    /// Cancels the running upload and drops every file still waiting.
    func cancelAllUploads() {
        let waiting = queue.jobs.filter { $0.id != runningJobID }
        for job in waiting { drop(job, reason: "annulé") }
        cancelCurrentUpload()
        refreshStatus()
    }

    /// Returns false when the queue should stop until the next trigger.
    private func run(_ job: DepotShareJob) async -> Bool {
        var job = job
        guard job.attempts < DepotShareClient.maxAttempts else {
            drop(job, reason: "trop d'essais (\(job.attempts))")
            return true
        }
        job.attempts += 1
        update(job)
        guard let client = DepotShareClient.fromDefaults() else {
            isPausedAfterRefusal = true
            fail(title: "Partage en attente",
                 body: "Adresse du dépôt refusée : https vers le VPS seulement.")
            return false
        }
        do {
            let remotePath: String
            if let done = job.remotePath {
                remotePath = done
            } else {
                do {
                    remotePath = try await upload(job, client: client)
                } catch let error as DepotShareClient.ClientError where job.expandOnServer == true {
                    // A retry after a lost answer: the hook refuses because
                    // the folder it made last time is there. That is a success.
                    let current = queue.jobs.first(where: { $0.id == job.id }) ?? job
                    guard case .refused = error, current.attempts > 1, let folder = current.remoteFolder,
                          await Self.remoteFolderHasFiles(folder + job.name, client: client) else { throw error }
                    remotePath = folder + job.name
                }
                // upload() stored the remote folder and the finished files.
                job = queue.jobs.first(where: { $0.id == job.id }) ?? job
                job.remotePath = remotePath
                update(job)
            }
            try Task.checkCancellation()
            // The key is chosen once and kept: if the answer to a link
            // request was lost, the retry finds the link made with it.
            let key = job.shareKey ?? DepotShareClient.randomToken(length: 20)
            if job.shareKey == nil {
                job.shareKey = key
                update(job)
            }
            var link: String
            do {
                link = try await client.makeLink(
                    remotePath: remotePath,
                    expiryMinutes: job.expiryMinutes ?? DepotShareExpiry.default.minutes,
                    isFolder: job.isFolder, key: key
                )
            } catch DepotShareClient.ClientError.refused(let status, let message) where message.contains("already in use") {
                guard let existing = try? await DepotAPI(baseURL: client.baseURL, account: .partage).listShares()
                    .first(where: { $0.key == key }) else {
                    throw DepotShareClient.ClientError.refused(status: status, message: message)
                }
                link = existing.link()
            }
            if job.isFolder && job.wantsZipLink == true { link += "?zip" }
            consecutiveRefusals = 0
            complete(job, link: link)
            return true
        } catch {
            return handleFailure(error, job: job)
        }
    }

    private static func remoteFolderHasFiles(_ path: String, client: DepotShareClient) async -> Bool {
        let api = DepotAPI(baseURL: client.baseURL, account: .partage)
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        return (try? await api.list(trimmed).isEmpty == false) ?? false
    }

    /// What the queue does after a failed job.
    enum FailureAction: Equatable {
        /// Set the job aside with this reason; the next job goes.
        case drop(String)
        /// Set the job aside and pause the queue until the next share.
        case dropAndPause(String)
        /// Keep the job and pause the queue (nothing can work until fixed).
        case pause(String)
        /// Keep the job; the path monitor or the timer tries again.
        case retryLater
    }

    /// A refused file (4xx) is set aside so it never blocks the files
    /// behind it. Two refusals in a row more likely mean the account itself
    /// is refused: then the queue pauses, so wrong passwords never pile up
    /// toward copyparty's ban.
    nonisolated static func failureAction(for error: any Error, consecutiveRefusals: Int) -> FailureAction {
        switch error {
        case DepotShareClient.ClientError.missingPassword:
            return .pause("Mot de passe introuvable dans le trousseau (depot-share).")
        case DepotShareClient.ClientError.refused(let status, _):
            let reason = "refusé par le dépôt (\(status))"
            return consecutiveRefusals + 1 >= 2 ? .dropAndPause(reason) : .drop(reason)
        case JobError.sourceGone:
            return .drop("fichier introuvable")
        case JobError.refused(let reason):
            return .drop(reason)
        case DepotShareClient.ClientError.invalidName:
            return .drop("nom de fichier refusé")
        default:
            return DepotShareClient.isTransient(error) ? .retryLater : .drop(error.localizedDescription)
        }
    }

    private func handleFailure(_ error: any Error, job: DepotShareJob) -> Bool {
        if cancelledJobIDs.remove(job.id) != nil {
            drop(job, reason: "annulé")
            return true
        }
        let action = Self.failureAction(for: error, consecutiveRefusals: consecutiveRefusals)
        if case DepotShareClient.ClientError.refused = error {
            consecutiveRefusals += 1
            logger.error("Depot refused an upload")
        }
        switch action {
        case .drop(let reason):
            drop(job, reason: reason)
            return true
        case .dropAndPause(let reason):
            drop(job, reason: reason)
            isPausedAfterRefusal = true
            fail(title: "Le dépôt refuse les envois", body: "Envois en pause jusqu'au prochain partage (\(reason)).")
            return false
        case .pause(let message):
            isPausedAfterRefusal = true
            fail(title: "Partage en attente", body: message + " Les envois reprendront au prochain partage.")
            return false
        case .retryLater:
            logger.info("A share will retry: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func upload(_ job: DepotShareJob, client: DepotShareClient) async throws -> String {
        // One random depot folder per job, kept across retries so a folder
        // resumes where it stopped.
        let remoteFolder: String
        if let kept = job.remoteFolder {
            remoteFolder = kept
        } else {
            remoteFolder = DepotShareClient.newRemoteFolder()
            var updated = job
            updated.remoteFolder = remoteFolder
            update(updated)
        }

        let fileURL: URL
        var scoped: URL?
        if let stagedPath = job.stagedPath {
            fileURL = URL(fileURLWithPath: stagedPath)
        } else if let bookmark = job.bookmark {
            var stale = false
            guard let resolved = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope],
                                          relativeTo: nil, bookmarkDataIsStale: &stale) else {
                throw JobError.sourceGone
            }
            if resolved.startAccessingSecurityScopedResource() { scoped = resolved }
            fileURL = resolved
        } else {
            throw JobError.sourceGone
        }
        defer { scoped?.stopAccessingSecurityScopedResource() }
        // The file may have been swapped for a link since it was queued.
        if job.stagedPath == nil, let problem = await ShareInputCheck.problemAsync(with: fileURL) {
            throw JobError.refused(problem)
        }
        guard FileManager.default.isReadableFile(atPath: fileURL.path) else { throw JobError.sourceGone }

        if job.folderFiles != nil {
            return try await uploadTree(job, folderURL: fileURL, client: client, remoteFolder: remoteFolder)
        }
        let jobID = job.id
        // A big folder: the depot's hook expands "<name>.oyexpand.zip" into
        // "<name>/" before the PUT answers.
        let uploadName = job.expandOnServer == true ? job.name + DepotShareClient.expandSuffix : job.name
        // The hook may take up to 600 s (t600) after the last byte.
        let path = try await client.upload(fileURL: fileURL, remoteFolder: remoteFolder, name: uploadName,
                                          replace: true, timeout: job.expandOnServer == true ? 900 : 300) { sent, total in
            Task { @MainActor in ShareCoordinator.shared.reportProgress(sent: sent, total: total, jobID: jobID) }
        }
        return job.expandOnServer == true ? remoteFolder + job.name : path
    }

    /// Sends a folder's files, three at a time, and records each finished
    /// one, so a retry sends only what is missing.
    private func uploadTree(_ job: DepotShareJob, folderURL: URL, client: DepotShareClient,
                            remoteFolder: String) async throws -> String {
        let done = Set(job.uploadedFiles ?? [])
        let remaining = (job.folderFiles ?? []).filter { !done.contains($0) }
        folderDoneBytes = done.reduce(Int64(0)) { sum, relative in
            sum + Self.fileSize(folderURL.appendingPathComponent(relative))
        }
        inFlightBytes = [:]
        bytesTotal = job.byteCount ?? 0
        let base = remoteFolder + job.name + "/"
        let jobID = job.id

        // Children return their outcome instead of throwing, so that a
        // failure lets the uploads already in flight finish and be recorded:
        // a retry then resumes after them instead of sending them again.
        var firstError: (any Error)?
        await withTaskGroup(of: (String, Int64, (any Error)?).self) { group in
            var nextIndex = remaining.startIndex
            func start(_ relative: String) {
                group.addTask {
                    let fileURL = folderURL.appendingPathComponent(relative)
                    if let problem = await ShareInputCheck.problemAsync(with: fileURL) {
                        return (relative, 0, JobError.refused("\(relative) : \(problem)"))
                    }
                    do {
                        _ = try await client.upload(fileURL: fileURL, remoteFolder: base, name: relative,
                                                    replace: true) { sent, _ in
                            Task { @MainActor in
                                ShareCoordinator.shared.reportTreeProgress(relative: relative, sent: sent, jobID: jobID)
                            }
                        }
                        return (relative, Self.fileSize(fileURL), nil)
                    } catch {
                        return (relative, 0, error)
                    }
                }
            }
            for _ in 0..<Self.parallelUploads {
                guard nextIndex < remaining.endIndex else { break }
                start(remaining[nextIndex])
                nextIndex += 1
            }
            while let (relative, size, error) = await group.next() {
                if let error {
                    if firstError == nil { firstError = error }
                    inFlightBytes[relative] = nil
                } else {
                    markUploaded(relative: relative, size: size, jobID: jobID)
                }
                if firstError == nil, !Task.isCancelled, nextIndex < remaining.endIndex {
                    start(remaining[nextIndex])
                    nextIndex += 1
                }
            }
        }
        try Task.checkCancellation()
        if let firstError { throw firstError }
        return remoteFolder + job.name
    }

    private nonisolated static func fileSize(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
    }

    private func markUploaded(relative: String, size: Int64, jobID: UUID) {
        guard let index = queue.jobs.firstIndex(where: { $0.id == jobID }) else { return }
        queue.jobs[index].uploadedFiles = (queue.jobs[index].uploadedFiles ?? []) + [relative]
        queueStore.save(queue)
        inFlightBytes[relative] = nil
        folderDoneBytes += size
        reportTreeBytes(jobID: jobID)
    }

    private func reportTreeProgress(relative: String, sent: Int64, jobID: UUID) {
        guard runningJobID == jobID else { return }
        inFlightBytes[relative] = sent
        reportTreeBytes(jobID: jobID)
    }

    private func reportTreeBytes(jobID: UUID) {
        guard runningJobID == jobID else { return }
        bytesSent = folderDoneBytes + inFlightBytes.values.reduce(0, +)
        let percent = bytesTotal > 0 ? Int(Double(bytesSent) / Double(bytesTotal) * 100) : 0
        guard percent != lastReportedPercent else { return }
        lastReportedPercent = percent
        refreshStatus()
    }

    private func reportProgress(sent: Int64, total: Int64, jobID: UUID) {
        guard runningJobID == jobID else { return }
        bytesSent = sent
        if total > 0 { bytesTotal = total }
        let percent = bytesTotal > 0 ? Int(Double(sent) / Double(bytesTotal) * 100) : 0
        guard percent != lastReportedPercent else { return }
        lastReportedPercent = percent
        refreshStatus()
    }

    private func update(_ job: DepotShareJob) {
        guard let index = queue.jobs.firstIndex(where: { $0.id == job.id }) else { return }
        queue.jobs[index] = job
        queueStore.save(queue)
    }

    private func complete(_ job: DepotShareJob, link: String) {
        DepotShareHistory.remember(link: link, name: job.name, bookmark: job.bookmark)
        removeJob(job)
        if let index = queue.batches.firstIndex(where: { $0.id == job.batchID }) {
            queue.batches[index].links.append(link)
        }
        queueStore.save(queue)
        finishBatchIfDone(job.batchID)
    }

    private func drop(_ job: DepotShareJob, reason: String) {
        removeJob(job)
        removeRemoteOrphan(of: job)
        if let index = queue.batches.firstIndex(where: { $0.id == job.batchID }) {
            queue.batches[index].failures.append("\(job.name) : \(reason)")
        }
        queueStore.save(queue)
        finishBatchIfDone(job.batchID)
    }

    /// A dropped or cancelled job leaves no files on the depot: its random
    /// folder holds only this job's upload, and no link points to it yet.
    private func removeRemoteOrphan(of job: DepotShareJob) {
        guard let folder = job.remoteFolder, let client = DepotShareClient.fromDefaults() else { return }
        let path = folder.hasSuffix("/") ? String(folder.dropLast()) : folder
        let api = DepotAPI(baseURL: client.baseURL, account: .partage)
        Task {
            do {
                try await api.delete([path])
            } catch {
                Log.make(category: "Share").info("Orphan upload left on the depot: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func removeJob(_ job: DepotShareJob) {
        queue.jobs.removeAll { $0.id == job.id }
        if job.stagedPath != nil {
            try? FileManager.default.removeItem(at: DepotSharePaths.stagingDirectory(for: job.id))
        }
    }

    private static let cancelledSuffix = " : annulé"
    /// How long after the request a finished batch may still fill the clipboard.
    static let clipboardWindow: TimeInterval = 120

    private func finishBatchIfDone(_ batchID: UUID) {
        guard let index = queue.batches.firstIndex(where: { $0.id == batchID }) else { return }
        let batch = queue.batches[index]
        guard batch.links.count + batch.failures.count >= batch.total,
              !queue.jobs.contains(where: { $0.batchID == batchID }) else { return }
        queue.batches.remove(at: index)
        queueStore.save(queue)

        // A batch that ends long after the request (it waited for the
        // network) must not replace what the user copied since: the
        // notification offers "Copier le lien" instead.
        let isLate = Date().timeIntervalSince(batch.createdAt ?? .distantPast) > Self.clipboardWindow
        if !batch.links.isEmpty && !isLate {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(batch.links.joined(separator: "\n"), forType: .string)
        }
        if isLate && !batch.links.isEmpty {
            notifyLinksReady(batch.links, failures: batch.failures)
            return
        }
        let onlyCancelled = !batch.failures.isEmpty
            && batch.failures.allSatisfy { $0.hasSuffix(Self.cancelledSuffix) }
        switch (batch.links.count, batch.failures.count) {
        case (0, 0):
            break
        case (0, _) where onlyCancelled:
            notify(title: "Envoi annulé",
                   body: batch.failures.map { String($0.dropLast(Self.cancelledSuffix.count)) }
                       .joined(separator: ", "))
        case (0, _):
            fail(title: "Échec du partage", body: batch.failures.joined(separator: "\n"))
        case (1, 0):
            notify(title: "Lien copié", body: batch.links[0])
        case (let n, 0):
            notify(title: "Liens copiés", body: "\(n) liens depot.tranie.org dans le presse-papiers")
        case (let n, _):
            fail(title: n == 1 ? "Lien copié, avec des échecs" : "Liens copiés, avec des échecs",
                 body: "\(n) lien(s) copié(s). Pas envoyé : " + batch.failures.joined(separator: ", "))
        }
    }

    // MARK: - Status: shelf strip and menu bar

    private func refreshStatus() {
        let activity = currentActivity()
        onActivityChange?(activity)
        guard let transferStore else { return }
        guard let activity else {
            transferStore.setShareUploadStatus(nil)
            return
        }
        let more = activity.queuedCount > 1 ? " (+\(activity.queuedCount - 1))" : ""
        let status: ShareUploadStatus = switch activity.phase {
        case .uploading:
            ShareUploadStatus(title: "Envoi vers depot.tranie.org\(more)", detail: activity.fileName,
                              fraction: activity.fraction, isWaiting: false)
        case .paused:
            ShareUploadStatus(title: "Partage en pause\(more)", detail: "Le dépôt a refusé l'envoi",
                              fraction: nil, isWaiting: true)
        case .waitingForNetwork:
            ShareUploadStatus(title: "Partage en attente du réseau\(more)", detail: activity.fileName,
                              fraction: nil, isWaiting: true)
        case .failed:
            ShareUploadStatus(title: "Échec du partage", detail: activity.fileName,
                              fraction: nil, isWaiting: true)
        }
        transferStore.setShareUploadStatus(status)
    }

    private func currentActivity() -> ShareActivity? {
        guard let first = queue.jobs.first else {
            guard let lastFailure else { return nil }
            return ShareActivity(phase: .failed, fileName: lastFailure, fraction: nil, secondsRemaining: nil,
                                 queuedCount: 0, showsProgress: true)
        }
        let count = queue.jobs.count
        if isRunning, let started = runningStartedAt,
           let current = queue.jobs.first(where: { $0.id == runningJobID }) {
            let elapsed = Date().timeIntervalSince(started)
            let fraction = bytesTotal > 0 ? min(1, Double(bytesSent) / Double(bytesTotal)) : nil
            var remaining: Double?
            if bytesSent > 0, bytesTotal > bytesSent, elapsed > 0.5 {
                remaining = Double(bytesTotal - bytesSent) / (Double(bytesSent) / elapsed)
            }
            let large = bytesTotal > Self.menuBarByteThreshold || elapsed >= Self.menuBarDelay
            return ShareActivity(phase: .uploading, fileName: current.name, fraction: fraction,
                                 secondsRemaining: remaining, queuedCount: count, showsProgress: large)
        }
        return ShareActivity(phase: isPausedAfterRefusal ? .paused : .waitingForNetwork,
                             fileName: first.name, fraction: nil, secondsRemaining: nil,
                             queuedCount: count, showsProgress: true)
    }

    // MARK: - Notifications

    private var didRequestAuthorization = false
    nonisolated static let linkCategory = "depot-links"
    nonisolated static let copyAction = "copy-links"

    private func notifyLinksReady(_ links: [String], failures: [String]) {
        let body = (links.count == 1 ? links[0] : "\(links.count) liens depot.tranie.org")
            + (failures.isEmpty ? "" : "\nPas envoyé : " + failures.joined(separator: ", "))
        notify(title: links.count == 1 ? "Lien prêt" : "Liens prêts", body: body,
               category: Self.linkCategory, userInfo: ["links": links])
        if !failures.isEmpty { lastFailure = "Pas envoyé : " + failures.joined(separator: ", "); refreshStatus() }
    }

    func notify(title: String, body: String, category: String? = nil, userInfo: [String: Any] = [:]) {
        let center = UNUserNotificationCenter.current()
        let info = userInfo as? [String: [String]] ?? [:]
        let post = {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            if let category {
                content.categoryIdentifier = category
                content.userInfo = info
            }
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
        center.setNotificationCategories([UNNotificationCategory(
            identifier: Self.linkCategory,
            actions: [UNNotificationAction(identifier: Self.copyAction, title: "Copier le lien", options: [])],
            intentIdentifiers: [], options: []
        )])
        if didRequestAuthorization {
            post()
            return
        }
        didRequestAuthorization = true
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in post() }
    }
}

extension ShareCoordinator: UNUserNotificationCenterDelegate {
    /// OpenYoink is an agent app; show the banner even while it is active.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }

    /// "Copier le lien" (or a click on the notification) copies the links.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let links = response.notification.request.content.userInfo["links"] as? [String] ?? []
        let copies = response.actionIdentifier == ShareCoordinator.copyAction
            || response.actionIdentifier == UNNotificationDefaultActionIdentifier
        if copies, !links.isEmpty {
            let text = links.joined(separator: "\n")
            DispatchQueue.main.async {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }
        completionHandler()
    }
}

/// Fork: a small floating panel at the pointer to choose how long a depot
/// link works. A non-activating panel, so it works while another app (the
/// Finder) stays active; Return picks the default; Escape, a click outside
/// the panel or one minute without a choice cancels. Losing key focus does
/// not cancel: the Finder takes it back right after the service returns.
struct DepotExpiryChoice: Sendable {
    var minutes: Int
    /// For folders: copy the zip download link instead of the browsable one.
    var zipLink: Bool
}

@MainActor
final class DepotExpiryChooser: NSObject, NSWindowDelegate {
    private static var current: DepotExpiryChooser?

    private let panel: NSPanel
    private var completion: ((DepotExpiryChoice?) -> Void)?
    private var outsideClickMonitor: Any?
    private var timeout: Timer?

    /// `immich`: a plain confirmation for share.tranie.org (no duration).
    static func present(names: [String], hasFolder: Bool, immich: Bool = false,
                        at point: CGPoint = NSEvent.mouseLocation,
                        completion: @escaping (DepotExpiryChoice?) -> Void) {
        current?.finish(nil)
        let chooser = DepotExpiryChooser(names: names, hasFolder: hasFolder, immich: immich, completion: completion)
        current = chooser
        chooser.show(at: point)
    }

    private init(names: [String], hasFolder: Bool, immich: Bool, completion: @escaping (DepotExpiryChoice?) -> Void) {
        self.completion = completion
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 96),
                        styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView, .utilityWindow],
                        backing: .buffered, defer: false)
        super.init()
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.delegate = self
        panel.title = immich ? "Partager sur share.tranie.org" : "Durée du lien"
        let view = ExpiryChooserView(names: names, hasFolder: hasFolder, immich: immich,
                                     defaultMinutes: DepotShareClient.defaultExpiryMinutes()) { [weak self] choice in
            self?.finish(choice)
        }
        panel.contentViewController = NSHostingController(rootView: view)
        panel.setContentSize(panel.contentViewController?.view.fittingSize ?? NSSize(width: 360, height: 96))
    }

    private func show(at point: CGPoint) {
        let screen = NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? .zero
        var origin = NSPoint(x: point.x - panel.frame.width / 2, y: point.y - panel.frame.height - 8)
        origin.x = min(max(origin.x, visible.minX), visible.maxX - panel.frame.width)
        origin.y = min(max(origin.y, visible.minY), visible.maxY - panel.frame.height)
        panel.setFrameOrigin(origin)
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        // Clicks in other apps only reach a global monitor; clicks in the
        // panel never do.
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { _ in
            Task { @MainActor in DepotExpiryChooser.current?.finish(nil) }
        }
        timeout = Timer.scheduledTimer(withTimeInterval: 60, repeats: false) { _ in
            Task { @MainActor in DepotExpiryChooser.current?.finish(nil) }
        }
    }

    private func finish(_ choice: DepotExpiryChoice?) {
        guard let completion else { return }
        self.completion = nil
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        outsideClickMonitor = nil
        timeout?.invalidate()
        timeout = nil
        panel.orderOut(nil)
        if Self.current === self { Self.current = nil }
        completion(choice)
    }

    func windowWillClose(_ notification: Notification) {
        finish(nil)
    }
}

private struct ExpiryChooserView: View {
    let names: [String]
    let hasFolder: Bool
    let immich: Bool
    let defaultMinutes: Int
    let onPick: (DepotExpiryChoice?) -> Void
    @State private var zipLink = false

    static func summary(_ names: [String]) -> String {
        let shown = names.prefix(5).joined(separator: ", ")
        return names.count > 5 ? shown + " et \(names.count - 5) autre(s)" : shown
    }

    private func pick(_ minutes: Int) {
        onPick(DepotExpiryChoice(minutes: minutes, zipLink: hasFolder && zipLink))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text((names.count > 1 ? "Partager \(names.count) éléments sur " : "Partager sur ")
                 + (immich ? "share.tranie.org" : "depot.tranie.org"))
                .font(.headline)
            // What will go out, so a wrong selection is caught here.
            Text(Self.summary(names))
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .truncationMode(.middle)
                .frame(maxWidth: 420, alignment: .leading)
            HStack(spacing: 6) {
                if immich {
                    Button("Partager") { pick(0) }
                        .keyboardShortcut(.defaultAction)
                    Button("Annuler") { onPick(nil) }
                } else {
                    ForEach(DepotShareExpiry.allCases) { expiry in
                        if expiry.minutes == defaultMinutes {
                            Button(expiry.title) { pick(expiry.minutes) }
                                .keyboardShortcut(.defaultAction)
                        } else {
                            Button(expiry.title) { pick(expiry.minutes) }
                        }
                    }
                }
                Button("Annuler") { onPick(nil) }
                    .keyboardShortcut(.cancelAction)
                    .frame(width: 0, height: 0)
                    .opacity(0)
                    .accessibilityLabel("Annuler")
            }
            .controlSize(.regular)
            if hasFolder && !immich {
                Toggle("Copier le lien de téléchargement zip du dossier", isOn: $zipLink)
                    .toggleStyle(.checkbox)
            }
            Text(immich ? "Échap pour annuler." : "Durée du lien. Échap pour annuler.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 12)
        .padding(.top, 4)
        .fixedSize()
    }
}

/// Fork: Finder's right-click actions (NSServices in Info.plist). Both act
/// only on the files Finder put on the service pasteboard.
@MainActor
final class ShareServiceProvider: NSObject {
    @objc func shareToDepot(_ pboard: NSPasteboard, userData: String?,
                            error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = Self.fileURLs(in: pboard)
        guard !urls.isEmpty else { return }
        // Return to Finder first, then ask for the link duration.
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let hasFolder = urls.contains {
                    (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                }
                DepotExpiryChooser.present(names: urls.map(\.lastPathComponent), hasFolder: hasFolder) { choice in
                    guard let choice else { return }
                    ShareCoordinator.shared.shareToDepot(urls, expiryMinutes: choice.minutes, zipLink: choice.zipLink)
                }
            }
        }
    }

    @objc func shareToImmich(_ pboard: NSPasteboard, userData: String?,
                             error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = Self.fileURLs(in: pboard)
        guard !urls.isEmpty else { return }
        // Confirm first: the photos become reachable from the internet.
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                DepotExpiryChooser.present(names: urls.map(\.lastPathComponent), hasFolder: false,
                                           immich: true) { choice in
                    guard choice != nil else { return }
                    ShareCoordinator.shared.shareToImmich(urls)
                }
            }
        }
    }

    private static func fileURLs(in pboard: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        return (pboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? [])
            .filter(\.isFileURL)
    }
}
