import CryptoKit
import Foundation
import MapConductorGeoPackage

/**
 The GeoPackages a style reads features from, and the style rewritten to name
 their tiles.

 A source names a GeoPackage the way a PMTiles archive is named:

 ```json
 "sources": { "gpkg": { "type": "vector", "url": "geopackage://https://example.com/data.gpkg" } }
 ```

 and every feature table is a source layer, named after the table. Nothing
 reads that scheme -- neither the renderer here nor a map that draws a style
 itself -- so each such source becomes a tile template this class answers by
 cutting the tables into MVT as tiles are asked for
 (`GeoPackageVectorTiles`): ``internalScheme`` for the renderer
 (``rewrite(_:)``), the local tile server for a map
 (``rewrite(_:servedBy:)``). Only the tables the style's layers draw are read.
 The source's zoom range and bounds are filled in from the tables unless the
 style sets them.

 A template is named after the file, the tables the style draws and the
 file's change counter, so a tile kept from before is never served for a file
 that has since been written.

 android-vectortile's `GeoPackageSources` and js-vectortile's
 `serveGeoPackages` are the same.
 */
final class GeoPackageSources: @unchecked Sendable {
    static let scheme = "geopackage://"
    private static let internalScheme = "mcgeopackage://"
    private static let servedDir = "geopackage"
    /// Where ``annotate(_:)`` writes the file's change counter.
    private static let changeKey = "mapconductor:geopackage-change"

    /// What a template's token stands for.
    private final class Served {
        let location: String
        let tables: [String]
        var tiles: GeoPackageVectorTiles?

        init(location: String, tables: [String]) {
            self.location = location
            self.tables = tables
        }
    }

    private let headers: [String: String]
    private let lock = NSLock()
    private var served: [String: Served] = [:]
    private var opened: [String: GeoPackage] = [:]
    private var reports: [String] = []
    private var closed = false

    init(headers: [String: String]) {
        self.headers = headers
    }

    /// Whether `styleJSON` may name a GeoPackage; cheap, and may say yes
    /// wrongly. Only the scheme's name is looked for: a style that has been
    /// through a JSON writer may spell the URL `geopackage:\/\/`.
    static func mayName(_ styleJSON: String) -> Bool {
        styleJSON.contains("geopackage:")
    }

    /**
     `styleJSON` with its GeoPackage sources read by ``tile(_:)``. Opens files
     not yet open, which reads them: call it off the main thread. The style
     comes back unchanged when it names no GeoPackage.

     - Throws: when a GeoPackage cannot be opened
     */
    func rewrite(_ styleJSON: String) throws -> String {
        try rewrite(styleJSON) { token in "\(Self.internalScheme)\(token)/{z}/{x}/{y}" }
    }

    /// `styleJSON` with its GeoPackage sources served under `filesUrl`, for a
    /// map that draws the style itself; ``servedFile(_:)`` answers the requests.
    func rewrite(_ styleJSON: String, servedBy filesUrl: String) throws -> String {
        try rewrite(styleJSON) { token in "\(filesUrl)/\(Self.servedDir)/\(token)/{z}/{x}/{y}.mvt" }
    }

    /**
     `styleJSON` with each GeoPackage source's zoom range, bounds and the
     file's change counter written in, and the `geopackage://` URL left as it
     is: what an offline package keeps, so the style is rewritten later
     without opening the file -- which, for a remote file on a device with no
     network, is the difference between a map and an error.
     */
    func annotate(_ styleJSON: String) throws -> String {
        try rewrite(styleJSON, template: nil)
    }

    /// What a style drew that cannot be shown, since last asked.
    func takeReports() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let out = reports
        reports.removeAll()
        return out
    }

    private func rewrite(_ styleJSON: String, template: ((String) -> String)?) throws -> String {
        guard Self.mayName(styleJSON) else { return styleJSON }
        guard
            var style = try JSONSerialization.jsonObject(with: Data(styleJSON.utf8)) as? [String: Any],
            var sources = style["sources"] as? [String: Any]
        else { return styleJSON }
        let layers = style["layers"] as? [[String: Any]] ?? []
        var changed = false
        for id in sources.keys.sorted() {
            guard
                var source = sources[id] as? [String: Any],
                source["type"] as? String == "vector",
                let url = source["url"] as? String, url.hasPrefix(Self.scheme)
            else { continue }
            let location = String(url.dropFirst(Self.scheme.count))
            var drawn: [String] = []
            for layer in layers where layer["source"] as? String == id {
                if let table = layer["source-layer"] as? String, !drawn.contains(table) { drawn.append(table) }
            }
            // The file is opened only for what the style does not already
            // say. A style that says it all (an annotated one) is rewritten
            // without the network.
            let change: Int64
            if source["minzoom"] != nil, source["maxzoom"] != nil, let known = (source[Self.changeKey] as? NSNumber)?.int64Value {
                change = known
            } else {
                let geoPackage = try open(location)
                let available = try GeoPackageVectorTiles.open(geoPackage, tables: drawn)
                change = geoPackage.database.header.changeCounter
                let missing = available.skipped.map { skipped in
                    geoPackage.geometryColumn(skipped.tableName) == nil
                        ? "the GeoPackage at \(location) has no feature table named \(skipped.tableName)"
                        : "GeoPackage table \(skipped.tableName) cannot be shown: \(skipped.reason)"
                }
                lock.lock()
                reports.append(contentsOf: missing)
                lock.unlock()
                // The style's own range wins: it may stop short of the tables on purpose.
                if source["minzoom"] == nil { source["minzoom"] = available.minZoom }
                if source["maxzoom"] == nil { source["maxzoom"] = available.maxZoom }
                if source["bounds"] == nil, let b = available.bounds {
                    source["bounds"] = [b.west, b.south, b.east, b.north]
                }
                source[Self.changeKey] = change
                changed = true
            }
            if let template {
                // Named after what the style draws, not what the file turned
                // out to have: the same either way an annotated style is
                // rewritten, with the file open or not.
                let token = token(location: location, tables: drawn, change: change)
                source.removeValue(forKey: "url")
                // Not a key a map knows: it is for ``annotate(_:)``'s readers only.
                source.removeValue(forKey: Self.changeKey)
                source["tiles"] = [template(token)]
                changed = true
            }
            sources[id] = source
        }
        guard changed else { return styleJSON }
        style["sources"] = sources
        let data = try JSONSerialization.data(withJSONObject: style, options: [.withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    /// Whether `url` is one of the tiles ``rewrite(_:)`` made.
    func owns(_ url: String) -> Bool {
        url.hasPrefix(Self.internalScheme)
    }

    /**
     The tile `url` names; nil when nothing is there.

     - Throws: when it cannot be read now
     */
    func tile(_ url: String) throws -> Data? {
        try tile(at: String(url.dropFirst(Self.internalScheme.count)))
    }

    /**
     Answers a request under the files route ``rewrite(_:servedBy:)`` named:
     `geopackage/<token>/<z>/<x>/<y>.mvt`. Nil for anything else, and where
     nothing is.
     */
    func servedFile(_ relativePath: String) throws -> Data? {
        let prefix = "\(Self.servedDir)/"
        guard relativePath.hasPrefix(prefix) else { return nil }
        var path = String(relativePath.dropFirst(prefix.count))
        if path.hasSuffix(".mvt") { path.removeLast(4) }
        return try tile(at: path)
    }

    /// `<token>/<z>/<x>/<y>`
    private func tile(at path: String) throws -> Data? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4 else { throw GeoPackageError("not a GeoPackage tile: \(path)") }
        guard let z = Int(parts[1]), let x = Int(parts[2]), let y = Int(parts[3]) else { return nil }
        lock.lock()
        let entry = served[String(parts[0])]
        lock.unlock()
        guard let entry else { throw GeoPackageError("unknown GeoPackage tiles \(parts[0])") }
        let tiles = try tiles(for: entry)
        let bytes = try tiles.tile(z: z, x: x, y: y, layers: entry.tables)
        return bytes.isEmpty ? nil : bytes
    }

    private func tiles(for entry: Served) throws -> GeoPackageVectorTiles {
        lock.lock()
        if let tiles = entry.tiles {
            lock.unlock()
            return tiles
        }
        lock.unlock()
        let opened = try GeoPackageVectorTiles.open(try open(entry.location), tables: entry.tables)
        lock.lock()
        defer { lock.unlock() }
        if let raced = entry.tiles { return raced }
        entry.tiles = opened
        return opened
    }

    private func token(location: String, tables: [String], change: Int64) -> String {
        let key = "\(location)\u{0}\(tables.joined(separator: "\u{0}"))\u{0}\(change)"
        let token = SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        lock.lock()
        if served[token] == nil { served[token] = Served(location: location, tables: tables) }
        lock.unlock()
        return token
    }

    /**
     The feature a click at a point hits among the `geopackage://` sources of
     `styleJSON`: the style's layers from the top (the last drawn) down, each
     feature table once, a layer with `visibility: none` skipped; in a table,
     the last row hit (drawn on top). Nil when nothing is hit.

     Only the R-tree nodes and rows near the point are read, from the same
     opened file the tiles are cut from. Reads block: call it off the main
     thread.

     js-vectortile's `geoPackageFeatureAt` and android-vectortile's
     `GeoPackageSources.featureAt` are the same.

     - Parameter zoom: the camera's zoom
     - Throws: when a file cannot be read now
     */
    func featureAt(
        _ styleJSON: String,
        longitude: Double,
        latitude: Double,
        zoom: Double,
        tolerancePx: Double = VectorTileFeature.clickTolerancePx
    ) throws -> VectorTileFeature? {
        guard
            Self.mayName(styleJSON),
            let style = try JSONSerialization.jsonObject(with: Data(styleJSON.utf8)) as? [String: Any],
            let sources = style["sources"] as? [String: Any]
        else { return nil }
        let layers = style["layers"] as? [[String: Any]] ?? []
        var seen: Set<String> = []
        for layer in layers.reversed() {
            guard let name = layer["source"] as? String, let table = layer["source-layer"] as? String else { continue }
            if (layer["layout"] as? [String: Any])?["visibility"] as? String == "none" { continue }
            guard
                let source = sources[name] as? [String: Any],
                source["type"] as? String == "vector",
                let url = source["url"] as? String, url.hasPrefix(Self.scheme)
            else { continue }
            let location = String(url.dropFirst(Self.scheme.count))
            guard seen.insert("\(location)\u{0}\(table.lowercased())").inserted else { continue }
            guard let featureTable = try featureTable(location, table) else { continue }
            guard let top = try featureTable.featuresAt(
                longitude: longitude, latitude: latitude, zoom: zoom, tolerancePx: tolerancePx
            ).last else { continue }
            return VectorTileFeature(sourceLayer: featureTable.tableName, id: top.id, properties: top.properties)
        }
        return nil
    }

    /// Feature tables opened for ``featureAt(_:longitude:latitude:zoom:tolerancePx:)``,
    /// by location and lower-cased name; nil for one that cannot be shown.
    private var featureTables: [String: GeoPackageFeatureTable?] = [:]

    private func featureTable(_ location: String, _ table: String) throws -> GeoPackageFeatureTable? {
        let key = "\(location)\u{0}\(table.lowercased())"
        lock.lock()
        if let known = featureTables[key] {
            lock.unlock()
            return known
        }
        lock.unlock()
        let geoPackage = try open(location)
        let opened: GeoPackageFeatureTable?
        if geoPackage.geometryColumn(table) == nil {
            opened = nil
        } else {
            do {
                opened = try geoPackage.featureTable(table)
            } catch is GeoPackageError {
                // A table the map cannot show (a projection it cannot draw) has nothing to hit.
                opened = nil
            }
        }
        lock.lock()
        defer { lock.unlock() }
        if let raced = featureTables[key] { return raced }
        featureTables[key] = .some(opened)
        return opened
    }

    private func open(_ location: String) throws -> GeoPackage {
        lock.lock()
        if let geoPackage = opened[location] {
            lock.unlock()
            return geoPackage
        }
        lock.unlock()
        let geoPackage = try GeoPackage.open(location, headers: headers)
        lock.lock()
        defer { lock.unlock() }
        if closed {
            geoPackage.close()
            throw GeoPackageError("GeoPackage sources were closed")
        }
        if let raced = opened[location] {
            geoPackage.close()
            return raced
        }
        opened[location] = geoPackage
        return geoPackage
    }

    func close() {
        lock.lock()
        closed = true
        let all = Array(opened.values)
        opened.removeAll()
        served.removeAll()
        featureTables.removeAll()
        lock.unlock()
        all.forEach { $0.close() }
    }
}
