import CryptoKit
import Foundation
import MapConductorPMTiles

/**
 The PMTiles archives a style reads from, and the style rewritten to name
 their tiles.

 A style says `"url": "pmtiles://https://…/file.pmtiles"` -- the form MapLibre
 uses -- or puts `pmtiles://<archive>/{z}/{x}/{y}` in `tiles`. Neither the
 renderer here nor every map that draws a style itself knows that scheme: they
 ask for tiles by URL. So each such source is opened here, its zoom range and
 bounds are copied from the archive's header, and its tiles become a template
 this class answers -- ``internalScheme`` for the renderer (``rewrite(_:)``),
 the local tile server for a map (``rewrite(_:servedBy:)``).

 Archives are kept by location, so a restyle that names the same file reads it
 with the directories already loaded. A location becomes a short token in
 URLs, which keeps slashes and colons out of paths.
 */
final class PMTilesSources: @unchecked Sendable {
    static let scheme = "pmtiles://"
    private static let internalScheme = "mcpmtiles://"
    private static let servedDir = "pmtiles"

    private let headers: [String: String]
    private let lock = NSLock()
    private var archives: [String: PMTilesArchive] = [:]
    private var locations: [String: String] = [:]
    private var closed = false

    init(headers: [String: String]) {
        self.headers = headers
    }

    /// Whether `styleJSON` may name an archive; cheap, and may say yes wrongly.
    /// Only the scheme's name is looked for: a style that has been through a
    /// JSON writer may spell the URL `pmtiles:\/\/`.
    static func mayName(_ styleJSON: String) -> Bool {
        styleJSON.contains("pmtiles:")
    }

    /**
     `styleJSON` with its PMTiles sources read by ``tile(_:)``. Opens archives
     not yet open, which reads their headers: call it off the main thread. The
     style comes back unchanged when it names no archive.

     - Throws: when an archive cannot be opened, or holds images
     */
    func rewrite(_ styleJSON: String) throws -> String {
        try rewrite(styleJSON) { token in "\(Self.internalScheme)\(token)/{z}/{x}/{y}" }
    }

    /// `styleJSON` with its PMTiles sources served under `filesUrl`, for a map
    /// that draws the style itself; ``servedFile(_:)`` answers the requests.
    func rewrite(_ styleJSON: String, servedBy filesUrl: String) throws -> String {
        try rewrite(styleJSON) { token in "\(filesUrl)/\(Self.servedDir)/\(token)/{z}/{x}/{y}.mvt" }
    }

    /**
     `styleJSON` with each PMTiles source's zoom range and bounds written in
     from its archive's header, and the `pmtiles://` URL left as it is.

     What an offline package keeps: a style like this is rewritten later
     without opening the archive, which on a device with no network is the
     difference between a map and an error.
     */
    func annotate(_ styleJSON: String) throws -> String {
        try rewrite(styleJSON, template: nil)
    }

    private func rewrite(_ styleJSON: String, template: ((String) -> String)?) throws -> String {
        guard Self.mayName(styleJSON) else { return styleJSON }
        guard
            var style = try JSONSerialization.jsonObject(with: Data(styleJSON.utf8)) as? [String: Any],
            var sources = style["sources"] as? [String: Any]
        else { return styleJSON }
        var changed = false
        for id in sources.keys.sorted() {
            guard
                var source = sources[id] as? [String: Any],
                source["type"] as? String == "vector",
                let location = Self.location(of: source)
            else { continue }
            let token = token(of: location)
            // The archive is opened -- read -- only for what the style does
            // not already say. A style that says it all (an annotated one)
            // is rewritten without the network.
            if source["minzoom"] == nil || source["maxzoom"] == nil || source["bounds"] == nil {
                let header = try open(token).header
                guard header.tileType == .mvt else {
                    throw PMTilesError("source \"\(id)\" is a \(header.tileType) archive; a vector source needs MVT tiles")
                }
                // The style's own range wins: it may stop short of the archive
                // on purpose. Without one, the archive says what it has, and
                // beyond its deepest zoom its deepest tiles are over-zoomed.
                if source["minzoom"] == nil { source["minzoom"] = header.minZoom }
                if source["maxzoom"] == nil { source["maxzoom"] = header.maxZoom }
                if source["bounds"] == nil {
                    source["bounds"] = [header.minLongitude, header.minLatitude, header.maxLongitude, header.maxLatitude]
                }
                changed = true
            }
            if let template {
                source.removeValue(forKey: "url")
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

    /// Whether `url` is read from the device, quickly enough to answer in place.
    func isLocal(_ url: String) -> Bool {
        guard owns(url) else { return false }
        let token = String(url.dropFirst(Self.internalScheme.count).prefix { $0 != "/" })
        lock.lock()
        let location = locations[token]
        lock.unlock()
        guard let location else { return false }
        return !location.hasPrefix("http://") && !location.hasPrefix("https://")
    }

    /**
     The tile `url` names, decompressed; nil when the archive has none.

     - Throws: when it cannot be read now
     */
    func tile(_ url: String) throws -> Data? {
        try tile(at: String(url.dropFirst(Self.internalScheme.count)))
    }

    /**
     Answers a request under the files route ``rewrite(_:servedBy:)`` named:
     `pmtiles/<token>/<z>/<x>/<y>.mvt`. Nil for anything else, and where the
     archive has no tile.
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
        guard parts.count == 4 else { throw PMTilesError("not a PMTiles tile: \(path)") }
        guard let z = Int(parts[1]), let x = Int(parts[2]), let y = Int(parts[3]) else { return nil }
        return try open(String(parts[0])).getTile(z: z, x: x, y: y)
    }

    private func token(of location: String) -> String {
        let digest = SHA256.hash(data: Data(location.utf8))
        let token = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        lock.lock()
        locations[token] = location
        lock.unlock()
        return token
    }

    private func open(_ token: String) throws -> PMTilesArchive {
        lock.lock()
        if let archive = archives[token] {
            lock.unlock()
            return archive
        }
        let location = locations[token]
        lock.unlock()
        guard let location else { throw PMTilesError("unknown PMTiles archive \(token)") }
        let opened = try PMTilesArchive.open(source: source(for: location))
        lock.lock()
        if closed {
            lock.unlock()
            opened.close()
            throw PMTilesError("PMTiles sources were closed")
        }
        if let raced = archives[token] {
            lock.unlock()
            opened.close()
            return raced
        }
        archives[token] = opened
        lock.unlock()
        return opened
    }

    private func source(for location: String) -> PMTilesByteSource {
        if location.hasPrefix("http://") || location.hasPrefix("https://") {
            return HttpRangeSource(url: location, headers: headers)
        }
        return PMTilesByteSources.of(location)
    }

    func close() {
        lock.lock()
        closed = true
        let open = Array(archives.values)
        archives.removeAll()
        lock.unlock()
        open.forEach { $0.close() }
    }

    /// Where the archive of a vector `source` is, or nil when it is not read from one.
    static func location(of source: [String: Any]) -> String? {
        if let url = source["url"] as? String, url.hasPrefix(scheme) {
            return String(url.dropFirst(scheme.count))
        }
        guard let tiles = source["tiles"] as? [Any], tiles.count == 1,
              var template = tiles.first as? String, template.hasPrefix(scheme)
        else { return nil }
        template.removeFirst(scheme.count)
        for suffix in [".mvt", ".pbf", "/{z}/{x}/{y}"] where template.hasSuffix(suffix) {
            template.removeLast(suffix.count)
        }
        return template
    }
}
