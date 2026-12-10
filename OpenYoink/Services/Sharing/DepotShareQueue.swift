import Foundation

/// Fork: one file waiting to be shared on depot.tranie.org. The queue lives
/// in `Application Support/OpenYoink/ShareQueue/queue.json`, so a share made
/// offline, or before a quit, goes out when the network and the app are back.
struct DepotShareJob: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var batchID: UUID
    /// The name the file or folder gets on the depot.
    var name: String
    /// Security-scoped bookmark to the user's file. Nil for a staged file.
    var bookmark: Data?
    /// An app-owned copy (a zipped folder), deleted once shared.
    var stagedPath: String?
    /// The depot path once the upload is done, so a retry only makes the link.
    var remotePath: String?
    var createdAt: Date
    var attempts: Int
    /// Link lifetime in minutes, 0 = no expiry. Nil (queues from before the
    /// choice existed) means the default, 7 days.
    var expiryMinutes: Int?
    /// Bytes to send, for the menu bar progress threshold.
    var byteCount: Int64?
    /// A folder sent as a tree: the files to send, relative to the folder
    /// ("/"-separated, NFC). Dotfiles, .DS_Store and Icon files are left out.
    var folderFiles: [String]?
    /// The files of `folderFiles` already on the depot, so a retry resumes.
    var uploadedFiles: [String]?
    /// The random depot folder chosen on the first attempt, kept for retries.
    var remoteFolder: String?
    /// A big folder sent as one zip that the depot's hook expands.
    var expandOnServer: Bool?
    /// Copy the folder's zip download link instead of the browsable one.
    var wantsZipLink: Bool?
    /// The copyparty share key, chosen before the first link request and
    /// kept, so a retry after a lost answer finds the link instead of
    /// making a second one.
    var shareKey: String?

    var isFolder: Bool { folderFiles != nil || expandOnServer == true }
}

/// Fork: the link durations offered for depot.tranie.org.
enum DepotShareExpiry: Int, CaseIterable, Identifiable, Sendable {
    case oneHour = 60
    case oneDay = 1440
    case sevenDays = 10080
    case thirtyDays = 43200
    case never = 0

    static let `default`: DepotShareExpiry = .sevenDays

    var id: Int { rawValue }
    var minutes: Int { rawValue }

    var title: String {
        switch self {
        case .oneHour: "1 heure"
        case .oneDay: "1 jour"
        case .sevenDays: "7 jours"
        case .thirtyDays: "30 jours"
        case .never: "Jamais"
        }
    }
}

/// One share request: one Finder action or one shelf action. Its links are
/// copied together once every file of the batch is done.
struct DepotShareBatch: Codable, Equatable, Sendable {
    var id: UUID
    var total: Int
    var links: [String]
    var failures: [String]
    /// When the user asked; a batch that ends much later notifies with a
    /// "Copier" action instead of replacing the clipboard. Nil in old queues.
    var createdAt: Date?
}

struct DepotShareQueueFile: Codable, Equatable, Sendable {
    var jobs: [DepotShareJob] = []
    var batches: [DepotShareBatch] = []
}

enum DepotSharePaths {
    static func root(in support: URL = AppPaths.applicationSupport()) -> URL {
        support.appendingPathComponent("ShareQueue", isDirectory: true)
    }

    static func queueFile() -> URL {
        root().appendingPathComponent("queue.json")
    }

    static func stagingRoot() -> URL {
        root().appendingPathComponent("staged", isDirectory: true)
    }

    static func stagingDirectory(for id: UUID) -> URL {
        stagingRoot().appendingPathComponent(id.uuidString, isDirectory: true)
    }
}

/// Reads and writes the queue file. Writes are atomic; a damaged file is set
/// aside, never silently dropped.
struct DepotShareQueueStore: Sendable {
    func load() -> DepotShareQueueFile {
        let url = DepotSharePaths.queueFile()
        guard let data = try? Data(contentsOf: url) else { return DepotShareQueueFile() }
        do {
            return try JSONDecoder().decode(DepotShareQueueFile.self, from: data)
        } catch {
            let backup = url.deletingLastPathComponent()
                .appendingPathComponent("queue.corrupt-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.moveItem(at: url, to: backup)
            return DepotShareQueueFile()
        }
    }

    func save(_ queue: DepotShareQueueFile) {
        let url = DepotSharePaths.queueFile()
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(queue).write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            Log.make(category: "Share").error("Could not save the share queue: \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// Fork: what the Mac remembers about each link it made: the local
/// original, for "Afficher l'original". Keyed by copyparty share key, kept
/// owner-only next to the queue.
struct DepotShareHistory: Codable, Sendable {
    struct Record: Codable, Sendable {
        var name: String
        var bookmark: Data?
        var createdAt: Date
    }

    var records: [String: Record] = [:]

    static func url() -> URL { DepotSharePaths.root().appendingPathComponent("history.json") }

    static func load() -> DepotShareHistory {
        guard let data = try? Data(contentsOf: url()),
              let history = try? JSONDecoder().decode(DepotShareHistory.self, from: data) else {
            return DepotShareHistory()
        }
        return history
    }

    func save() {
        let url = Self.url()
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// "https://depot.tranie.org/envoi/<key>/<file>" → "<key>".
    static func key(fromLink link: String) -> String? {
        guard let url = URL(string: link) else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count >= 2, parts[0] == "envoi" else { return nil }
        return parts[1]
    }

    static func remember(link: String, name: String, bookmark: Data?) {
        guard let key = key(fromLink: link) else { return }
        var history = load()
        history.records[key] = Record(name: name, bookmark: bookmark, createdAt: Date())
        history.save()
    }
}
