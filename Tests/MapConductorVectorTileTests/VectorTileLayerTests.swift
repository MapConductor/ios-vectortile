import MapConductorCore
import XCTest
@testable import MapConductorVectorTile

/**
 What `VectorTileLayer` puts in the map's content before anything is drawn:
 always the same four raster layers (ground and labels, each with a spare for
 handovers), hidden until the style is parsed, and one layer per set of
 arguments however often the content is rebuilt.
 */
@MainActor
final class VectorTileLayerTests: XCTestCase {
    private let style = #"{"version":8,"sources":{},"layers":[]}"#

    func testTheContentHoldsFourHiddenLayersUntilTheStyleIsReady() {
        var content = MapViewContent()
        VectorTileLayer(style: style, zIndex: 3).append(to: &content)
        XCTAssertEqual(content.rasterLayers.count, 4)
        XCTAssertTrue(content.rasterLayers.allSatisfy { !$0.state.visible })
        XCTAssertEqual(content.rasterLayers.map(\.state.zIndex), [3, 3, 1003, 1003], "labels 1000 above the ground")
    }

    func testTheSameArgumentsFindTheSameLayerAndOthersDoNot() {
        let first = VectorTileLayer(style: style)
        let rebuilt = VectorTileLayer(style: style)
        let other = VectorTileLayer(style: style, maxZoom: 18)
        XCTAssertEqual(first.id, rebuilt.id)
        XCTAssertNotEqual(first.id, other.id)
    }
}
