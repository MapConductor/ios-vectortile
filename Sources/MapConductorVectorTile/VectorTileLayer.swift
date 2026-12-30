import CryptoKit
import Foundation
import MapConductorCore
import MapConductorVectorStyle
import SwiftUI
import UIKit

/**
 Draws a MapLibre vector style on any map backend, by rendering it to raster
 tiles on the device and serving them through the SDK's local tile server.

 The backend only ever sees ordinary raster layers, which is what makes this
 work on Google Maps, MapKit, HERE, ArcGIS and the rest -- none of which can
 render a vector style themselves.

 ```swift
 GoogleMapView(state: state) {
     VectorTileLayer(style: "https://example.com/style.json", opacity: 0.9)
 }
 ```

 Two layers are mounted, not one: the ground (geometry, drawn by Metal) and a
 transparent label overlay above it (glyphs, drawn on the CPU). To the map and
 the user they read as one layer. The halves render in parallel, and glyphs
 arriving late refresh only the overlay, never the ground.

 With `asBasemap` on a map that can draw the style itself (MapLibre, Mapbox,
 MapTiler -- anything registering ``VectorStyleSupportKey``), none of the
 above happens: the style is handed to the map as its own style and the map's
 vector renderer draws it (``VectorStyleHandoff``). The style then *replaces*
 the basemap and `opacity` does not apply. Maps without the capability take
 the raster path whatever `asBasemap` says.

 A source may name a PMTiles archive (`"url": "pmtiles://https://…"`) or a
 GeoPackage's feature tables (`"url": "geopackage://https://…"`) on every map.
 With `onClick`, a map click on a GeoPackage feature reports it:

 ```swift
 VectorTileLayer(style: style, onClick: { feature, position in
     selected = (feature.sourceLayer, position)
 })
 ```

 android-vectortile's `VectorTileLayer` and react-vectortile's
 `VectorTileLayer` are the same component.
 */
public struct VectorTileLayer: ViewBasedMapOverlay, Identifiable {
    public let id: String
    private let model: VectorTileLayerModel
    private let key: String
    private let settings: Settings
    /// Read while the map's content is built: the only time the registry is in scope.
    private let direct: VectorStyleSupport?
    private let preference: RasterTilePreference?
    private let onDiagnostics: (([String]) -> Void)?
    private let onOfflineStats: ((OfflinePackage.Stats) -> Void)?
    private let onClick: ((VectorTileFeature, GeoPoint) -> Void)?
    /// The map's clicks and camera, read while the content is built.
    private let clicks: VectorTileLayerModel.ClickSource?

    /// What may change without the tiles changing: pushed onto the mounted layers.
    struct Settings: Equatable {
        let opacity: Double
        let visible: Bool
        let zIndex: Int
        let online: Bool
    }

    /**
     - Parameters:
       - style: a `style.json` URL, fetched once with `headers`, or the
         document's own text. android-vectortile's and react-vectortile's
         `style` take the same.
       - rules: adjustments applied to the style before anything is drawn --
         the same ``StyleRules`` `VectorStyle` takes, so "roads are white" or
         "no buildings" reads the same wherever it is written. A rule that
         hides a role switches the layers off in the document the renderer is
         given, so nothing about them is drawn.
       - tileSize: one tile's side in points. Nil follows the map's own
         preference (``RasterTilePreferenceKey``) and otherwise
         ``VectorTileProvider/defaultTileSize``. An explicit value always wins.
       - zIndex: where the ground sits among the map's raster layers. The
         labels are drawn 1000 above it, so they stay over the ground of the
         layers around it. Not used with `asBasemap` on a map that draws the
         style itself.
       - headers: sent with every source request
       - renderMode: where to rasterise; `.auto` takes Metal and falls back
         to the CPU
       - renderScale: image pixels drawn per style point. Nil follows the
         display's own scale.
       - diskCacheDir: where to keep rendered tiles, glyphs, the sprite and
         source tiles across launches. Nil disables it.
       - onDiagnostics: reasons the style may not render as intended
       - asBasemap: the style is the basemap, not a layer over one
       - offlinePackage: a downloaded package to draw from; what it holds is
         never fetched
       - online: whether the network may be used for what `offlinePackage`
         lacks. Meaningless without a package.
       - onOfflineStats: counts of what the package answered and what it could
         not, on the main thread
       - onClick: told, on the main thread, of the feature a map click hits
         among the style's `geopackage://` sources, and where the map was
         clicked: the style's layers from the top down, a layer with
         `visibility: none` skipped, within
         ``VectorTileFeature/clickTolerancePx`` of a line or a point. The
         click is not taken: the map's `onMapClick` hears it first, as on
         android and the web. A click that hits nothing calls nothing. Only
         the latest click is answered.
     */
    @MainActor
    public init(
        style: String,
        rules: StyleRules = .none,
        tileSize: Int? = nil,
        opacity: Double = 1.0,
        visible: Bool = true,
        zIndex: Int = 0,
        maxZoom: Int = 22,
        headers: [String: String] = [:],
        renderMode: VectorTileProvider.RenderMode = .auto,
        renderScale: Int? = nil,
        diskCacheDir: URL? = nil,
        onDiagnostics: (([String]) -> Void)? = nil,
        asBasemap: Bool = false,
        offlinePackage: OfflinePackage? = nil,
        online: Bool = true,
        onOfflineStats: ((OfflinePackage.Stats) -> Void)? = nil,
        onClick: ((VectorTileFeature, GeoPoint) -> Void)? = nil
    ) {
        let registry = MapServiceRegistryScope.current
        direct = asBasemap ? registry.get(VectorStyleSupportKey.self) : nil
        preference = registry.get(RasterTilePreferenceKey.self)
        let options = VectorTileLayerModel.Options(
            style: style,
            rules: rules,
            tileSize: tileSize,
            maxZoom: maxZoom,
            headers: headers,
            renderMode: renderMode,
            renderScale: renderScale,
            diskCacheDir: diskCacheDir,
            offlinePackage: offlinePackage
        )
        let settings = Settings(
            opacity: min(1.0, max(0.0, opacity)),
            visible: visible,
            zIndex: zIndex,
            online: online
        )
        self.settings = settings
        // The content is rebuilt on every camera frame; the style must not
        // be parsed each time. The same arguments find the same model for as
        // long as a layer showing it is on screen.
        let key = options.key
        model = VectorTileLayerModel.shared(for: key) { VectorTileLayerModel(options: options, settings: settings) }
        self.key = key
        id = model.groupId
        self.onDiagnostics = onDiagnostics
        self.onOfflineStats = onOfflineStats
        self.onClick = onClick
        clicks = onClick == nil ? nil : registry.get(OverlayControllerRegistryKey.self).map { overlays in
            VectorTileLayerModel.ClickSource(overlays: overlays, camera: registry.get(MapCameraPositionKey.self))
        }
    }

    /// Which path the layer takes; a map registers its capabilities as it comes up.
    private var mode: VectorTileLayerModel.Mode {
        if let direct { return .direct(ObjectIdentifier(direct)) }
        return .raster(
            preferredTileSize: preference?.preferredTileSize,
            layoutInDevicePixels: preference?.layoutInDevicePixels ?? false
        )
    }

    public var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                model.retain()
                model.onDiagnostics = onDiagnostics
                model.onOfflineStats = onOfflineStats
                model.onClick = onClick
                model.apply(settings)
                model.start(mode: mode, direct: direct)
                model.listenForClicks(clicks)
            }
            .onDisappear { model.release() }
            .onChange(of: settings) { model.apply($0) }
            .onChange(of: clicks) {
                model.onClick = onClick
                model.listenForClicks($0)
            }
            .onChange(of: mode) { model.start(mode: $0, direct: direct) }
            .id(key)
    }

    public func append(to content: inout MapViewContent) {
        // Always the same four, so the map's list never changes under a
        // handover: the half being replaced keeps its layer while the
        // replacement fills the other, hidden until then. iOS content is a
        // value built by the app's closure, so a layer cannot add or remove
        // entries of its own between rebuilds; Android and web mount the
        // replacement as a new entry instead.
        for state in model.slots { content.rasterLayers.append(RasterLayer(state: state)) }
    }
}

/**
 One `VectorTileLayer` on screen: the provider or the handoff, its routes, and
 the raster layers they are shown through. Shared by the declarations with
 the same arguments, released when the last of them leaves the screen.
 */
@MainActor
final class VectorTileLayerModel {
    struct Options: @unchecked Sendable {
        let style: String
        let rules: StyleRules
        let tileSize: Int?
        let maxZoom: Int
        let headers: [String: String]
        let renderMode: VectorTileProvider.RenderMode
        let renderScale: Int?
        let diskCacheDir: URL?
        let offlinePackage: OfflinePackage?

        /// Content, not identity: the same document has to find the same layer.
        var key: String {
            let headerText = headers.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "&")
            let parts = [
                style, rules.json, tileSize.map(String.init) ?? "-", String(maxZoom), headerText,
                "\(renderMode)", renderScale.map(String.init) ?? "-", diskCacheDir?.path ?? "-",
                offlinePackage?.directory.path ?? "-",
            ]
            let digest = SHA256.hash(data: Data(parts.joined(separator: "\u{0}").utf8))
            return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        }
    }

    enum Mode: Equatable {
        case direct(ObjectIdentifier)
        case raster(preferredTileSize: Int?, layoutInDevicePixels: Bool)
    }

    let groupId: String
    private let options: Options
    private let server = TileServerRegistry.get()

    /// Ground A, ground B, labels A, labels B. One of each pair is showing;
    /// the other is hidden, or briefly showing while it takes over.
    let slots: [RasterLayerState]
    private var activeGround = 0
    private var activeLabels = 2

    private var settings: VectorTileLayer.Settings
    var onDiagnostics: (([String]) -> Void)?
    var onOfflineStats: ((OfflinePackage.Stats) -> Void)?
    var onClick: ((VectorTileFeature, GeoPoint) -> Void)?

    private var users = 0
    private var mode: Mode?
    private var started = 0
    private var provider: VectorTileProvider?
    private var fetcher: OfflinePackage.Fetcher?
    private var handoff: VectorStyleHandoff?
    private var tileSize = VectorTileProvider.defaultTileSize
    private var declaredTileSize = VectorTileProvider.defaultTileSize
    private var credits: [AttributionRule] = []
    private var sourceGeneration = 0
    private var glyphGeneration = 0
    /// Which handover a half last began, so an older one's ending does not hide a newer one.
    private var groundHandover = 0
    private var labelsHandover = 0

    init(options: Options, settings: VectorTileLayer.Settings) {
        let groupId = "vectortile-\(UUID().uuidString)"
        self.groupId = groupId
        self.options = options
        self.settings = settings
        let server = TileServerRegistry.get()
        slots = (0..<4).map { slot in
            let size = VectorTileProvider.defaultTileSize
            return RasterLayerState(
                source: .urlTemplate(
                    template: server.urlTemplate(routeId: "\(groupId)-idle", tileSize: size, cacheKey: "\(slot)"),
                    tileSize: size,
                    scheme: .XYZ
                ),
                opacity: settings.opacity,
                // Nothing to show until the style is parsed.
                visible: false,
                zIndex: slot < 2 ? settings.zIndex : settings.zIndex + Self.labelZOffset,
                id: "\(groupId)-slot\(slot)"
            )
        }
    }

    // MARK: - Sharing

    private static var models: [String: VectorTileLayerModel] = [:]

    static func shared(for key: String, make: () -> VectorTileLayerModel) -> VectorTileLayerModel {
        if let existing = models[key] { return existing }
        let created = make()
        models[key] = created
        return created
    }

    func retain() { users += 1 }

    /// The last layer showing it went: everything it serves is taken down.
    func release() {
        users -= 1
        guard users <= 0 else { return }
        if let key = Self.models.first(where: { $0.value === self })?.key { Self.models.removeValue(forKey: key) }
        stop()
        listenForClicks(nil)
        slots.forEach { $0.visible = false }
    }

    // MARK: - Clicks

    /// Where a layer hears the map's clicks: the map's observers, and its camera for the zoom.
    struct ClickSource: Equatable {
        let overlays: OverlayControllerRegistry
        let camera: MapCameraPositionAccess?

        static func == (a: ClickSource, b: ClickSource) -> Bool {
            a.overlays === b.overlays && a.camera === b.camera
        }
    }

    private var listening: (source: ClickSource, stop: () -> Void)?
    private var clickGeneration = 0

    /// Hears `source`'s map clicks (android-vectortile's and the web's
    /// `addMapClickObserver`), or none when it is nil.
    func listenForClicks(_ source: ClickSource?) {
        if listening?.source == source { return }
        listening?.stop()
        listening = nil
        guard let source else { return }
        let camera = source.camera
        let stop = source.overlays.addMapClickObserver { [weak self] point in
            let zoom = camera?.cameraPosition?.zoom
            DispatchQueue.main.async { self?.featureClick(point, zoom: zoom) }
        }
        listening = (source, stop)
    }

    private func featureClick(_ point: GeoPoint, zoom: Double?) {
        guard onClick != nil, let zoom, let style = styleJson, GeoPackageSources.mayName(style) else { return }
        let lookup: ((Double, Double, Double) throws -> VectorTileFeature?)?
        if let provider {
            lookup = { [provider] in try provider.featureAt(style, longitude: $0, latitude: $1, zoom: $2) }
        } else if let handoff {
            lookup = { [handoff] in try handoff.featureAt(style, longitude: $0, latitude: $1, zoom: $2) }
        } else {
            lookup = nil
        }
        guard let lookup else { return }
        // Only the latest click is answered.
        clickGeneration += 1
        let generation = clickGeneration
        let longitude = point.longitude
        let latitude = point.latitude
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try lookup(longitude, latitude, zoom) }
            DispatchQueue.main.async {
                guard let self, generation == self.clickGeneration else { return }
                switch result {
                case let .success(feature):
                    if let feature { self.onClick?(feature, point) }
                case let .failure(error):
                    self.onDiagnostics?(["the clicked feature could not be read: \(error)"])
                }
            }
        }
    }

    // MARK: - Settings

    func apply(_ next: VectorTileLayer.Settings) {
        let onlineChanged = next.online != settings.online
        settings = next
        for (i, state) in slots.enumerated() {
            state.opacity = next.opacity
            state.zIndex = i < 2 ? next.zIndex : next.zIndex + Self.labelZOffset
        }
        slots[activeGround].visible = next.visible && provider != nil
        slots[activeLabels].visible = next.visible && provider != nil
        if !next.visible {
            slots.forEach { $0.visible = false }
        }
        guard onlineChanged, options.offlinePackage != nil else { return }
        if case .direct = mode {
            // The route names the mode: a map remembers a tile it was told
            // does not exist, so going back online has to change the URLs.
            if let direct = currentDirect { startDirect(direct) }
        } else {
            fetcher?.online = next.online
        }
    }

    // MARK: - Starting

    private weak var currentDirect: VectorStyleSupport?

    /// The style's text: `style` itself, or what was fetched from it.
    private var styleJson: String?

    func start(mode next: Mode, direct: VectorStyleSupport?) {
        guard next != mode else { return }
        stop()
        mode = next
        currentDirect = direct
        if styleJson == nil, Self.isStyleDocument(options.style) { styleJson = options.style }
        guard styleJson != nil else {
            fetchStyle(then: next)
            return
        }
        proceed(next)
    }

    /// Text is the document; anything else is where to fetch it.
    private static func isStyleDocument(_ style: String) -> Bool {
        style.drop { $0.isWhitespace }.hasPrefix("{")
    }

    private func fetchStyle(then next: Mode) {
        let token = started
        let style = options.style
        let headers = options.headers
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let text = URL(string: style)
                .flatMap { VectorTileProvider.get($0, headers: headers, cancellation: nil) }
                .map { String(decoding: $0, as: UTF8.self) }
            DispatchQueue.main.async {
                guard let self, self.started == token else { return }
                guard let text else {
                    self.onDiagnostics?(["style could not be loaded: nothing at \(style)"])
                    return
                }
                self.styleJson = text
                self.proceed(next)
            }
        }
    }

    private func proceed(_ next: Mode) {
        switch next {
        case .direct:
            guard let direct = currentDirect else { return }
            startDirect(direct)
        case let .raster(preferredTileSize, layoutInDevicePixels):
            startRaster(preferredTileSize: preferredTileSize, layoutInDevicePixels: layoutInDevicePixels)
        }
    }

    private func stop() {
        started += 1
        mode = nil
        handoff?.dispose()
        handoff = nil
        server.unregister(routeId: "\(groupId)-geom")
        server.unregister(routeId: "\(groupId)-labels")
        provider?.closeAsync()
        provider = nil
        fetcher = nil
        slots.forEach { $0.visible = false }
    }

    /// The direct path: the style is served as a document and the map draws it.
    private func startDirect(_ support: VectorStyleSupport) {
        handoff?.dispose()
        let online = settings.online
        let created = VectorStyleHandoff(
            styleJSON: styleJson ?? options.style,
            rules: options.rules,
            support: support,
            server: server,
            offlinePackage: options.offlinePackage,
            online: online,
            headers: options.headers,
            sourceCacheDirectory: options.diskCacheDir?.appendingPathComponent("sources"),
            onDiagnostics: { [weak self] in self?.onDiagnostics?($0) }
        )
        handoff = created
        onDiagnostics?(
            created.diagnostics + [
                options.offlinePackage != nil
                    ? "direct: the map reads the package itself (\(online ? "online" : "offline"))"
                    : "direct: the map draws the style itself",
            ]
        )
    }

    private func startRaster(preferredTileSize: Int?, layoutInDevicePixels: Bool) {
        tileSize = options.tileSize ?? preferredTileSize ?? VectorTileProvider.defaultTileSize
        // What the map is told. See `VectorTileRasteriser.declaredTileSize`.
        declaredTileSize = layoutInDevicePixels
            ? Int((Double(tileSize) * UIScreen.main.scale).rounded())
            : tileSize
        let token = started
        if let offlinePackage = options.offlinePackage {
            fetcher = OfflinePackage.Fetcher(
                package: offlinePackage,
                online: settings.online,
                headers: options.headers,
                onStats: { [weak self] stats in
                    DispatchQueue.main.async { self?.onOfflineStats?(stats) }
                }
            )
        }
        let options = options
        let styleJson = styleJson ?? options.style
        let tileSize = tileSize
        let fetcher = fetcher
        // Parsing a real basemap style is not free: off the main thread, and
        // the layer shows nothing until it is ready.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            func build(_ rules: StyleRules) throws -> VectorTileProvider {
                try VectorTileProvider(
                    styleJSON: styleJson,
                    rules: rules,
                    tileSize: tileSize,
                    headers: options.headers,
                    renderMode: options.renderMode,
                    assetCacheDirectory: options.diskCacheDir,
                    renderScale: options.renderScale,
                    offlinePackage: fetcher
                )
            }
            // A bad rule costs the adjustment, never the map: the author's
            // style is drawn as written, as android-vectortile's layer does.
            var notes: [String] = []
            var result = Result { try build(options.rules) }
            if case .failure = result, options.rules != .none {
                let plain = Result { try build(.none) }
                if case .success = plain {
                    if case let .failure(error) = result { notes.append("the rules could not be applied: \(error)") }
                    result = plain
                }
            }
            DispatchQueue.main.async {
                guard let self, self.started == token else {
                    if case let .success(created) = result { created.closeAsync() }
                    return
                }
                if !notes.isEmpty { self.onDiagnostics?(notes) }
                self.finish(result)
            }
        }
    }

    private func finish(_ result: Result<VectorTileProvider, Error>) {
        switch result {
        case let .failure(error):
            onDiagnostics?(["style could not be loaded: \(error)"])
        case let .success(created):
            // Tiles wait for their glyphs and sources, so these fire only for
            // the ones that gave up waiting.
            created.onGlyphsLoaded = { [weak self, weak created] in
                DispatchQueue.main.async {
                    guard let self, let created, self.provider === created else { return }
                    self.glyphGeneration += 1
                    self.handOverLabels()
                }
            }
            created.onSourcesLoaded = { [weak self, weak created] in
                DispatchQueue.main.async {
                    guard let self, let created, self.provider === created else { return }
                    self.sourceGeneration += 1
                    self.glyphGeneration += 1
                    self.handOverGround()
                    self.handOverLabels()
                }
            }
            server.register(routeId: "\(groupId)-geom", provider: created.groundTiles)
            server.register(routeId: "\(groupId)-labels", provider: created.labelTiles)
            provider = created
            credits = created.attributions().map { AttributionRule(attribution: $0) }
            show(slot: activeGround, source: groundSource())
            show(slot: activeLabels, source: labelSource())
            onDiagnostics?(created.diagnostics())
        }
    }

    // MARK: - Handover

    private func show(slot: Int, source: RasterLayerSource) {
        slots[slot].source = source
        slots[slot].visible = settings.visible
    }

    /// Alongside, then the old one goes once the new one's tiles have had
    /// time to arrive -- replacing it in place would leave the map bare.
    private func handOverGround() {
        let next = activeGround == 0 ? 1 : 0
        let previous = activeGround
        show(slot: next, source: groundSource())
        activeGround = next
        groundHandover += 1
        let handover = groundHandover
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.handover) { [weak self] in
            guard let self, self.groundHandover == handover else { return }
            self.slots[previous].visible = false
        }
    }

    private func handOverLabels() {
        let next = activeLabels == 2 ? 3 : 2
        let previous = activeLabels
        show(slot: next, source: labelSource())
        activeLabels = next
        labelsHandover += 1
        let handover = labelsHandover
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.handover) { [weak self] in
            guard let self, self.labelsHandover == handover else { return }
            self.slots[previous].visible = false
        }
    }

    /// Geometry only, drawn by Metal, never invalidated by glyphs.
    private func groundSource() -> RasterLayerSource {
        .urlTemplate(
            template: server.urlTemplate(routeId: "\(groupId)-geom", tileSize: tileSize, cacheKey: "s\(sourceGeneration)"),
            tileSize: declaredTileSize,
            maxZoom: options.maxZoom,
            attributionRules: credits,
            scheme: .XYZ
        )
    }

    /// The transparent overlay the glyphs land on. Both halves carry the
    /// credit, so hiding either one cannot silence it.
    private func labelSource() -> RasterLayerSource {
        .urlTemplate(
            template: server.urlTemplate(routeId: "\(groupId)-labels", tileSize: tileSize, cacheKey: "g\(glyphGeneration)"),
            tileSize: declaredTileSize,
            maxZoom: options.maxZoom,
            attributionRules: credits,
            scheme: .XYZ
        )
    }

    /// How long the layer being replaced stays up. Matches `HANDOVER_MS` in android-vectortile.
    private static let handover: TimeInterval = 0.9

    /// How far above the ground the labels are drawn. Matches `LABEL_Z_OFFSET` in android-vectortile.
    static let labelZOffset = 1000
}
