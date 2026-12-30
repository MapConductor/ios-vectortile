import Foundation

/**
 The sources a style names by a scheme only MapConductor reads --
 `pmtiles://` (``PMTilesSources``) and `geopackage://`
 (``GeoPackageSources``) -- seen as one: each rewrites the style to name tiles
 it answers itself.

 android-vectortile's `StyleArchives` is the same class.
 */
final class StyleArchives: @unchecked Sendable {
    private let pmtiles: PMTilesSources
    private let geoPackages: GeoPackageSources

    init(headers: [String: String]) {
        pmtiles = PMTilesSources(headers: headers)
        geoPackages = GeoPackageSources(headers: headers)
    }

    /// Whether `styleJSON` may name a source read here; cheap, and may say yes wrongly.
    static func mayName(_ styleJSON: String) -> Bool {
        PMTilesSources.mayName(styleJSON) || GeoPackageSources.mayName(styleJSON)
    }

    /// Whether a source's `url` names something read here rather than TileJSON.
    static func isArchiveUrl(_ url: String) -> Bool {
        url.hasPrefix(PMTilesSources.scheme) || url.hasPrefix(GeoPackageSources.scheme)
    }

    /// See ``PMTilesSources/rewrite(_:)``.
    func rewrite(_ styleJSON: String) throws -> String {
        try geoPackages.rewrite(try pmtiles.rewrite(styleJSON))
    }

    /// See ``PMTilesSources/rewrite(_:servedBy:)``.
    func rewrite(_ styleJSON: String, servedBy filesUrl: String) throws -> String {
        try geoPackages.rewrite(try pmtiles.rewrite(styleJSON, servedBy: filesUrl), servedBy: filesUrl)
    }

    /// See ``PMTilesSources/annotate(_:)``.
    func annotate(_ styleJSON: String) throws -> String {
        try geoPackages.annotate(try pmtiles.annotate(styleJSON))
    }

    /// Whether `url` is one of the tiles ``rewrite(_:)`` made.
    func owns(_ url: String) -> Bool {
        pmtiles.owns(url) || geoPackages.owns(url)
    }

    /**
     Whether `url` is read from the device, quickly enough to answer in place.
     Never a GeoPackage tile: cutting one reads and clips every feature in it,
     which is work for a fetch, even from a local file.
     */
    func isLocal(_ url: String) -> Bool {
        pmtiles.isLocal(url)
    }

    /// The tile `url` names; nil when there is none. Throws when it cannot be read now.
    func tile(_ url: String) throws -> Data? {
        geoPackages.owns(url) ? try geoPackages.tile(url) : try pmtiles.tile(url)
    }

    /// Answers a request under the files route ``rewrite(_:servedBy:)`` named; nil for anything else.
    func servedFile(_ relativePath: String) throws -> Data? {
        if let data = try geoPackages.servedFile(relativePath) { return data }
        return try pmtiles.servedFile(relativePath)
    }

    /// See ``GeoPackageSources/featureAt(_:longitude:latitude:zoom:tolerancePx:)``.
    func featureAt(
        _ styleJSON: String,
        longitude: Double,
        latitude: Double,
        zoom: Double,
        tolerancePx: Double = VectorTileFeature.clickTolerancePx
    ) throws -> VectorTileFeature? {
        try geoPackages.featureAt(styleJSON, longitude: longitude, latitude: latitude, zoom: zoom, tolerancePx: tolerancePx)
    }

    /// What a style drew that cannot be shown, since last asked.
    func takeReports() -> [String] {
        geoPackages.takeReports()
    }

    func close() {
        pmtiles.close()
        geoPackages.close()
    }
}
