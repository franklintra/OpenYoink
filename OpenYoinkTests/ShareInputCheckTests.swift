import XCTest
@testable import OpenYoink

/// Fork: what ShareInputCheck lets out to the depot. A Finder alias is a
/// regular file, so it must be refused by its alias flag, at the top and
/// inside a folder.
final class ShareInputCheckTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShareInputCheckTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeFile(_ name: String, in folder: URL? = nil) throws -> URL {
        let url = (folder ?? root).appendingPathComponent(name)
        try Data("%PDF-1.7\n".utf8).write(to: url)
        return url
    }

    private func makeAlias(_ name: String, to target: URL, in folder: URL? = nil) throws -> URL {
        let alias = (folder ?? root).appendingPathComponent(name)
        let data = try target.bookmarkData(options: .suitableForBookmarkFile,
                                           includingResourceValuesForKeys: nil, relativeTo: nil)
        try URL.writeBookmarkData(data, to: alias)
        return alias
    }

    func testPlainFilePasses() throws {
        XCTAssertNil(ShareInputCheck.problem(with: try makeFile("a.pdf")))
    }

    func testFinderAliasIsRefused() throws {
        let target = try makeFile("original.pdf")
        let alias = try makeAlias("copie.pdf", to: target)
        XCTAssertEqual(ShareInputCheck.problem(with: alias), ShareInputCheck.aliasRefusal)
    }

    func testFolderWithFinderAliasIsRefused() throws {
        let target = try makeFile("original.pdf")
        let folder = root.appendingPathComponent("dossier", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = try makeFile("b.pdf", in: folder)
        _ = try makeAlias("lien.pdf", to: target, in: folder)
        XCTAssertEqual(ShareInputCheck.problem(with: folder), "le dossier contient un alias Finder")
    }

    func testSymlinkIsStillRefused() throws {
        let target = try makeFile("original.pdf")
        let link = root.appendingPathComponent("lien.pdf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertNotNil(ShareInputCheck.problem(with: link))
    }
}
