import Foundation
import Security

/// Fork: copyparty's HTTP API at depot.tranie.org, for the "Partages" window.
///
/// Two accounts, both tailnet-only on the server (`ipr`), both with their
/// password in the keychain (service `depot-share`):
/// - `partage`: its share links and the `/partages` tree (upload, new
///   folder, rename, delete);
/// - `admin`: the inbox, the files people send through the upload links
///   (list, download, delete).
///
/// Every path is built from checked segments (no "", ".", ".." or "/"), sent
/// percent-encoded, and must stay under the account's root; the password
/// goes only in the `PW` header; redirects are never followed.
struct DepotAPI: Sendable {
    enum APIError: Error, LocalizedError, Equatable {
        case missingPassword(String)
        case unsafePath(String)
        case refused(status: Int, message: String)
        case server(status: Int)
        case badResponse(String)

        var errorDescription: String? {
            switch self {
            case .missingPassword(let account):
                "Mot de passe introuvable dans le trousseau (depot-share, \(account))"
            case .unsafePath(let path):
                "Chemin refusé : \(path)"
            case .refused(let status, let message):
                "Le dépôt refuse (\(status)) : \(message)"
            case .server(let status):
                "Le dépôt ne répond pas (\(status))"
            case .badResponse(let text):
                "Réponse inattendue du dépôt : \(text)"
            }
        }
    }

    enum Account: String, Sendable {
        case partage
        case admin

        /// The only part of the server this account may touch.
        var root: String {
            switch self {
            case .partage: "/\(DepotShareClient.volume)"
            case .admin: ""
            }
        }
    }

    let baseURL: URL
    let account: Account
    let session: URLSession
    let password: @Sendable () throws -> String

    init(baseURL: URL, account: Account, session: URLSession = DepotAPI.defaultSession,
         password: (@Sendable () throws -> String)? = nil) {
        self.baseURL = baseURL
        self.account = account
        self.session = session
        self.password = password ?? { try DepotAPI.keychainPassword(account: account.rawValue) }
    }

    static func fromDefaults(account: Account, defaults: UserDefaults = .standard) -> DepotAPI? {
        guard let client = DepotShareClient.fromDefaults(defaults) else { return nil }
        return DepotAPI(baseURL: client.baseURL, account: account)
    }

    static func keychainPassword(account: String) throws -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: DepotShareClient.keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data,
              let password = String(data: data, encoding: .utf8), !password.isEmpty else {
            throw APIError.missingPassword(account)
        }
        return password
    }

    static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.waitsForConnectivity = false
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration)
    }()

    // MARK: - Paths

    /// Splits and checks a server path ("/partages/a/b.txt"). Refuses empty,
    /// ".", ".." and control-character segments, and anything outside the
    /// account's root.
    func checkedSegments(_ path: String) throws -> [String] {
        let segments = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard segments.allSatisfy({ DepotShareClient.isSafeName($0) && !$0.hasPrefix(".") }) else {
            throw APIError.unsafePath(path)
        }
        let root = account.root.split(separator: "/").map(String.init)
        guard segments.starts(with: root) else { throw APIError.unsafePath(path) }
        return segments
    }

    /// `/?<query>`: the account-wide endpoints (shares, share, delete, eshare).
    func rootURL(query: String) throws -> URL {
        var components = URLComponents()
        components.scheme = baseURL.scheme
        components.host = baseURL.host
        components.port = baseURL.port
        components.percentEncodedPath = "/"
        components.percentEncodedQuery = query
        guard let url = components.url else { throw APIError.unsafePath(query) }
        return url
    }

    func url(forPath path: String, directory: Bool = false, query: String? = nil) throws -> URL {
        let segments = try checkedSegments(path)
        var encoded = "/" + segments
            .map { $0.addingPercentEncoding(withAllowedCharacters: DepotShareClient.unreservedASCII) ?? "" }
            .joined(separator: "/")
        if directory && !encoded.hasSuffix("/") { encoded += "/" }
        var components = URLComponents()
        components.scheme = baseURL.scheme
        components.host = baseURL.host
        components.port = baseURL.port
        components.percentEncodedPath = encoded
        components.percentEncodedQuery = query
        guard let url = components.url else { throw APIError.unsafePath(path) }
        return url
    }

    private func request(_ url: URL, method: String = "GET") throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(try password(), forHTTPHeaderField: "PW")
        request.setValue("application/json, text/html;q=0.5", forHTTPHeaderField: "Accept")
        return request
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request, delegate: NoRedirectDelegate.shared)
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse("no HTTP response") }
        switch http.statusCode {
        case 200..<400:
            return data
        case 400..<500:
            let message = String(decoding: data.prefix(300), as: UTF8.self)
                .replacingOccurrences(of: "<pre>", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw APIError.refused(status: http.statusCode, message: message)
        default:
            throw APIError.server(status: http.statusCode)
        }
    }

    // MARK: - Shares

    struct Share: Identifiable, Hashable, Sendable {
        var key: String
        /// The shared folder, or the folder that holds the shared files
        /// ("partages/2026-12-10/abc"), without a leading slash.
        var path: String
        /// The shared file names; empty for a folder share.
        var files: [String]
        /// copyparty's letters: r read, w write, m move, d delete, g get, . dotfiles.
        var permissions: String
        var owner: String
        var created: Date
        /// Nil: no expiry.
        var expires: Date?
        var hasPassword: Bool

        var id: String { key }
        var isFolder: Bool { files.isEmpty }
        var name: String {
            files.count == 1 ? files[0] : (path.split(separator: "/").last.map(String.init) ?? path)
        }
        /// The remote path of the shared item ("/partages/…/file" or "/partages/…/folder").
        var remotePath: String { "/" + path + (files.count == 1 ? "/" + files[0] : "") }
        func isExpired(now: Date = Date()) -> Bool { expires.map { $0 <= now } ?? false }

        func link(site: String = "https://depot.tranie.org", prefix: String = "/envoi/") -> String {
            let encode: (String) -> String = {
                $0.addingPercentEncoding(withAllowedCharacters: DepotShareClient.unreservedASCII) ?? $0
            }
            return site + prefix + key + "/" + (files.count == 1 ? encode(files[0]) : "")
        }
    }

    /// `GET /?shares`: an HTML table (copyparty has no JSON for it). Only the
    /// account's own shares are listed.
    func listShares() async throws -> [Share] {
        let data = try await send(try request(try rootURL(query: "shares")))
        return Self.parseShares(String(decoding: data, as: UTF8.self))
    }

    static func parseShares(_ html: String) -> [Share] {
        guard let body = html.range(of: "<tbody>").map({ html[$0.upperBound...] }) else { return [] }
        var shares: [Share] = []
        for rowText in body.components(separatedBy: "<tr>").dropFirst() {
            let cells = rowText.components(separatedBy: "<td>").dropFirst().map {
                String($0.components(separatedBy: "</td>").first ?? "")
            }
            guard cells.count >= 9 else { continue }
            // Cell 0: two links, the second one's text is the key.
            let keyLinks = matches(cells[0], pattern: #">([0-9A-Za-z_-]+)</a>"#)
            guard let key = keyLinks.last(where: { $0 != "qr" }) else { continue }
            guard let source = matches(cells[3], pattern: #">/([^<]*)</a>"#).first.map(unescape) else { continue }
            let filesCell = cells[5].replacingOccurrences(of: "<div>", with: "")
                .replacingOccurrences(of: "</div>", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let files = filesCell == "---" || filesCell.isEmpty ? [] :
                filesCell.components(separatedBy: "<br />").map { unescape($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            let t0 = Double(cells[7].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            let t1 = Double(cells[8].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            shares.append(Share(
                key: key, path: source, files: files,
                permissions: cells[4].trimmingCharacters(in: .whitespacesAndNewlines),
                owner: unescape(cells[6].trimmingCharacters(in: .whitespacesAndNewlines)),
                created: Date(timeIntervalSince1970: t0),
                expires: t1 > 0 ? Date(timeIntervalSince1970: t1) : nil,
                hasPassword: cells[2].contains("yes")
            ))
        }
        return shares
    }

    /// Revokes a link; the files stay.
    func revokeShare(key: String) async throws {
        try await editShare(key: key, action: "rm")
    }

    /// Moves the expiry by `minutes` (copyparty's own edit; negative to
    /// shorten). An expired link restarts from now.
    func extendShare(key: String, minutes: Int) async throws {
        try await editShare(key: key, action: String(minutes))
    }

    private func editShare(key: String, action: String) async throws {
        guard key.range(of: "^[0-9A-Za-z_-]+$", options: .regularExpression) != nil else {
            throw APIError.unsafePath(key)
        }
        let query = "skey=\(key)&eshare=\(action.addingPercentEncoding(withAllowedCharacters: DepotShareClient.unreservedASCII) ?? "")"
        _ = try await send(try request(try rootURL(query: query), method: "POST"))
    }

    /// Sets a link's lifetime from now (0 = no expiry). copyparty can only
    /// move an expiry, so this revokes the key and makes it again with the
    /// same key: the link the recipients have keeps working.
    func setExpiry(_ share: Share, minutes: Int, now: Date = Date()) async throws {
        if minutes > 0, let expires = share.expires, !share.isExpired(now: now) {
            let delta = Int(((now.timeIntervalSince1970 + Double(minutes) * 60) - expires.timeIntervalSince1970) / 60)
            try await extendShare(key: share.key, minutes: delta)
            return
        }
        try await revokeShare(key: share.key)
        try await createShare(key: share.key, share: share, minutes: minutes)
    }

    /// A new link for the same item (a new key), with its own lifetime.
    func reshare(_ share: Share, minutes: Int) async throws -> String {
        try await createShare(key: DepotShareClient.randomToken(length: 20), share: share, minutes: minutes)
    }

    @discardableResult
    func createShare(key: String, share: Share, minutes: Int) async throws -> String {
        var perms: [String] = []
        if share.permissions.contains("r") { perms.append("read") }
        if share.permissions.contains("g") || perms.isEmpty { perms.append("get") }
        let vps = share.isFolder ? ["/" + share.path + "/"] : share.files.map { "/" + share.path + "/" + $0 }
        for vp in vps { _ = try checkedSegments(vp) }
        var request = try request(try rootURL(query: "share"), method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["k": key, "vp": vps, "pw": "", "exp": minutes > 0 ? String(minutes) : "",
                                   "perms": perms]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let text = String(decoding: try await send(request), as: UTF8.self)
        guard let range = text.range(of: "https://") else { throw APIError.badResponse(String(text.prefix(200))) }
        return String(text[range.lowerBound...].split(whereSeparator: \.isWhitespace).first ?? "")
    }

    // MARK: - Files

    struct Entry: Identifiable, Hashable, Sendable {
        var name: String
        var path: String
        var isFolder: Bool
        var size: Int64
        var modified: Date
        var id: String { path }
    }

    /// `GET <folder>/?ls`: the folder's entries.
    func list(_ folder: String) async throws -> [Entry] {
        let data = try await send(try request(try url(forPath: folder, directory: true, query: "ls")))
        return try Self.parseListing(data, folder: folder)
    }

    static func parseListing(_ data: Data, folder: String) throws -> [Entry] {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw APIError.badResponse("ls")
        }
        let base = folder.hasSuffix("/") ? String(folder.dropLast()) : folder
        func entries(_ key: String, folder isFolder: Bool) -> [Entry] {
            ((json[key] as? [[String: Any]]) ?? []).compactMap { item in
                guard let href = item["href"] as? String else { return nil }
                let raw = href.hasSuffix("/") ? String(href.dropLast()) : href
                let name = raw.removingPercentEncoding ?? raw
                guard DepotShareClient.isSafeName(name), !name.hasPrefix(".") else { return nil }
                return Entry(name: name, path: base + "/" + name, isFolder: isFolder,
                             size: (item["sz"] as? NSNumber)?.int64Value ?? 0,
                             modified: Date(timeIntervalSince1970: (item["ts"] as? NSNumber)?.doubleValue ?? 0))
            }
        }
        return entries("dirs", folder: true) + entries("files", folder: false)
    }

    /// Downloads a file to a private temporary file; the caller moves it.
    func download(_ path: String) async throws -> URL {
        let (temporary, response) = try await session.download(for: try request(try url(forPath: path)),
                                                                delegate: NoRedirectDelegate.shared)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: temporary)
            throw APIError.server(status: (response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        return temporary
    }

    /// `POST /?delete` with the paths: files and folders, recursively.
    func delete(_ paths: [String]) async throws {
        guard !paths.isEmpty else { return }
        // Never the root, nor a dated top folder of /partages.
        let minimumDepth = account == .partage ? 3 : 1
        for path in paths where try checkedSegments(path).count < minimumDepth {
            throw APIError.unsafePath(path)
        }
        var request = try request(try rootURL(query: "delete"), method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let checked = try paths.map { "/" + (try checkedSegments($0)).joined(separator: "/") }
        request.httpBody = try JSONSerialization.data(withJSONObject: checked)
        _ = try await send(request)
    }

    /// Renames in place: `newName` is one segment.
    func rename(_ path: String, to newName: String) async throws {
        let segments = try checkedSegments(path)
        guard DepotShareClient.isSafeName(newName), segments.count > account.root.split(separator: "/").count else {
            throw APIError.unsafePath(newName)
        }
        let destination = "/" + (segments.dropLast() + [newName]).joined(separator: "/")
        _ = try checkedSegments(destination)
        let encoded = destination.split(separator: "/")
            .map { String($0).addingPercentEncoding(withAllowedCharacters: DepotShareClient.unreservedASCII) ?? "" }
            .joined(separator: "/")
        _ = try await send(try request(try url(forPath: path, query: "move=/" + encoded), method: "POST"))
    }

    /// `POST <parent>` with a form `act=mkdir`.
    func makeFolder(in parent: String, name: String) async throws {
        guard DepotShareClient.isSafeName(name) else { throw APIError.unsafePath(name) }
        var request = try request(try url(forPath: parent, directory: true), method: "POST")
        let boundary = "oy" + DepotShareClient.randomToken(length: 16)
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = ""
        for (field, value) in [("act", "mkdir"), ("name", name)] {
            body += "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(field)\"\r\n\r\n\(value)\r\n"
        }
        body += "--\(boundary)--\r\n"
        request.httpBody = Data(body.utf8)
        _ = try await send(request)
    }

    /// Uploads a local file into `folder` (PUT), keeping its name.
    func upload(_ fileURL: URL, into folder: String,
                progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }) async throws -> String {
        _ = try checkedSegments(folder)
        let client = DepotShareClient(baseURL: baseURL, account: account.rawValue)
        let name = fileURL.lastPathComponent.precomposedStringWithCanonicalMapping
        let base = folder.hasSuffix("/") ? folder : folder + "/"
        return try await client.upload(fileURL: fileURL, remoteFolder: base, name: name, progress: progress)
    }

    // MARK: - Helpers

    private static func matches(_ text: String, pattern: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            Range(match.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    static func unescape(_ text: String) -> String {
        var result = text
        for (entity, character) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&#x27;", "'"), ("&amp;", "&")] {
            result = result.replacingOccurrences(of: entity, with: character)
        }
        return result
    }
}

/// Never follow a redirect: the password header must not go elsewhere.
final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = NoRedirectDelegate()

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}
