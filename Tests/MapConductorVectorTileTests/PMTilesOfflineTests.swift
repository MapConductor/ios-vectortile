import MapConductorCore
import MapConductorPMTiles
import XCTest

@testable import MapConductorVectorTile

/**
 `pmtiles://` sources in an offline package: the package keeps the style
 annotated with each archive's range, so it is rewritten later without the
 network, and archive tiles go through the package's online switch. The
 download test runs when `PMTILES_FIXTURE` names a directory holding
 `school.pmtiles`.
 */
final class PMTilesOfflineTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("pmtiles-offline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testAStyleWrittenWithEscapedSlashesStillNamesItsArchive() {
        XCTAssertTrue(PMTilesSources.mayName(#"{"url":"pmtiles:\/\/https:\/\/example.com\/a.pmtiles"}"#))
        XCTAssertTrue(PMTilesSources.mayName(#"{"url":"pmtiles://https://example.com/a.pmtiles"}"#))
        XCTAssertFalse(PMTilesSources.mayName(#"{"url":"https://example.com/tiles.json"}"#))
    }

    /// An annotated style says all the header would: nothing is opened, so
    /// an archive nobody can reach is no obstacle.
    func testAnAnnotatedStyleIsRewrittenWithoutOpeningTheArchive() throws {
        let style = #"""
        {"version":8,"sources":{"a":{"type":"vector","url":"pmtiles:\/\/https:\/\/unreachable.invalid\/a.pmtiles",
        "minzoom":0,"maxzoom":14,"bounds":[11.1,43.7,11.4,43.9]}},"layers":[]}
        """#
        let sources = PMTilesSources(headers: [:])
        defer { sources.close() }
        let rewritten = try sources.rewrite(style)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(rewritten.utf8)) as? [String: Any])
        let source = try XCTUnwrap((object["sources"] as? [String: Any])?["a"] as? [String: Any])
        XCTAssertNil(source["url"])
        XCTAssertEqual(source["maxzoom"] as? Int, 14)
        let template = try XCTUnwrap((source["tiles"] as? [String])?.first)
        XCTAssertTrue(sources.owns(template), template)
        // Annotating it again changes nothing.
        XCTAssertEqual(try sources.annotate(style), style)
    }

    func testAnnotateWritesTheRangeInAndKeepsTheURL() throws {
        let path = try fixturePath()
        let sources = PMTilesSources(headers: [:])
        defer { sources.close() }
        let annotated = try sources.annotate(style(path))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(annotated.utf8)) as? [String: Any])
        let source = try XCTUnwrap((object["sources"] as? [String: Any])?["school"] as? [String: Any])
        XCTAssertEqual(source["url"] as? String, "pmtiles://\(path)")
        XCTAssertNil(source["tiles"])
        XCTAssertEqual(source["minzoom"] as? Int, 0)
        XCTAssertEqual(source["maxzoom"] as? Int, 10)
        XCTAssertEqual((source["bounds"] as? [Double])?.count, 4)
    }

    func testArchiveReadsGoThroughThePackagesOnlineSwitch() throws {
        let package = try emptyPackage()
        let url = try XCTUnwrap(URL(string: "mcpmtiles://0123456789abcdef/1/0/0"))
        var reads = 0
        let offline = OfflinePackage.Fetcher(package: package, online: false)
        XCTAssertThrowsError(try offline.fetch(url) { _ in reads += 1; return Data([1]) }) { error in
            XCTAssertTrue(error is OfflineUnavailableError, "\(error)")
        }
        XCTAssertEqual(reads, 0, "offline, the archive is not read")
        XCTAssertEqual(offline.stats.blocked, 1)

        let online = OfflinePackage.Fetcher(package: package, online: true)
        XCTAssertEqual(try online.fetch(url) { _ in reads += 1; return Data([1]) }, Data([1]))
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(online.stats.networkFetches, 1)
    }

    /// A package of a `pmtiles://` style holds the area's tiles under the
    /// internal URLs, keeps the URL in its style, and draws with no network.
    func testAPackageOfAPMTilesStyleHoldsItsTiles() async throws {
        let path = try fixturePath()
        let directory = folder.appendingPathComponent("package")
        let package = try await OfflinePackageDownloader.download(
            styleJSON: style(path),
            bounds: OfflinePackage.Bounds(south: 34.8, west: 138.5, north: 36.9, east: 140.9),
            minZoom: 0,
            maxZoom: 6,
            directory: directory,
            fetch: { _ in nil }
        )
        XCTAssertGreaterThan(package.manifest.tiles, 0)
        let template = try XCTUnwrap(package.manifest.sources["school"])
        XCTAssertTrue(template.hasPrefix("mcpmtiles://"), template)
        XCTAssertTrue(PMTilesSources.mayName(package.styleJSON))
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(package.styleJSON.utf8)) as? [String: Any])
        let source = try XCTUnwrap((saved["sources"] as? [String: Any])?["school"] as? [String: Any])
        XCTAssertEqual(source["url"] as? String, "pmtiles://\(path)")
        XCTAssertEqual(source["maxzoom"] as? Int, 10)

        // The token is the location's digest, so the same style rewritten
        // later asks for the same URLs the package holds.
        let sources = PMTilesSources(headers: [:])
        defer { sources.close() }
        let rewritten = try sources.rewrite(package.styleJSON)
        XCTAssertTrue(rewritten.contains(String(template.prefix { $0 != "{" })), rewritten)
        let world = template.replacingOccurrences(of: "{z}/{x}/{y}", with: "0/0/0")
        XCTAssertNotNil(package.bytes(for: world))

        // The directly drawn path: a missing package file maps back to the
        // archive.
        XCTAssertEqual(package.upstreamURL(forRelativePath: "tiles/school/0/0/0.mvt"), world)
    }

    // MARK: -

    private func emptyPackage() throws -> OfflinePackage {
        let directory = folder.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try OfflinePackage.create(
            directory: directory,
            manifest: OfflinePackage.Manifest(
                bounds: OfflinePackage.Bounds(south: 0, west: 0, north: 1, east: 1),
                minZoom: 0, maxZoom: 0, styleDigest: "test", createdAt: 0,
                tiles: 0, glyphs: 0, sprites: 0, bytes: 0, sources: [:]
            ),
            index: [:]
        )
    }

    private func fixturePath() throws -> String {
        let directory = ProcessInfo.processInfo.environment["PMTILES_FIXTURE"] ?? ""
        let path = (directory as NSString).appendingPathComponent("school.pmtiles")
        try XCTSkipUnless(!directory.isEmpty && FileManager.default.fileExists(atPath: path), "set PMTILES_FIXTURE to run")
        return path
    }

    private func sourceLayer(_ archivePath: String) -> String {
        guard let archive = try? PMTilesArchive.open(archivePath) else { return "unknown" }
        defer { archive.close() }
        let metadata = (try? archive.metadata()).flatMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
        return ((metadata?["vector_layers"] as? [[String: Any]])?.first?["id"] as? String) ?? "unknown"
    }

    private func style(_ archivePath: String) -> String {
        """
        {
          "version": 8,
          "sources": { "school": { "type": "vector", "url": "pmtiles://\(archivePath)" } },
          "layers": [
            { "id": "bg", "type": "background", "paint": { "background-color": "#ffffff" } },
            { "id": "fill", "type": "fill", "source": "school", "source-layer": "\(sourceLayer(archivePath))",
              "paint": { "fill-color": "#ff0000" } }
          ]
        }
        """
    }
}
