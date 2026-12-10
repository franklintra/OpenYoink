import Foundation
import Security

/// Fork: talks to copyparty at depot.tranie.org over the tailnet.
///
/// The account (`partage`) can upload to `/partages` and make share links
/// there, and copyparty refuses its password from any address but the
/// tailnet. Each file goes to `/partages/<date>/<random>/<name>`; its link is
/// a copyparty share with the "get" permission only: whoever has the link
/// can download that one file, and nobody can list the folder. A folder goes
/// up as a tree and its share adds "read" inside that folder only, so the
/// link browses it and `?zip` downloads it as one zip.
///
/// The password stays in the keychain and travels only in the `PW` header,
/// never in a URL, the defaults or the log.
struct DepotShareClient: Sendable {
    enum ClientError: Error, LocalizedError {
        /// The keychain has no `depot-share` item for the account.
        case missingPassword
        /// The depot refused the account or the request (4xx). Retrying would
        /// only count wrong passwords toward copyparty's ban, so the queue
        /// pauses instead.
        case refused(status: Int, message: String)
        /// The depot is down or answered with a 5xx; try again later.
        case server(status: Int)
        case badResponse(String)
        case invalidName

        var errorDescription: String? {
            switch self {
            case .missingPassword:
                "No depot-share password in the keychain"
            case .refused(let status, let message):
                "The depot refused the request (\(status)): \(message)"
            case .server(let status):
                "The depot is not available (\(status))"
            case .badResponse(let text):
                "Unexpected answer from the depot: \(text)"
            case .invalidName:
                "The file name cannot be sent"
            }
        }
    }

    static let keychainService = "depot-share"
    static let defaultAccount = "partage"
    /// The VPS's Tailscale Serve for the depot (tailnet only, TLS). It
    /// reaches copyparty from the compose gateway, 172.19.0.1, the only
    /// address where the account works.
    static let defaultBaseURL = URL(string: "https://personal-vps.tail2293cd.ts.net:3923")
    /// Above this many files a folder goes up as one zip that the depot's
    /// hook expands (`.oyexpand.zip`, see copyparty.conf in chezmoi).
    static let treeUploadFileLimit = 500
    static let expandSuffix = ".oyexpand.zip"
    static let volume = "partages"

    let baseURL: URL
    let account: String

    /// The only hosts the password may go to: the VPS's tailnet name.
    static let allowedHosts: Set<String> = ["personal-vps.tail2293cd.ts.net"]

    /// The base URL from the defaults, if it is safe: https to a pinned host
    /// (another port is fine). Anything else falls back to the default.
    static func fromDefaults(_ defaults: UserDefaults = .standard) -> DepotShareClient? {
        let configured = defaults.string(forKey: SettingsKeys.depotShareBaseURL).flatMap(URL.init(string:))
        guard let base = [configured, defaultBaseURL].compactMap({ $0 }).first(where: isAllowedTransport) else {
            return nil
        }
        return DepotShareClient(baseURL: base, account: defaultAccount)
    }

    static func isAllowedTransport(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil else { return false }
        return scheme == "https" && allowedHosts.contains(host)
    }

    /// The default link lifetime: the user's `depotShareExpiryMinutes`, or 7 days.
    static func defaultExpiryMinutes(_ defaults: UserDefaults = .standard) -> Int {
        guard defaults.object(forKey: SettingsKeys.depotShareExpiryMinutes) != nil else {
            return DepotShareExpiry.default.minutes
        }
        return max(0, defaults.integer(forKey: SettingsKeys.depotShareExpiryMinutes))
    }

    func password() throws -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data,
              let password = String(data: data, encoding: .utf8), !password.isEmpty else {
            throw ClientError.missingPassword
        }
        return password
    }

    /// `/partages/2026-12-10/k3x9q2ab/` for a new upload.
    static func newRemoteFolder(now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return "/\(volume)/\(formatter.string(from: now))/\(randomToken(length: 8))/"
    }

    static func randomToken(length: Int) -> String {
        let alphabet = Array("abcdefghijkmnpqrstuvwxyz23456789")
        var generator = SystemRandomNumberGenerator()
        return String((0..<length).map { _ in alphabet[Int(generator.next(upperBound: UInt(alphabet.count)))] })
    }

    /// ASCII unreserved characters only: everything else, including
    /// non-ASCII letters, "?", "#" and "%", is percent-encoded.
    static let unreservedASCII = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// A depot file name: one path segment, no control characters, not "." or "..".
    static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/")
            && !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    private func url(forPath path: String, query: String? = nil) throws -> URL {
        let encoded = path.split(separator: "/", omittingEmptySubsequences: false)
            .map { String($0).addingPercentEncoding(withAllowedCharacters: Self.unreservedASCII) ?? "" }
            .joined(separator: "/")
        var components = URLComponents()
        components.scheme = baseURL.scheme
        components.host = baseURL.host
        components.port = baseURL.port
        components.percentEncodedPath = encoded
        components.percentEncodedQuery = query
        guard let url = components.url else { throw ClientError.invalidName }
        return url
    }

    /// A relative path of safe segments ("a/b/c.txt"): no empty, "." or
    /// ".." segment, no control character.
    static func isSafeRelativePath(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return !parts.isEmpty && parts.allSatisfy { isSafeName(String($0)) }
    }

    /// Uploads `fileURL` with PUT to `remoteFolder` + `name` and returns the
    /// depot path copyparty used (it renames the file if the name is taken).
    /// `name` may hold subfolders ("photos/a.jpg"); copyparty creates them.
    /// `replace` overwrites a file of the same name (the account needs
    /// delete access): the queue sends it, because each job writes into its
    /// own random folder and a retry must not leave "name-<time>" copies.
    /// `timeout` is the idle time allowed while the server is silent; an
    /// expand upload waits for the hook (t600 in copyparty.conf).
    func upload(fileURL: URL, remoteFolder: String, name: String, replace: Bool = false,
                timeout: TimeInterval = 300,
                progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> String {
        guard Self.isSafeRelativePath(name) else { throw ClientError.invalidName }
        let password = try password()
        let target = remoteFolder + name
        var request = URLRequest(url: try url(forPath: target))
        request.httpMethod = "PUT"
        request.setValue(password, forHTTPHeaderField: "PW")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        if replace { request.setValue("1", forHTTPHeaderField: "Replace") }
        request.timeoutInterval = timeout

        let delegate = UploadProgressDelegate(progress: progress)
        // A 5xx gets two quick retries before the job waits for the queue
        // timer: copyparty 1.20 can refuse the first parallel PUTs after a
        // restart with "server HDD is full" while it still reads the free
        // space (chk_df race).
        var (data, response) = try await Self.session.upload(for: request, fromFile: fileURL, delegate: delegate)
        for delay in [3, 10] {
            guard let http = response as? HTTPURLResponse, http.statusCode >= 500 else { break }
            try await Task.sleep(for: .seconds(delay))
            (data, response) = try await Self.session.upload(for: request, fromFile: fileURL, delegate: delegate)
        }
        try Self.check(response, data)
        // copyparty answers 201 with the final URL in Location.
        if let http = response as? HTTPURLResponse,
           let location = http.value(forHTTPHeaderField: "Location"),
           let url = URL(string: location),
           url.path.hasPrefix("/\(Self.volume)/") {
            return url.path
        }
        return target
    }

    /// Makes a share and returns its public URL: "get" only for one file, or
    /// "read" + "get" inside one folder (`isFolder`), never above it.
    /// copyparty enforces the expiry itself: a timer drops expired shares and
    /// a reload never serves them again.
    func makeLink(remotePath: String, expiryMinutes: Int, isFolder: Bool = false,
                  key: String = DepotShareClient.randomToken(length: 20)) async throws -> String {
        let password = try password()
        var request = URLRequest(url: try url(forPath: "/", query: "share"))
        request.httpMethod = "POST"
        request.setValue(password, forHTTPHeaderField: "PW")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 60
        let body: [String: Any] = [
            "k": key,
            "vp": [isFolder ? (remotePath.hasSuffix("/") ? remotePath : remotePath + "/") : remotePath],
            "pw": "",
            "exp": expiryMinutes > 0 ? String(expiryMinutes) : "",
            "perms": isFolder ? ["read", "get"] : ["get"],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await Self.session.data(
            for: request, delegate: UploadProgressDelegate(progress: { _, _ in }))
        try Self.check(response, data)
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        // "created share: https://depot.tranie.org/envoi/<key>/<file>"
        guard let range = text.range(of: "https://"),
              let link = text[range.lowerBound...].split(whereSeparator: \.isWhitespace).first,
              URL(string: String(link)) != nil else {
            throw ClientError.badResponse(String(text.prefix(200)))
        }
        return String(link)
    }

    private static func check(_ response: URLResponse, _ data: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw ClientError.badResponse("no HTTP response")
        }
        switch http.statusCode {
        case 200..<300:
            return
        case 400..<500:
            let message = String(decoding: data.prefix(300), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw ClientError.refused(status: http.statusCode, message: message)
        default:
            throw ClientError.server(status: http.statusCode)
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 24 * 3600
        configuration.waitsForConnectivity = false
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration)
    }()

    /// Errors that mean "try again when the network or the server is
    /// back": connectivity, timeouts and 5xx. A certificate, URL or other
    /// URL error is final.
    static func isTransient(_ error: any Error) -> Bool {
        if case ClientError.server = error { return true }
        guard let urlError = error as? URLError else { return false }
        return transientCodes.contains(urlError.code)
    }

    static let transientCodes: Set<URLError.Code> = [
        .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotConnectToHost,
        .cannotFindHost, .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed,
        .callIsActive, .resourceUnavailable,
    ]

    /// After this many tries a job is set aside with a visible error.
    static let maxAttempts = 30
}

private final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let progress: @Sendable (Int64, Int64) -> Void

    init(progress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.progress = progress
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        progress(totalBytesSent, totalBytesExpectedToSend)
    }

    /// Never follow a redirect: the password header must not go elsewhere.
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}
