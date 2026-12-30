import Foundation
import MapConductorGeoPackage

/**
 A feature of a vector tile layer that a click hit: the source layer (for a
 GeoPackage, the feature table) it is in, its id and its attributes.

 js-vectortile's and android-vectortile's `VectorTileFeature` are the same.
 */
public struct VectorTileFeature: Equatable, Sendable {
    public let sourceLayer: String
    /// The feature's id: for a GeoPackage, the row's id; nil when it has none.
    public let id: Int64?
    /// The attributes in column order, as `GeoPackageFeature.properties` gives them.
    public let properties: [(name: String, value: GeoPackagePropertyValue)]

    public init(sourceLayer: String, id: Int64?, properties: [(name: String, value: GeoPackagePropertyValue)]) {
        self.sourceLayer = sourceLayer
        self.id = id
        self.properties = properties
    }

    /// The attribute `name`, or nil.
    public subscript(_ name: String) -> GeoPackagePropertyValue? {
        properties.first { $0.name == name }?.value
    }

    public static func == (a: VectorTileFeature, b: VectorTileFeature) -> Bool {
        a.sourceLayer == b.sourceLayer && a.id == b.id && a.properties.map(\.name) == b.properties.map(\.name)
            && a.properties.map(\.value) == b.properties.map(\.value)
    }

    /// How near, in screen pixels, a click has to be to a line or a point to
    /// hit it. js-vectortile's and android-vectortile's
    /// `VECTOR_TILE_CLICK_TOLERANCE_PX`.
    public static let clickTolerancePx: Double = 8
}
