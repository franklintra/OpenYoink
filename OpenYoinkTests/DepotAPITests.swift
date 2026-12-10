import XCTest
@testable import OpenYoink

/// Fork: the copyparty client of the "Partages" window, against a fake
/// server (URLProtocol): request shapes, parsing, and the path checks that
/// must stop a request before it leaves the Mac.
final class DepotAPITests: XCTestCase {
    private final class FakeServer: URLProtocol {
        struct Seen {
            var method: String
            var url: URL
            var password: String?
            var body: Data
        }

        nonisolated(unsafe) static var seen: [Seen] = []
        nonisolated(unsafe) static var reply: (URLRequest) -> (Int, String) = { _ in (200, "") }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            var body = request.httpBody ?? Data()
            if body.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    body.append(buffer, count: count)
                }
                stream.close()
            }
            Self.seen.append(Seen(method: request.httpMethod ?? "GET", url: request.url!,
                                  password: request.value(forHTTPHeaderField: "PW"), body: body))
            let (status, text) = Self.reply(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "text/html"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(text.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private func api(_ account: DepotAPI.Account = .partage) -> DepotAPI {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeServer.self]
        return DepotAPI(baseURL: URL(string: "https://depot.test:3923")!, account: account,
                        session: URLSession(configuration: configuration), password: { "secret" })
    }

    override func setUp() {
        super.setUp()
        FakeServer.seen = []
        FakeServer.reply = { _ in (200, "") }
    }

    static let sharesPage = """
    <html><table id="tab"><thead><tr><th>sharekey</th></tr></thead><tbody>
    <tr>
        <td>
            <a href="https://depot.tranie.org/envoi/fileKey123/?qr">qr</a>
            <a href="/envoi/fileKey123/">fileKey123</a>
        </td>
        <td><a href="#" k="fileKey123">delete</a></td>
        <td>--</td>
        <td><a href="/partages/2026-12-10/abc">/partages/2026-12-10/abc</a></td>
        <td>g</td>
        <td><div>rapport &amp; annexes é.pdf</div></td>
        <td>partage</td>
        <td>1796900000</td>
        <td>1796903600</td>
        <td>60.0</td><td>1.0</td><td></td>
    </tr>
    <tr>
        <td>
            <a href="https://depot.tranie.org/envoi/folderKey9/?qr">qr</a>
            <a href="/envoi/folderKey9/">folderKey9</a>
        </td>
        <td><a href="#" k="folderKey9">delete</a></td>
        <td>--</td>
        <td><a href="/partages/2026-12-10/def/Photos">/partages/2026-12-10/def/Photos</a></td>
        <td>rg</td>
        <td><div>---</div></td>
        <td>partage</td>
        <td>1796900000</td>
        <td>0</td>
        <td>inf</td><td>inf</td><td></td>
    </tr>
    </tbody></table></html>
    """

    func testParsesFileAndFolderShares() {
        let shares = DepotAPI.parseShares(Self.sharesPage)
        XCTAssertEqual(shares.count, 2)
        let file = shares[0]
        XCTAssertEqual(file.key, "fileKey123")
        XCTAssertEqual(file.files, ["rapport & annexes é.pdf"])
        XCTAssertEqual(file.remotePath, "/partages/2026-12-10/abc/rapport & annexes é.pdf")
        XCTAssertEqual(file.expires, Date(timeIntervalSince1970: 1796903600))
        XCTAssertFalse(file.isFolder)
        XCTAssertTrue(file.link().hasPrefix("https://depot.tranie.org/envoi/fileKey123/rapport%20%26%20annexes%20"))
        let folder = shares[1]
        XCTAssertTrue(folder.isFolder)
        XCTAssertNil(folder.expires)
        XCTAssertEqual(folder.name, "Photos")
        XCTAssertEqual(folder.link(), "https://depot.tranie.org/envoi/folderKey9/")
    }

    func testListingDecodesNamesAndDropsDotAndUnsafeEntries() throws {
        let json = """
        {"dirs":[{"href":"sous%20dossier/","sz":96,"ts":1796900000},{"href":".hist/","sz":1,"ts":1}],
         "files":[{"href":"r%C3%A9sum%C3%A9.txt","sz":12,"ts":1796900001},{"href":"..","sz":1,"ts":1},
                  {"href":"a%2Fb","sz":1,"ts":1}]}
        """
        let entries = try DepotAPI.parseListing(Data(json.utf8), folder: "/partages/x")
        XCTAssertEqual(entries.map(\.name), ["sous dossier", "résumé.txt"])
        XCTAssertEqual(entries.map(\.path), ["/partages/x/sous dossier", "/partages/x/résumé.txt"])
        XCTAssertEqual(entries[1].size, 12)
        XCTAssertTrue(entries[0].isFolder)
    }

    func testPathChecksStopTraversalBeforeAnyRequest() async {
        let partage = api()
        for bad in ["/partages/../etc/passwd", "/inbox/file", "/partages/./x", "/partages/.admin/x", "/"] {
            XCTAssertThrowsError(try partage.checkedSegments(bad), bad)
        }
        do {
            _ = try await partage.list("/partages/a/../../w")
            XCTFail("listed a path with ..")
        } catch {}
        do {
            try await partage.delete(["/partages/2026-12-10"])
            XCTFail("deleted a dated top folder")
        } catch {}
        do {
            try await partage.rename("/partages/2026-12-10/a/f.txt", to: "../g.txt")
            XCTFail("renamed out of the folder")
        } catch {}
        do {
            try await api(.admin).delete(["/.admin/dash.js"])
            XCTFail("deleted a dot folder")
        } catch {}
        XCTAssertTrue(FakeServer.seen.isEmpty)
    }

    func testRequestsCarryPasswordHeaderOnly() async throws {
        FakeServer.reply = { _ in (200, Self.sharesPage) }
        let shares = try await api().listShares()
        XCTAssertEqual(shares.count, 2)
        let request = try XCTUnwrap(FakeServer.seen.first)
        XCTAssertEqual(request.password, "secret")
        XCTAssertEqual(request.url.absoluteString, "https://depot.test:3923/?shares")
        XCTAssertFalse(request.url.absoluteString.contains("secret"))
    }

    func testDeleteRenameAndMkdirShapes() async throws {
        let partage = api()
        try await partage.delete(["/partages/2026-12-10/abc/é f.txt"])
        try await partage.rename("/partages/2026-12-10/abc/é f.txt", to: "g h.txt")
        try await partage.makeFolder(in: "/partages/2026-12-10/abc", name: "Nouveau")
        XCTAssertEqual(FakeServer.seen.count, 3)
        let delete = FakeServer.seen[0]
        XCTAssertEqual(delete.method, "POST")
        XCTAssertEqual(delete.url.query, "delete")
        let paths = try JSONSerialization.jsonObject(with: delete.body) as? [String]
        XCTAssertEqual(paths, ["/partages/2026-12-10/abc/é f.txt"])
        let rename = FakeServer.seen[1]
        XCTAssertEqual(rename.url.path, "/partages/2026-12-10/abc/é f.txt")
        XCTAssertEqual(rename.url.query?.removingPercentEncoding, "move=/partages/2026-12-10/abc/g h.txt")
        let mkdir = FakeServer.seen[2]
        let form = String(decoding: mkdir.body, as: UTF8.self)
        XCTAssertTrue(form.contains("name=\"act\"\r\n\r\nmkdir"))
        XCTAssertTrue(form.contains("name=\"name\"\r\n\r\nNouveau"))
    }

    func testSetExpiryNeverRecreatesSameKey() async throws {
        FakeServer.reply = { request in
            request.url?.query == "share"
                ? (200, "created share: https://depot.tranie.org/envoi/fileKey123/x") : (200, "")
        }
        let share = DepotAPI.parseShares(Self.sharesPage)[0]
        try await api().setExpiry(share, minutes: 0, now: Date(timeIntervalSince1970: 1796900100))
        XCTAssertEqual(FakeServer.seen.map { $0.url.query ?? "" }, ["skey=fileKey123&eshare=rm", "share"])
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: FakeServer.seen[1].body) as? [String: Any])
        XCTAssertEqual(body["k"] as? String, "fileKey123")
        XCTAssertEqual(body["exp"] as? String, "")
        XCTAssertEqual(body["perms"] as? [String], ["get"])
        XCTAssertEqual(body["vp"] as? [String], ["/partages/2026-12-10/abc/rapport & annexes é.pdf"])
    }

    func testSetExpiryOnLiveShareMovesIt() async throws {
        let share = DepotAPI.parseShares(Self.sharesPage)[0]
        // Expires at t0+3600; asking for 1 day from t0+600 moves it by 1440-50 minutes.
        try await api().setExpiry(share, minutes: 1440, now: Date(timeIntervalSince1970: 1796900600))
        XCTAssertEqual(FakeServer.seen.map { $0.url.query ?? "" }, ["skey=fileKey123&eshare=1390"])
    }

    func testRefusalSurfacesAsError() async {
        FakeServer.reply = { _ in (403, "<pre>'delete' not allowed for user partage") }
        do {
            try await api().delete(["/partages/2026-12-10/abc/f.txt"])
            XCTFail("expected a refusal")
        } catch let DepotAPI.APIError.refused(status, message) {
            XCTAssertEqual(status, 403)
            XCTAssertTrue(message.contains("not allowed"))
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testShareKeyFromLink() {
        XCTAssertEqual(DepotShareHistory.key(fromLink: "https://depot.tranie.org/envoi/abc123/f.txt"), "abc123")
        XCTAssertEqual(DepotShareHistory.key(fromLink: "https://depot.tranie.org/envoi/abc123/?zip"), "abc123")
        XCTAssertNil(DepotShareHistory.key(fromLink: "https://depot.tranie.org/other/abc"))
    }

    func testTransportPolicy() {
        XCTAssertTrue(DepotShareClient.isAllowedTransport(URL(string: "https://personal-vps.tail2293cd.ts.net:3923")!))
        XCTAssertTrue(DepotShareClient.isAllowedTransport(URL(string: "http://100.91.125.82:13923")!))
        XCTAssertFalse(DepotShareClient.isAllowedTransport(URL(string: "http://depot.tranie.org")!))
        XCTAssertFalse(DepotShareClient.isAllowedTransport(URL(string: "http://192.168.1.2:3923")!))
        XCTAssertFalse(DepotShareClient.isAllowedTransport(URL(string: "https://user:pw@depot.tranie.org")!))
    }
}
