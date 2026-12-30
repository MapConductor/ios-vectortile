import Foundation
import SQLite3
import XCTest
@testable import MapConductorVectorTile

/**
 `geopackage://` sources: the style rewritten to name tiles cut from the file,
 for the renderer and for a map that draws the style itself, and annotated for
 an offline package so it is rewritten later without the file.

 android-vectortile's `GeoPackageSourcesTest` is the same test.
 */
final class GeoPackageSourcesTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("mc-gpkg-sources-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// A point as a GeoPackage geometry blob: little-endian, srs 4326, no envelope.
    private func point(_ lon: Double, _ lat: Double) -> Data {
        var data = Data([0x47, 0x50, 0, 1])
        withUnsafeBytes(of: Int32(4326).littleEndian) { data.append(contentsOf: $0) }
        data.append(1)
        withUnsafeBytes(of: UInt32(1).littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: lon.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: lat.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        return data
    }

    private func exec(_ db: OpaquePointer?, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "sqlite", code: 1, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
    }

    /// A GeoPackage with one feature table, `spots`: Tokyo Station, with an R-tree.
    private func write(_ url: URL) throws {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw NSError(domain: "sqlite", code: 0) }
        defer { sqlite3_close(db) }
        try exec(db, """
        CREATE TABLE gpkg_spatial_ref_sys (srs_name TEXT NOT NULL, srs_id INTEGER NOT NULL PRIMARY KEY,
          organization TEXT NOT NULL, organization_coordsys_id INTEGER NOT NULL, definition TEXT NOT NULL, description TEXT);
        INSERT INTO gpkg_spatial_ref_sys VALUES ('WGS 84 geodetic', 4326, 'EPSG', 4326, 'GEOGCS["WGS 84"]', NULL);
        CREATE TABLE gpkg_contents (table_name TEXT NOT NULL PRIMARY KEY, data_type TEXT NOT NULL, identifier TEXT UNIQUE,
          description TEXT DEFAULT '', min_x DOUBLE, min_y DOUBLE, max_x DOUBLE, max_y DOUBLE, srs_id INTEGER);
        INSERT INTO gpkg_contents VALUES ('spots', 'features', 'spots', '', 139.7, 35.6, 139.8, 35.7, 4326);
        CREATE TABLE gpkg_geometry_columns (table_name TEXT NOT NULL, column_name TEXT NOT NULL,
          geometry_type_name TEXT NOT NULL, srs_id INTEGER NOT NULL, z TINYINT NOT NULL, m TINYINT NOT NULL);
        INSERT INTO gpkg_geometry_columns VALUES ('spots', 'geom', 'POINT', 4326, 0, 0);
        CREATE TABLE spots (fid INTEGER PRIMARY KEY AUTOINCREMENT, geom BLOB, name TEXT);
        CREATE VIRTUAL TABLE rtree_spots_geom USING rtree(id, minx, maxx, miny, maxy);
        INSERT INTO rtree_spots_geom VALUES (1, 139.7671, 139.7671, 35.6812, 35.6812);
        """)
        var statement: OpaquePointer?
        sqlite3_prepare_v2(db, "INSERT INTO spots (geom, name) VALUES (?, 'Tokyo Station')", -1, &statement, nil)
        let blob = point(139.7671, 35.6812)
        _ = blob.withUnsafeBytes { raw in
            sqlite3_bind_blob(statement, 1, raw.baseAddress, Int32(blob.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        sqlite3_step(statement)
        sqlite3_finalize(statement)
    }

    private func style(_ url: URL) -> String {
        let style: [String: Any] = [
            "version": 8,
            "sources": ["gpkg": ["type": "vector", "url": "geopackage://\(url.path)"]],
            "layers": [
                ["id": "a", "type": "circle", "source": "gpkg", "source-layer": "spots"],
                ["id": "b", "type": "line", "source": "gpkg", "source-layer": "missing"],
            ],
        ]
        let data = try! JSONSerialization.data(withJSONObject: style, options: [.withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    private func source(_ styleJSON: String) throws -> [String: Any] {
        let style = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(styleJSON.utf8)) as? [String: Any])
        let sources = try XCTUnwrap(style["sources"] as? [String: Any])
        return try XCTUnwrap(sources["gpkg"] as? [String: Any])
    }

    private func template(_ styleJSON: String) throws -> String {
        try XCTUnwrap((try source(styleJSON)["tiles"] as? [String])?.first)
    }

    // z16 tile of Tokyo Station, and one far from it.
    private let here = "16/58211/25806"
    private let elsewhere = "16/0/0"

    func testAGeoPackageSourceBecomesTilesCutFromTheFile() throws {
        let file = directory.appendingPathComponent("a.gpkg")
        try write(file)
        let sources = GeoPackageSources(headers: [:])
        defer { sources.close() }
        let rewritten = try source(try sources.rewrite(style(file)))
        XCTAssertNil(rewritten["url"])
        XCTAssertNil(rewritten["mapconductor:geopackage-change"], "the change counter is not left for the map")
        XCTAssertEqual(rewritten["minzoom"] as? Int, 0)
        XCTAssertEqual(rewritten["maxzoom"] as? Int, 18)
        XCTAssertEqual(rewritten["bounds"] as? [Double], [139.7, 35.6, 139.8, 35.7])
        let template = try template(try sources.rewrite(style(file)))
        XCTAssertTrue(template.hasPrefix("mcgeopackage://") && template.hasSuffix("/{z}/{x}/{y}"), template)
        XCTAssertTrue(sources.owns(template))
        XCTAssertNotNil(try sources.tile(template.replacingOccurrences(of: "{z}/{x}/{y}", with: here)))
        XCTAssertNil(try sources.tile(template.replacingOccurrences(of: "{z}/{x}/{y}", with: elsewhere)))
        XCTAssertEqual(
            Set(sources.takeReports()),
            ["the GeoPackage at \(file.path) has no feature table named missing"]
        )
        XCTAssertEqual(sources.takeReports(), [])

        let served = try self.template(try sources.rewrite(style(file), servedBy: "http://127.0.0.1:1/files/r"))
        let token = template.dropFirst("mcgeopackage://".count).prefix { $0 != "/" }
        XCTAssertEqual(served, "http://127.0.0.1:1/files/r/geopackage/\(token)/{z}/{x}/{y}.mvt")
        XCTAssertNotNil(try sources.servedFile("geopackage/\(token)/\(here).mvt"))
        XCTAssertNil(try sources.servedFile("pmtiles/\(token)/\(here).mvt"))
    }

    func testAnAnnotatedStyleIsRewrittenWithoutTheFileAndAWrittenFileGetsNewTiles() throws {
        let file = directory.appendingPathComponent("b.gpkg")
        try write(file)
        let first = GeoPackageSources(headers: [:])
        let annotated = try first.annotate(style(file))
        XCTAssertTrue((try source(annotated)["url"] as? String)?.hasPrefix("geopackage://") ?? false)
        let template = try template(try first.rewrite(style(file)))
        first.close()

        // Gone: an offline device and a remote file look the same from here.
        let moved = directory.appendingPathComponent("moved.gpkg")
        try FileManager.default.moveItem(at: file, to: moved)
        let offline = GeoPackageSources(headers: [:])
        XCTAssertEqual(try self.template(try offline.rewrite(annotated)), template)
        offline.close()
        try FileManager.default.moveItem(at: moved, to: file)

        var db: OpaquePointer?
        sqlite3_open(file.path, &db)
        try exec(db, "UPDATE spots SET name = 'Tokyo'")
        sqlite3_close(db)
        let written = GeoPackageSources(headers: [:])
        defer { written.close() }
        XCTAssertNotEqual(try self.template(try written.rewrite(style(file))), template)
    }

    /// A square polygon around a point as a GeoPackage geometry blob: little-endian, srs 4326, no envelope.
    private func square(_ lon: Double, _ lat: Double, _ d: Double) -> Data {
        let ring = [(lon - d, lat - d), (lon + d, lat - d), (lon + d, lat + d), (lon - d, lat + d), (lon - d, lat - d)]
        var data = Data([0x47, 0x50, 0, 1])
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        withUnsafeBytes(of: Int32(4326).littleEndian) { data.append(contentsOf: $0) }
        data.append(1)
        u32(3)
        u32(1)
        u32(UInt32(ring.count))
        for (x, y) in ring {
            withUnsafeBytes(of: x.bitPattern.littleEndian) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: y.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    /// Adds `zones`, one square about 0.002 degrees across around Tokyo Station, without an R-tree.
    private func addZones(_ url: URL) throws {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw NSError(domain: "sqlite", code: 0) }
        defer { sqlite3_close(db) }
        try exec(db, """
        INSERT INTO gpkg_contents VALUES ('zones', 'features', 'zones', '', 139.766, 35.680, 139.768, 35.682, 4326);
        INSERT INTO gpkg_geometry_columns VALUES ('zones', 'geom', 'POLYGON', 4326, 0, 0);
        CREATE TABLE zones (fid INTEGER PRIMARY KEY AUTOINCREMENT, geom BLOB, title TEXT);
        """)
        var statement: OpaquePointer?
        sqlite3_prepare_v2(db, "INSERT INTO zones (geom, title) VALUES (?, 'Marunouchi')", -1, &statement, nil)
        let blob = square(139.7671, 35.6812, 0.001)
        _ = blob.withUnsafeBytes { raw in
            sqlite3_bind_blob(statement, 1, raw.baseAddress, Int32(blob.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        sqlite3_step(statement)
        sqlite3_finalize(statement)
    }

    private func clickStyle(_ url: URL, spotsVisible: Bool = true) -> String {
        func layer(_ id: String, _ type: String, _ table: String) -> [String: Any] {
            ["id": id, "type": type, "source": "gpkg", "source-layer": table]
        }
        // Spelt as the table is not: names are matched without case.
        var spots = layer("spots", "circle", "SPOTS")
        if !spotsVisible { spots["layout"] = ["visibility": "none"] }
        let style: [String: Any] = [
            "version": 8,
            "sources": [
                "gpkg": ["type": "vector", "url": "geopackage://\(url.path)"],
                "other": ["type": "vector", "tiles": ["https://example.com/{z}/{x}/{y}.mvt"]],
            ],
            "layers": [
                layer("zones-fill", "fill", "zones"),
                layer("zones-line", "line", "zones"),
                ["id": "roads", "type": "line", "source": "other", "source-layer": "spots"],
                spots,
            ],
        ]
        let data = try! JSONSerialization.data(withJSONObject: style, options: [.withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    func testAClickFindsTheTopmostFeatureAmongTheStylesLayers() throws {
        let file = directory.appendingPathComponent("c.gpkg")
        try write(file)
        try addZones(file)
        let z = 16.0
        let px = 360 / (256 * pow(2, z))
        let sources = GeoPackageSources(headers: [:])
        defer { sources.close() }
        _ = try sources.rewrite(clickStyle(file))
        // On the station: the spots layer is drawn last, so on top.
        XCTAssertEqual(
            try sources.featureAt(clickStyle(file), longitude: 139.7671 + 3 * px, latitude: 35.6812, zoom: z),
            VectorTileFeature(sourceLayer: "spots", id: 1, properties: [("name", .text("Tokyo Station"))])
        )
        // Hidden, it is passed over for what is under it.
        XCTAssertEqual(
            try sources.featureAt(clickStyle(file, spotsVisible: false), longitude: 139.7671 + 3 * px, latitude: 35.6812, zoom: z),
            VectorTileFeature(sourceLayer: "zones", id: 1, properties: [("title", .text("Marunouchi"))])
        )
        // Inside the zone, away from the station.
        XCTAssertEqual(
            try sources.featureAt(clickStyle(file), longitude: 139.7671 + 20 * px, latitude: 35.6812, zoom: z)?.sourceLayer,
            "zones"
        )
        // Outside everything.
        XCTAssertNil(try sources.featureAt(clickStyle(file), longitude: 139.77, latitude: 35.69, zoom: z))
        // A style without a GeoPackage has nothing to hit.
        XCTAssertNil(try sources.featureAt(
            style(file).replacingOccurrences(of: "geopackage://", with: "https://"),
            longitude: 139.7671, latitude: 35.6812, zoom: z
        ))
    }
}
