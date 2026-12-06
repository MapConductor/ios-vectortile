import MapConductorCore
import MapConductorPMTiles
import UIKit
import XCTest

@testable import MapConductorVectorTile

/**
 `pmtiles://` sources: how a style names an archive, and that the renderer
 and the files route are answered from it. The archive tests run when
 `PMTILES_FIXTURE` names a directory holding `school.pmtiles` (the same
 fixture ios-pmtiles' tests read).
 */
final class PMTilesSourcesTests: XCTestCase {
    func testLocationOfBothForms() {
        XCTAssertEqual(
            PMTilesSources.location(of: ["type": "vector", "url": "pmtiles://https://example.com/a.pmtiles"]),
            "https://example.com/a.pmtiles"
        )
        XCTAssertEqual(
            PMTilesSources.location(of: ["type": "vector", "tiles": ["pmtiles://https://example.com/a.pmtiles/{z}/{x}/{y}.mvt"]]),
            "https://example.com/a.pmtiles"
        )
        XCTAssertNil(PMTilesSources.location(of: ["type": "vector", "url": "https://example.com/tiles.json"]))
        XCTAssertNil(PMTilesSources.location(of: ["type": "vector", "tiles": ["https://example.com/{z}/{x}/{y}.pbf"]]))
    }

    func testAStyleWithoutArchivesComesBackUnchanged() throws {
        let style = #"{"version":8,"sources":{"a":{"type":"vector","url":"https://example.com/tiles.json"}},"layers":[]}"#
        let sources = PMTilesSources(headers: [:])
        defer { sources.close() }
        XCTAssertEqual(try sources.rewrite(style), style)
    }

    func testRewriteCopiesTheHeaderAndAnswersTiles() throws {
        let archivePath = try fixturePath()
        let sources = PMTilesSources(headers: [:])
        defer { sources.close() }
        let rewritten = try sources.rewrite(style(archivePath))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(rewritten.utf8)) as? [String: Any])
        let source = try XCTUnwrap((object["sources"] as? [String: Any])?["school"] as? [String: Any])
        XCTAssertNil(source["url"])
        XCTAssertEqual(source["minzoom"] as? Int, 0)
        XCTAssertEqual(source["maxzoom"] as? Int, 10)
        XCTAssertEqual((source["bounds"] as? [Double])?.count, 4)
        let template = try XCTUnwrap((source["tiles"] as? [String])?.first)
        XCTAssertTrue(template.hasPrefix("mcpmtiles://"), template)

        let world = template.replacingOccurrences(of: "{z}/{x}/{y}", with: "0/0/0")
        XCTAssertTrue(sources.owns(world))
        XCTAssertTrue(sources.isLocal(world))
        let tile = try XCTUnwrap(try sources.tile(world))
        XCTAssertEqual(tile.first, 0x1A, "plain MVT after decompression")

        let token = String(template.dropFirst("mcpmtiles://".count).prefix { $0 != "/" })
        XCTAssertEqual(try sources.servedFile("pmtiles/\(token)/0/0/0.mvt"), tile)
        XCTAssertNil(try sources.servedFile("something/else.json"))
    }

    func testTheProviderDrawsFromTheArchive() throws {
        let archivePath = try fixturePath()
        let provider = try VectorTileProvider(
            styleJSON: style(archivePath),
            tileSize: 256,
            renderMode: .cpu,
            renderScale: 1
        )
        defer { provider.close() }
        let png = try XCTUnwrap(provider.renderTile(request: TileRequest(x: 0, y: 0, z: 0)))
        let image = try XCTUnwrap(UIImage(data: png)?.cgImage)
        XCTAssertGreaterThan(redPixels(image), 0, "nothing of the archive was drawn")
    }

    func testAnArchiveThatCannotBeOpenedRejectsTheStyle() {
        XCTAssertThrowsError(try VectorTileProvider(styleJSON: style("/nonexistent/missing.pmtiles"))) { error in
            XCTAssertTrue("\(error)".contains("PMTiles"), "\(error)")
        }
    }

    // MARK: -

    private func fixturePath() throws -> String {
        let directory = ProcessInfo.processInfo.environment["PMTILES_FIXTURE"] ?? ""
        let path = (directory as NSString).appendingPathComponent("school.pmtiles")
        try XCTSkipUnless(!directory.isEmpty && FileManager.default.fileExists(atPath: path), "set PMTILES_FIXTURE to run")
        return path
    }

    /// Every layer of the archive in red on white, whatever its geometry.
    private func style(_ archivePath: String) -> String {
        let layer = (try? sourceLayer(archivePath)) ?? "unknown"
        return """
        {
          "version": 8,
          "sources": { "school": { "type": "vector", "url": "pmtiles://\(archivePath)" } },
          "layers": [
            { "id": "bg", "type": "background", "paint": { "background-color": "#ffffff" } },
            { "id": "fill", "type": "fill", "source": "school", "source-layer": "\(layer)",
              "paint": { "fill-color": "#ff0000" } },
            { "id": "line", "type": "line", "source": "school", "source-layer": "\(layer)",
              "paint": { "line-color": "#ff0000", "line-width": 3 } },
            { "id": "circle", "type": "circle", "source": "school", "source-layer": "\(layer)",
              "paint": { "circle-color": "#ff0000", "circle-radius": 4 } }
          ]
        }
        """
    }

    private func sourceLayer(_ archivePath: String) throws -> String? {
        let archive = try PMTilesArchive.open(archivePath)
        defer { archive.close() }
        let metadata = try JSONSerialization.jsonObject(with: Data(try archive.metadata().utf8)) as? [String: Any]
        return ((metadata?["vector_layers"] as? [[String: Any]])?.first?["id"]) as? String
    }

    private func redPixels(_ image: CGImage) -> Int {
        let width = image.width
        let height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return 0 }
        var count = 0
        for i in stride(from: 0, to: pixels.count, by: 4) where pixels[i] > 200 && pixels[i + 1] < 80 && pixels[i + 2] < 80 {
            count += 1
        }
        return count
    }
}
