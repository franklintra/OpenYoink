import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Fork: the "Partages" window: the depot.tranie.org links made from this
/// Mac, the `/partages` tree, and the inbox of the upload links. It talks to
/// copyparty only while it is open; nothing polls when it is closed.
///
/// share.tranie.org links (Snapzy → Immich) are not listed: reading them
/// would need Snapzy's Immich key from another app's keychain item.
@MainActor
final class PartagesWindowController: NSObject, NSWindowDelegate {
    static let shared = PartagesWindowController()
    private var window: NSWindow?

    func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 560),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Partages"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentViewController = NSHostingController(rootView: PartagesView())
        window.setContentSize(NSSize(width: 920, height: 560))
        window.center()
        window.setFrameAutosaveName("OpenYoink.Partages")
        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// Dropping the content stops every request and frees the lists.
    func windowWillClose(_ notification: Notification) {
        window?.contentViewController = nil
        window = nil
    }
}

// MARK: - Model

@MainActor
@Observable
final class PartagesModel {
    enum Section: String, CaseIterable, Identifiable {
        case links = "Liens"
        case files = "Fichiers partagés"
        case inbox = "Boîte de dépôt"
        var id: String { rawValue }
    }

    var section: Section = .links
    var shares: [DepotAPI.Share] = []
    var sizes: [String: Int64] = [:]
    var entries: [DepotAPI.Entry] = []
    var folder: String = "/partages"
    var inboxEntries: [DepotAPI.Entry] = []
    var inboxFolder: String = "/"
    var isLoading = false
    var message: String?
    var isError = false
    var filter = ""

    private let history = DepotShareHistory.load()
    private var sizeRequests: Set<String> = []

    var partage: DepotAPI? { DepotAPI.fromDefaults(account: .partage) }
    var admin: DepotAPI? { DepotAPI.fromDefaults(account: .admin) }

    var visibleShares: [DepotAPI.Share] {
        let sorted = shares.sorted { $0.created > $1.created }
        guard !filter.isEmpty else { return sorted }
        return sorted.filter { $0.name.localizedCaseInsensitiveContains(filter) || $0.key.contains(filter) }
    }

    func reload() async {
        switch section {
        case .links: await run { self.shares = try await self.need(self.partage).listShares() }
        case .files: await open(folder)
        case .inbox: await openInbox(inboxFolder)
        }
    }

    func open(_ path: String) async {
        await run {
            self.entries = try await self.need(self.partage).list(path)
            self.folder = path
        }
    }

    func openInbox(_ path: String) async {
        await run {
            self.inboxEntries = try await self.need(self.admin).list(path)
            self.inboxFolder = path
        }
    }

    /// Size of a link's item, read from its folder's listing when its row
    /// shows (one request per visible row, cached).
    func loadSize(_ share: DepotAPI.Share) async {
        guard sizes[share.key] == nil, !sizeRequests.contains(share.key), let api = partage else { return }
        sizeRequests.insert(share.key)
        let parent = share.isFolder ? share.path : share.path
        guard let listing = try? await api.list("/" + parent) else { return }
        if share.isFolder {
            sizes[share.key] = listing.reduce(0) { $0 + ($1.isFolder ? 0 : $1.size) }
        } else if let file = listing.first(where: { $0.name == share.files.first }) {
            sizes[share.key] = file.size
        }
    }

    // MARK: Link actions

    func copyLinks(_ selected: [DepotAPI.Share]) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(selected.map { $0.link() }.joined(separator: "\n"), forType: .string)
        flash(selected.count == 1 ? "Lien copié" : "\(selected.count) liens copiés")
    }

    func openLinks(_ selected: [DepotAPI.Share]) {
        for share in selected.prefix(10) {
            if let url = URL(string: share.link()) { NSWorkspace.shared.open(url) }
        }
    }

    func setExpiry(_ selected: [DepotAPI.Share], minutes: Int) async {
        await run {
            let api = try self.need(self.partage)
            for share in selected { try await api.setExpiry(share, minutes: minutes) }
            self.shares = try await api.listShares()
        }
    }

    func revoke(_ selected: [DepotAPI.Share]) async {
        await run {
            let api = try self.need(self.partage)
            for share in selected { try await api.revokeShare(key: share.key) }
            self.shares = try await api.listShares()
        }
    }

    /// Revokes the links and deletes their files on the server.
    func deleteFiles(_ selected: [DepotAPI.Share]) async {
        await run {
            let api = try self.need(self.partage)
            for share in selected { try await api.revokeShare(key: share.key) }
            try await api.delete(selected.flatMap(\.remotePaths))
            self.shares = try await api.listShares()
        }
    }

    func reshare(_ selected: [DepotAPI.Share], minutes: Int) async {
        await run {
            let api = try self.need(self.partage)
            var links: [String] = []
            for share in selected { links.append(try await api.reshare(share, minutes: minutes)) }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(links.joined(separator: "\n"), forType: .string)
            self.shares = try await api.listShares()
            self.flash(links.count == 1 ? "Nouveau lien copié" : "\(links.count) nouveaux liens copiés")
        }
    }

    func hasOriginal(_ share: DepotAPI.Share) -> Bool { history.records[share.key]?.bookmark != nil }

    func revealOriginals(_ selected: [DepotAPI.Share]) {
        var urls: [URL] = []
        for share in selected {
            guard let data = history.records[share.key]?.bookmark else { continue }
            var stale = false
            if let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope],
                                  relativeTo: nil, bookmarkDataIsStale: &stale) {
                urls.append(url)
            }
        }
        guard !urls.isEmpty else {
            flash("Original introuvable sur ce Mac", error: true)
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    // MARK: File actions

    func share(_ selected: [DepotAPI.Entry], minutes: Int) async {
        await run {
            let api = try self.need(self.partage)
            var links: [String] = []
            for entry in selected {
                let parent = String(entry.path.split(separator: "/").dropLast().joined(separator: "/"))
                let share = entry.isFolder
                    ? DepotAPI.Share(key: "", path: String(entry.path.dropFirst()), files: [], permissions: "rg",
                                     owner: "", created: Date(), expires: nil, hasPassword: false)
                    : DepotAPI.Share(key: "", path: parent, files: [entry.name], permissions: "g",
                                     owner: "", created: Date(), expires: nil, hasPassword: false)
                links.append(try await api.reshare(share, minutes: minutes))
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(links.joined(separator: "\n"), forType: .string)
            self.flash(links.count == 1 ? "Lien copié" : "\(links.count) liens copiés")
        }
    }

    func makeFolder(named name: String) async {
        await run {
            let api = try self.need(self.partage)
            try await api.makeFolder(in: self.folder, name: name)
            self.entries = try await api.list(self.folder)
        }
    }

    func rename(_ entry: DepotAPI.Entry, to name: String) async {
        await run {
            let api = try self.need(self.partage)
            try await api.rename(entry.path, to: name)
            self.entries = try await api.list(self.folder)
        }
    }

    func delete(_ selected: [DepotAPI.Entry], inbox: Bool) async {
        await run {
            let api = try self.need(inbox ? self.admin : self.partage)
            try await api.delete(selected.map(\.path))
            if inbox {
                self.inboxEntries = try await api.list(self.inboxFolder)
            } else {
                self.entries = try await api.list(self.folder)
            }
        }
    }

    /// Files dropped on the window go to the open folder.
    func upload(_ urls: [URL]) async {
        await run {
            let api = try self.need(self.partage)
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if let problem = await ShareInputCheck.problemAsync(with: url) {
                    throw DepotAPI.APIError.unsafePath("\(url.lastPathComponent) : \(problem)")
                }
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else {
                    throw DepotAPI.APIError.unsafePath("\(url.lastPathComponent) : dossier (utilisez Partager)")
                }
                _ = try await api.upload(url, into: self.folder)
            }
            self.entries = try await api.list(self.folder)
            self.flash(urls.count == 1 ? "Fichier envoyé" : "\(urls.count) fichiers envoyés")
        }
    }

    /// Downloads into a folder the user picks. The names come from
    /// strangers, so nothing on the Mac is ever removed or replaced: a taken
    /// name gets " 2", " 3"…, and each file is quarantined like a browser
    /// download.
    func download(_ selected: [DepotAPI.Entry]) async {
        let files = selected.filter { !$0.isFolder && $0.warning?.hasPrefix("nom") != true }
        guard !files.isEmpty, let destination = Self.chooseDestination() else { return }
        await run {
            let api = try self.need(self.admin)
            let scoped = destination.startAccessingSecurityScopedResource()
            defer { if scoped { destination.stopAccessingSecurityScopedResource() } }
            for entry in files {
                let temporary = try await api.download(entry.path)
                defer { try? FileManager.default.removeItem(at: temporary) }
                let target = try Self.placeDownload(temporary, named: entry.name, in: destination)
                Self.quarantine(target)
            }
            self.flash(files.count == 1 ? "Fichier téléchargé" : "\(files.count) fichiers téléchargés")
        }
    }

    /// A local file name from a stranger's name: one component, not hidden.
    nonisolated static func safeLocalName(_ name: String) -> String {
        var cleaned = name.map { "/:\u{0}".contains($0) ? "_" : String($0) }.joined()
        while cleaned.hasPrefix(".") { cleaned = "_" + cleaned.dropFirst() }
        return cleaned.isEmpty ? "fichier" : cleaned
    }

    /// Moves `file` into `directory` under a free name. Never removes or
    /// replaces anything: the move itself fails if the name was taken in
    /// between, and the next free name is tried.
    nonisolated static func placeDownload(_ file: URL, named name: String, in directory: URL,
                                          fileManager: FileManager = .default) throws -> URL {
        let safe = safeLocalName(name)
        let base = (safe as NSString).deletingPathExtension
        let ext = (safe as NSString).pathExtension
        for index in 1...999 {
            let candidate = index == 1 ? safe : (ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)")
            let target = directory.appendingPathComponent(candidate, isDirectory: false)
            guard target.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL else {
                throw DepotAPI.APIError.unsafePath(name)
            }
            // Not fileExists: it follows links, and a dangling one would be replaced.
            if (try? fileManager.attributesOfItem(atPath: target.path)) != nil { continue }
            do {
                try fileManager.moveItem(at: file, to: target)
                return target
            } catch CocoaError.fileWriteFileExists {
                continue
            }
        }
        throw DepotAPI.APIError.unsafePath(name)
    }

    private static func quarantine(_ url: URL) {
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineAgentNameKey as String: "OpenYoink",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
        ]
        var target = url
        try? target.setResourceValues(values)
    }

    private static func chooseDestination() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Télécharger ici"
        return panel.runModal() == .OK ? panel.url : nil
    }

    // MARK: Plumbing

    private func need(_ api: DepotAPI?) throws -> DepotAPI {
        guard let api else { throw DepotAPI.APIError.unsafePath("adresse du dépôt") }
        return api
    }

    private func run(_ work: @escaping () async throws -> Void) async {
        isLoading = true
        defer { isLoading = false }
        do {
            try await work()
            if isError { message = nil; isError = false }
        } catch {
            flash(error.localizedDescription, error: true)
        }
    }

    func flash(_ text: String, error: Bool = false) {
        message = text
        isError = error
    }
}

// MARK: - Views

struct PartagesView: View {
    @State private var model = PartagesModel()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("", selection: $model.section) {
                    ForEach(PartagesModel.Section.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 420)
                Spacer()
                if model.isLoading { ProgressView().controlSize(.small) }
                Button {
                    Task { await model.reload() }
                } label: { Label("Actualiser", systemImage: "arrow.clockwise") }
                    .keyboardShortcut("r")
            }
            .padding(10)
            if let message = model.message {
                HStack {
                    Image(systemName: model.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(model.isError ? .orange : .green)
                    Text(message).lineLimit(2)
                    Spacer()
                    Button("OK") { model.message = nil }.buttonStyle(.borderless)
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(.quaternary)
            }
            switch model.section {
            case .links: LinksTable(model: model)
            case .files: FilesBrowser(model: model, inbox: false)
            case .inbox: FilesBrowser(model: model, inbox: true)
            }
        }
        .task(id: model.section) { await model.reload() }
    }
}

private struct ExpiryMenu: View {
    let title: String
    let action: (Int) -> Void

    var body: some View {
        Menu(title) {
            ForEach(DepotShareExpiry.allCases) { expiry in
                Button(expiry.title) { action(expiry.minutes) }
            }
        }
    }
}

private struct LinksTable: View {
    let model: PartagesModel
    @State private var selection: Set<String> = []
    @State private var confirm: (title: String, action: () async -> Void)?

    private var selected: [DepotAPI.Share] { model.shares.filter { selection.contains($0.key) } }

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            Table(model.visibleShares, selection: $selection) {
                TableColumn("Nom") { share in
                    Label(share.name, systemImage: share.isFolder ? "folder" : "doc")
                        .opacity(share.isExpired() ? 0.45 : 1)
                        .task { await model.loadSize(share) }
                }
                .width(min: 180, ideal: 260)
                TableColumn("Taille") { share in
                    Text(model.sizes[share.key].map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "…")
                        .monospacedDigit().foregroundStyle(.secondary)
                }
                .width(70)
                TableColumn("Créé le") { share in
                    Text(share.created, format: .dateTime.day().month().year().hour().minute())
                }
                .width(130)
                TableColumn("Expire") { share in
                    Text(Self.expiry(share)).foregroundStyle(share.isExpired() ? .red : .primary)
                }
                .width(120)
                TableColumn("Lien") { share in
                    Text(share.link()).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
                TableColumn("Où") { _ in Text("depot.tranie.org").foregroundStyle(.secondary) }
                    .width(110)
            }
            .contextMenu(forSelectionType: String.self) { keys in
                actions(for: model.shares.filter { keys.contains($0.key) })
            } primaryAction: { keys in
                model.copyLinks(model.shares.filter { keys.contains($0.key) })
            }
            HStack {
                TextField("Filtrer", text: $model.filter).textFieldStyle(.roundedBorder).frame(width: 200)
                Text("\(model.visibleShares.count) liens").foregroundStyle(.secondary)
                Spacer()
                Text("share.tranie.org n'est pas listé (liens gérés par Snapzy et Immich).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(8)
        }
        .confirmationDialog(confirm?.title ?? "", isPresented: Binding(
            get: { confirm != nil }, set: { if !$0 { confirm = nil } })) {
            Button("Confirmer", role: .destructive) {
                let action = confirm?.action
                confirm = nil
                if let action { Task { await action() } }
            }
            Button("Annuler", role: .cancel) { confirm = nil }
        }
    }

    @ViewBuilder
    private func actions(for shares: [DepotAPI.Share]) -> some View {
        if !shares.isEmpty {
            Button("Copier le lien") { model.copyLinks(shares) }
            Button("Ouvrir dans le navigateur") { model.openLinks(shares) }
            ExpiryMenu(title: "Changer la durée") { minutes in Task { await model.setExpiry(shares, minutes: minutes) } }
            ExpiryMenu(title: "Repartager (nouveau lien)") { minutes in Task { await model.reshare(shares, minutes: minutes) } }
            Button("Afficher l'original") { model.revealOriginals(shares) }
                .disabled(!shares.contains(where: model.hasOriginal))
            Divider()
            Button("Révoquer le lien…") {
                confirm = ("Révoquer \(shares.count) lien(s) ? Les fichiers restent sur le serveur.",
                           { await model.revoke(shares) })
            }
            Button("Supprimer du serveur…", role: .destructive) {
                confirm = ("Révoquer \(shares.count) lien(s) et supprimer les fichiers du serveur ? C'est définitif.",
                           { await model.deleteFiles(shares) })
            }
        }
    }

    static func expiry(_ share: DepotAPI.Share) -> String {
        guard let expires = share.expires, !share.isNever() else { return "Jamais" }
        if share.isExpired() { return "Expiré" }
        return expires.formatted(.dateTime.day().month().hour().minute())
    }
}

private struct FilesBrowser: View {
    let model: PartagesModel
    let inbox: Bool
    @State private var selection: Set<String> = []
    @State private var confirm: (title: String, action: () async -> Void)?
    @State private var naming: (title: String, value: String, action: (String) async -> Void)?
    @State private var isTargeted = false

    private var entries: [DepotAPI.Entry] { inbox ? model.inboxEntries : model.entries }
    private var folder: String { inbox ? model.inboxFolder : model.folder }
    private var root: String { inbox ? "/" : "/partages" }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button { go(parent()) } label: { Image(systemName: "chevron.left") }
                    .disabled(folder == root)
                Text(folder == "/" ? "Boîte de dépôt" : folder).font(.callout.monospaced()).lineLimit(1)
                    .truncationMode(.head)
                Spacer()
                if !inbox {
                    Button("Nouveau dossier") {
                        naming = ("Nom du dossier", "", { name in await model.makeFolder(named: name) })
                    }
                }
            }
            .padding(.horizontal, 10).padding(.bottom, 6)
            Table(entries, selection: $selection) {
                TableColumn("Nom") { entry in
                    if let warning = entry.warning {
                        Label(entry.name, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                            .help(warning)
                    } else {
                        Label(entry.name, systemImage: entry.isFolder ? "folder" : "doc")
                    }
                }
                .width(min: 200, ideal: 340)
                TableColumn("Taille") { entry in
                    Text(entry.isFolder ? "—" : ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
                        .monospacedDigit().foregroundStyle(.secondary)
                }
                .width(80)
                TableColumn("Modifié") { entry in
                    Text(entry.modified, format: .dateTime.day().month().year().hour().minute())
                }
                .width(140)
            }
            .contextMenu(forSelectionType: String.self) { paths in
                actions(for: entries.filter { paths.contains($0.path) })
            } primaryAction: { paths in
                if let entry = entries.first(where: { paths.contains($0.path) }), entry.isFolder { go(entry.path) }
            }
            .overlay {
                if isTargeted && !inbox {
                    RoundedRectangle(cornerRadius: 10).stroke(Color.accentColor, lineWidth: 3).padding(4)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $isTargeted) { providers in
                guard !inbox else { return false }
                Task { await model.upload(await Self.urls(from: providers)) }
                return true
            }
            HStack {
                Text("\(entries.count) éléments").foregroundStyle(.secondary)
                Spacer()
                if !inbox { Text("Glissez des fichiers ici pour les envoyer.").font(.caption).foregroundStyle(.secondary) }
            }
            .padding(8)
        }
        .confirmationDialog(confirm?.title ?? "", isPresented: Binding(
            get: { confirm != nil }, set: { if !$0 { confirm = nil } })) {
            Button("Supprimer", role: .destructive) {
                let action = confirm?.action
                confirm = nil
                if let action { Task { await action() } }
            }
            Button("Annuler", role: .cancel) { confirm = nil }
        }
        .sheet(isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            NameSheet(title: naming?.title ?? "", value: naming?.value ?? "") { name in
                let action = naming?.action
                naming = nil
                if let name, let action { Task { await action(name) } }
            }
        }
    }

    @ViewBuilder
    private func actions(for selected: [DepotAPI.Entry]) -> some View {
        if inbox {
            Button("Télécharger…") { Task { await model.download(selected) } }
                .disabled(!selected.contains { !$0.isFolder })
        } else {
            ExpiryMenu(title: "Partager (copier un lien)") { minutes in
                Task { await model.share(selected, minutes: minutes) }
            }
            if selected.count == 1, let entry = selected.first {
                Button("Renommer…") {
                    naming = ("Nouveau nom", entry.name, { name in await model.rename(entry, to: name) })
                }
            }
        }
        Divider()
        Button("Supprimer…", role: .destructive) {
            confirm = ("Supprimer \(selected.count) élément(s) du serveur ? C'est définitif.",
                       { await model.delete(selected, inbox: inbox) })
        }
    }

    private func parent() -> String {
        let parts = folder.split(separator: "/").dropLast()
        let path = "/" + parts.joined(separator: "/")
        return path.count < root.count ? root : path
    }

    private func go(_ path: String) {
        selection = []
        Task { inbox ? await model.openInbox(path) : await model.open(path) }
    }

    private static func urls(from providers: [NSItemProvider]) async -> [URL] {
        var urls: [URL] = []
        for provider in providers {
            if let url = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) as? Data,
               let fileURL = URL(dataRepresentation: url, relativeTo: nil), fileURL.isFileURL {
                urls.append(fileURL)
            }
        }
        return urls
    }
}

private struct NameSheet: View {
    let title: String
    @State var value: String
    let done: (String?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            TextField("", text: $value).frame(width: 280)
            HStack {
                Spacer()
                Button("Annuler") { done(nil) }.keyboardShortcut(.cancelAction)
                Button("OK") { done(value.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!DepotShareClient.isSafeName(value.trimmingCharacters(in: .whitespacesAndNewlines))
                              || value.hasPrefix("."))
            }
        }
        .padding(20)
    }
}
