import MapKit
import SwiftUI

/// The four map modes of Apple Maps, mapped to what MapKit exposes.
enum MapMode: String, CaseIterable, Identifiable {
    case explore, driving, transit, satellite

    var id: Self { self }

    var title: String {
        switch self {
        case .explore: "Explore"
        case .driving: "Driving"
        case .transit: "Transit"
        case .satellite: "Satellite"
        }
    }

    var symbol: String {
        switch self {
        case .explore: "map"
        case .driving: "car"
        case .transit: "tram"
        case .satellite: "globe.asia.australia"
        }
    }

    /// `muted`: a layer on the map asks for the base map's muted emphasis, so its
    /// country colours read as themselves instead of mixing with the green land
    /// cover (cn-tw; satellite is left as it is).
    func style(muted: Bool = false) -> MapStyle {
        let emphasis: MapStyle.StandardEmphasis = muted ? .muted : .automatic
        switch self {
        case .explore:
            return .standard(elevation: .realistic, emphasis: emphasis)
        case .driving:
            return .standard(elevation: .realistic, emphasis: emphasis, showsTraffic: true)
        case .transit:
            // MapKit has no transit map style (no transit-line layer like
            // Apple Maps' Transit mode); the closest it offers is limiting
            // points of interest to public-transport stations.
            return .standard(elevation: .realistic, emphasis: emphasis, pointsOfInterest: .including([.publicTransport]))
        case .satellite:
            return .hybrid(elevation: .realistic)
        }
    }
}

extension TravelMode {
    var title: String {
        switch self {
        case .walk: "步行"
        case .bike: "骑车"
        case .transit: "公共交通"
        }
    }

    var symbol: String {
        switch self {
        case .walk: "figure.walk"
        case .bike: "bicycle"
        case .transit: "tram"
        }
    }

    /// System green for walking, system blue for cycling, system purple for transit.
    var color: Color {
        switch self {
        case .walk: .green
        case .bike: .blue
        case .transit: .purple
        }
    }

    /// Transit runs the bundled eta helpers with Process, so it is Mac only.
    var isAvailable: Bool {
        #if os(macOS)
        true
        #else
        costing != nil
        #endif
    }

    var hint: String {
        "点地图任意一点，看\(title) \(limitMinutes) 分钟能到哪"
    }

    /// Composite opacity of the area just inside each ring (innermost
    /// first), before stacking. Walking and cycling fade linearly by ring
    /// from 0.45 at the point to 0.12 at the edge. Transit is one solid
    /// 0.5 up to 20 minutes, then fades by ring (25, 30, 35) to 0.12.
    func fade(for rings: [IsochroneRing]) -> [Double] {
        let inner = 0.45, outer = 0.12
        switch self {
        case .walk, .bike:
            let count = rings.count
            return (0 ..< count).map { k in
                count == 1 ? inner : inner - (inner - outer) * Double(k) / Double(count - 1)
            }
        case .transit:
            let solid = 20.0, limit = Double(limitMinutes), near = 0.5, far = 0.12
            return rings.map { ring in
                // The band just inside ring m takes the value at m.
                let m = min(Double(ring.minutes), limit)
                return m <= solid ? near : near - (near - far) * (m - solid) / (limit - solid)
            }
        }
    }

    /// Outline of a ring. Walking and cycling outline every ring. Transit:
    /// a solid edge at 35 minutes, a thin dashed one at 20 (where the solid
    /// colour ends), and a thin faint line at 25 and 30 between the bands.
    func ringStroke(minutes: Int) -> RingStroke? {
        switch self {
        case .walk, .bike:
            return RingStroke(opacity: 0.35, width: 1, dash: [])
        case .transit:
            if minutes == limitMinutes { return RingStroke(opacity: 0.9, width: 1.5, dash: []) }
            if minutes == 20 { return RingStroke(opacity: 0.6, width: 1, dash: [4, 3]) }
            return RingStroke(opacity: 0.4, width: 0.75, dash: [])
        }
    }
}

struct RingStroke {
    let opacity: Double
    let width: CGFloat
    let dash: [CGFloat]
}

/// One filled polygon of the isochrone overlay, ready to draw.
private struct RingShape: Identifiable {
    let id: String
    let polygon: MKPolygon
    let color: Color
    let opacity: Double
    let stroke: RingStroke?
}

/// Full-screen Apple map, Explore style by default. With `.realistic`
/// elevation the map becomes a 3D globe when zoomed all the way out.
/// Clicking the map draws walking or cycling reach from that point as
/// nested rings, darkest near the point and fading outwards.
struct ContentView: View {
    /// Initial camera: central Osaka.
    private static let osaka = CLLocationCoordinate2D(latitude: 34.69, longitude: 135.50)

    @State private var position: MapCameraPosition = .region(
        MKCoordinateRegion(
            center: ContentView.osaka,
            span: MKCoordinateSpan(latitudeDelta: 0.3, longitudeDelta: 0.3)
        )
    )
    @State private var mode: MapMode = .explore
    @State private var travel: TravelMode = .walk
    @State private var origin: CLLocationCoordinate2D?
    @State private var shapes: [RingShape] = []
    @State private var isLoading = false
    @State private var errorText: String?
    @State private var fetchTask: Task<Void, Never>?
    /// Mode and point of the request in flight, so the same request is not
    /// started twice (each transit request costs hundreds of Apple queries).
    @State private var fetchKey: String?
    /// True until the request has fully finished, including transit's
    /// background refinement after the first draw.
    @State private var isFetching = false
    #if DEBUG
    @State private var lastTransitReach: TransitReach?
    #endif
    @State private var mapGeneration = 0
    @State private var layerStore = LayerStore.shared
    @State private var showLayers = false
    /// The map's region after the last pan or zoom, so switching on a layer
    /// that is off screen (Urumqi while looking at Osaka) can move to it.
    @State private var visibleRegion: MKCoordinateRegion?
    @State private var launchedWithoutDisplay = false

    var body: some View {
        MapReader { proxy in
            Map(position: $position) {
                // Computed map layers, under the tap-to-reach rings, in index
                // order (each layer's parts stack as exported).
                ForEach(layerStore.visibleShapes) { shape in
                    MapPolygon(shape.polygon)
                        .foregroundStyle(shape.fill.opacity(shape.fillOpacity))
                        // Round joins: the default miter join shoots spikes out of narrow bays.
                        .stroke(shape.stroke.opacity(shape.strokeOpacity),
                                style: StrokeStyle(lineWidth: shape.lineWidth, lineCap: .round, lineJoin: .round, dash: shape.dash))
                        .mapOverlayLevel(level: .aboveRoads)
                }
                ForEach(layerStore.visibleLines) { line in
                    MapPolyline(line.polyline)
                        .stroke(line.stroke.opacity(line.strokeOpacity),
                                style: StrokeStyle(lineWidth: line.lineWidth, lineCap: .round, lineJoin: .round, dash: line.dash))
                        .mapOverlayLevel(level: .aboveRoads)
                }
                ForEach(layerStore.visiblePoints) { point in
                    switch point.kind {
                    case .home:
                        Marker(point.name, systemImage: "house.fill", coordinate: point.coordinate)
                            .tint(point.color)
                    case .seat:
                        // A capital or county seat: a dot where it is, the division's name under it
                        // as a map title (MapKit hides titles that would overlap and shows them
                        // again closer in).
                        Annotation(point.name, coordinate: point.coordinate, anchor: .center) {
                            Circle()
                                .fill(point.color)
                                .stroke(.white, lineWidth: 1.5)
                                .frame(width: 8, height: 8)
                        }
                    case .area:
                        Annotation(point.name, coordinate: point.coordinate, anchor: .center) {
                            Text(point.name)
                                .font(.caption2)
                                .foregroundStyle(point.color)
                        }
                        .annotationTitles(.hidden)
                    }
                }
                // Outer rings first so inner ones stack on top.
                ForEach(shapes) { shape in
                    MapPolygon(shape.polygon)
                        .foregroundStyle(shape.color.opacity(shape.opacity))
                        .stroke(
                            shape.color.opacity(shape.stroke?.opacity ?? 0),
                            style: StrokeStyle(lineWidth: shape.stroke?.width ?? 0, dash: shape.stroke?.dash ?? [])
                        )
                        // Above roads, below labels, so street names stay readable.
                        .mapOverlayLevel(level: .aboveRoads)
                }
                if let origin {
                    Marker("出发点", systemImage: travel.symbol, coordinate: origin)
                        .tint(travel.color)
                }
            }
            .mapStyle(mode.style(muted: layerStore.wantsMutedBase))
            .onMapCameraChange(frequency: .onEnd) { context in
                visibleRegion = context.region
            }
            .onTapGesture { location in
                if let coordinate = proxy.convert(location, from: .local) {
                    origin = coordinate
                    startFetch()
                }
            }
        }
        // A new id builds a fresh map view (see rebuildMapIfLaunchedHeadless, and
        // LayerStore.revision: an updated layer is only drawn in its new style by a new map).
        .id(mapGeneration)
        .onChange(of: layerStore.revision) {
            if let visibleRegion { position = .region(visibleRegion) }
            mapGeneration += 1
        }
        .ignoresSafeArea()
        .overlay(alignment: .topTrailing) {
            VStack(spacing: 10) {
                mapModeMenu
                layersButton
            }
            .padding()
        }
        .overlay(alignment: .bottom) {
            statusLabel
                .padding(.bottom, 24)
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("出行方式", selection: travelSelection) {
                    ForEach(TravelMode.allCases) { mode in
                        Label(mode.title, systemImage: mode.symbol)
                            .tag(mode)
                            .selectionDisabled(!mode.isAvailable)
                    }
                }
                .pickerStyle(.segmented)
                .labelStyle(.titleAndIcon)
            }
        }
        .onChange(of: travel) {
            if origin != nil { startFetch() }
        }
        .task { await layerStore.start() }
        #if os(macOS)
        // Sign the transit helpers' identifiers in the background now, so the
        // first transit tap never waits for codesign.
        .task(priority: .utility) { _ = await TransitReachService.shared.prewarm() }
        .onAppear { launchedWithoutDisplay = Self.activeDisplayCount() == 0 }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidWakeNotification)) { _ in
            rebuildMapIfLaunchedHeadless()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            rebuildMapIfLaunchedHeadless()
        }
        #endif
        #if DEBUG
        .task {
            applyCameraArgument()
            // -showLayers YES: open the layer panel at launch (screenshots).
            if UserDefaults.standard.bool(forKey: "showLayers") {
                try? await Task.sleep(for: .seconds(1))
                showLayers = true
            }
        }
        .task { await runProbeIfRequested() }
        #endif
    }

    private var mapModeMenu: some View {
        Menu {
            Picker("Map Mode", selection: $mode) {
                ForEach(MapMode.allCases) { mode in
                    Label(mode.title, systemImage: mode.symbol).tag(mode)
                }
            }
        } label: {
            Image(systemName: mode.symbol)
                .font(.title3)
                .frame(width: 44, height: 44)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityLabel("Map Mode")
    }

    private var layersButton: some View {
        Button {
            showLayers.toggle()
        } label: {
            Image(systemName: "square.3.layers.3d")
                .font(.title3)
                .frame(width: 44, height: 44)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("图层")
        .popover(isPresented: $showLayers, arrowEdge: .trailing) {
            LayerPanel(store: layerStore) { layer in
                showIfOffScreen(layer)
            }
            #if os(macOS)
            .frame(width: 440, height: 560)
            #else
            .presentationDetents([.medium, .large])
            .presentationCompactAdaptation(.sheet)
            #endif
        }
    }

    /// Moves the map to a layer just switched on when none of it is in view.
    private func showIfOffScreen(_ layer: MapLayer) {
        let r = layer.region
        if let v = visibleRegion,
           abs(v.center.latitude - r.center.latitude) < (v.span.latitudeDelta + r.span.latitudeDelta) / 2,
           abs(v.center.longitude - r.center.longitude) < (v.span.longitudeDelta + r.span.longitudeDelta) / 2 {
            return
        }
        withAnimation { position = .region(r) }
    }

    #if os(macOS)
    private static func activeDisplayCount() -> UInt32 {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        return count
    }

    /// Launched while the Mac's display was asleep (no active display),
    /// MapKit fails to create its display link ("CVDisplayLinkCreateWithCGDisplays
    /// error -6661 due to invalid display count (0)") and the map stays a
    /// blank placeholder even after the display wakes. Once a display is
    /// back, replace the map view with a new one; overlays and camera are
    /// SwiftUI state and carry over.
    private func rebuildMapIfLaunchedHeadless() {
        guard launchedWithoutDisplay, Self.activeDisplayCount() > 0 else { return }
        launchedWithoutDisplay = false
        mapGeneration += 1
    }
    #endif

    /// Ignores selecting a mode that is not wired up yet, even if the
    /// segmented control lets the click through.
    private var travelSelection: Binding<TravelMode> {
        Binding(
            get: { travel },
            set: { if $0.isAvailable { travel = $0 } }
        )
    }

    @ViewBuilder
    private var statusLabel: some View {
        Group {
            if isLoading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在计算\(travel.title)范围…")
                }
            } else if let errorText {
                Label(errorText, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            } else if origin == nil {
                Text(travel.hint)
            }
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .opacity(isLoading || errorText != nil || origin == nil ? 1 : 0)
    }

    /// Cancels any request still in flight and fetches rings for the
    /// current origin and travel mode.
    private func startFetch() {
        guard let origin else { return }
        let mode = travel
        let point = GeoPoint(latitude: origin.latitude, longitude: origin.longitude)
        let rounded = IsochroneService.rounded(point)
        let key = "\(mode.rawValue) \(rounded.latitude),\(rounded.longitude)"
        if isFetching, key == fetchKey { return }
        fetchTask?.cancel()
        fetchKey = key
        errorText = nil
        isLoading = true
        isFetching = true
        fetchTask = Task {
            do {
                var warning: String?
                let rings: [IsochroneRing]
                if mode == .transit {
                    #if os(macOS)
                    // Draw the coarse grid right away; the refined edges replace it.
                    let reach = try await TransitReachService.shared.reach(from: point) { rings in
                        await MainActor.run {
                            guard !Task.isCancelled else { return }
                            shapes = Self.shapes(for: rings, mode: mode)
                            isLoading = false
                        }
                    }
                    rings = reach.rings
                    warning = reach.warning
                    #if DEBUG
                    lastTransitReach = reach
                    #endif
                    #else
                    rings = []
                    #endif
                } else {
                    rings = try await IsochroneService.shared.rings(for: mode, from: point)
                }
                try Task.checkCancellation()
                shapes = Self.shapes(for: rings, mode: mode)
                errorText = warning
                isLoading = false
                isFetching = false
            } catch is CancellationError {
                // A newer tap replaced this request; it owns the UI state.
            } catch {
                shapes = []
                errorText = (error as? LocalizedError)?.errorDescription ?? "路线服务连不上，稍后再点一次"
                isLoading = false
                isFetching = false
            }
        }
    }

    /// Converts rings (innermost first) into polygons ordered outermost
    /// first. The rings overlap, so each ring's own opacity is chosen so the
    /// stacked result matches the mode's fade: a_k = 1 - (1 - t_k) / (1 - t_{k+1}).
    private static func shapes(for rings: [IsochroneRing], mode: TravelMode) -> [RingShape] {
        let target = mode.fade(for: rings)
        let count = rings.count
        var result: [RingShape] = []
        for (k, ring) in rings.enumerated().reversed() {
            let below = k + 1 < count ? target[k + 1] : 0
            let opacity = 1 - (1 - target[k]) / (1 - below)
            for (i, polygon) in ring.polygons.enumerated() {
                result.append(RingShape(
                    id: "\(ring.minutes)-\(i)", polygon: mkPolygon(polygon),
                    color: mode.color, opacity: opacity, stroke: mode.ringStroke(minutes: ring.minutes)
                ))
            }
        }
        return result
    }

    private static func mkPolygon(_ polygon: IsochronePolygon) -> MKPolygon {
        func coords(_ ring: [GeoPoint]) -> [CLLocationCoordinate2D] {
            ring.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
        }
        let holes = polygon.holes.map { hole in
            let c = coords(hole)
            return MKPolygon(coordinates: c, count: c.count)
        }
        let c = coords(polygon.exterior)
        return MKPolygon(coordinates: c, count: c.count, interiorPolygons: holes)
    }

    #if DEBUG
    /// `-camera lat,lon,spanDegrees`: start the map there (screenshots).
    /// Other DEBUG switches: `-layersOn id,id` (LayerStore), `-layersKeepGcj YES` (LayerGeometry).
    private func applyCameraArgument() {
        guard let text = UserDefaults.standard.string(forKey: "camera") else { return }
        let v = text.split(separator: ",").compactMap { Double($0) }
        guard v.count == 3 else { return }
        position = .region(MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: v[0], longitude: v[1]),
            span: MKCoordinateSpan(latitudeDelta: v[2], longitudeDelta: v[2])
        ))
    }

    /// `Chizu -probe`: fetches walking then cycling rings at the Osaka
    /// default center, as if the user clicked there, so a run from the
    /// command line leaves per-ring evidence in the unified log
    /// (subsystem com.herclyon.chizu, category isochrone).
    ///
    /// `Chizu -probe transit <lat,lon>`: clicks that point in transit mode
    /// and prints the query counts of both rounds, the total time and each
    /// ring's vertex count to stdout (run the binary inside Chizu.app
    /// directly to see it). Costs up to one minute of the helper pool
    /// (identifiers x 50 Apple queries).
    ///
    /// Options after the point: `-at <ISO 8601>` fixes the departure time
    /// (default: now), so runs can be compared; `-points <file>` (one
    /// "lat lon" per line) prints the contoured field's minutes at each point,
    /// for checking the map against directly queried times; `-dump <file>`
    /// writes every answered main-grid node ("x y minutes"); `-breakBatch
    /// skip|drop` makes batching fail in the helpers, to test the fallback;
    /// `-repeat` taps the same point a second time and prints how long that
    /// took (a cache hit).
    private func runProbeIfRequested() async {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-probe") else { return }
        #if os(macOS)
        if args.count > i + 2, args[i + 1] == "transit" {
            let parts = args[i + 2].split(separator: ",").compactMap { Double($0) }
            guard parts.count == 2 else { print("probe: expected -probe transit <lat,lon>"); return }
            let point = CLLocationCoordinate2D(latitude: parts[0], longitude: parts[1])
            func option(_ name: String) -> String? {
                args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
            }
            if let text = option("-at") {
                guard let date = ISO8601DateFormatter().date(from: text) else { print("probe: expected -at <ISO 8601>"); return }
                await TransitReachService.shared.setDepartureOverride(date)
            }
            if let mode = option("-breakBatch") {
                await TransitReachService.shared.setBreakBatch(mode)
            }
            var checkPoints: [GeoPoint] = []
            if let path = option("-points") {
                guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { print("probe: cannot read \(path)"); return }
                checkPoints = text.split(separator: "\n").compactMap { line in
                    let v = line.split(separator: " ").compactMap { Double($0) }
                    return v.count == 2 ? GeoPoint(latitude: v[0], longitude: v[1]) : nil
                }
            }
            // Wide enough to show the far-station pieces out to ~45 km.
            position = .region(MKCoordinateRegion(center: point, span: MKCoordinateSpan(latitudeDelta: 0.9, longitudeDelta: 0.9)))
            let waitStart = Date()
            let prewarm = await TransitReachService.shared.prewarm()
            // How long this tap waited for the launch prewarm (0 when it had
            // already finished); the report's own ms is the prewarm's time.
            print("prewarm \(prewarm); tap waited \(Int(Date().timeIntervalSince(waitStart) * 1000)) ms")
            // Read before setting the origin: the origin change itself starts
            // the fetch, which would already have spent round 1.
            let quota = await TransitReachService.shared.quotaLeft()
            let poolBefore = await TransitReachService.shared.poolSize
            travel = .transit
            let tapStart = Date()
            origin = point
            startFetch()
            await fetchTask?.value
            // Tap to the final rings on the map (shapes set).
            let tapMs = Int(Date().timeIntervalSince(tapStart) * 1000)
            let poolAfter = await TransitReachService.shared.poolSize
            let capacity = await TransitReachService.shared.capacity
            let batchAfter = await TransitReachService.shared.batchSize
            Self.printProbe(
                point: point, quota: quota, pool: (poolBefore, poolAfter), capacity: capacity, batch: batchAfter,
                reach: lastTransitReach, error: errorText
            )
            print("tap to final map \(tapMs) ms, from cache: \(lastTransitReach?.fromCache == true ? "yes" : "no")")
            if args.contains("-repeat") {
                // The same point again in this process: as a second tap.
                let again = Date()
                origin = point
                startFetch()
                await fetchTask?.value
                print("second tap to final map \(Int(Date().timeIntervalSince(again) * 1000)) ms, from cache: \(lastTransitReach?.fromCache == true ? "yes" : "no")")
            }
            fflush(stdout)
            if let path = option("-dump"), let field = lastTransitReach?.field {
                // Every answered main-grid node: "x y minutes" (45 = no route).
                var text = "ratio \(TransitGrid.ratio) size \(field.grid.size) centre \(field.grid.centre)\n"
                for y in 0 ..< field.grid.size {
                    for x in 0 ..< field.grid.size {
                        switch field[x, y] {
                        case let .minutes(m): text += "\(x) \(y) \(m)\n"
                        case .noRoute: text += "\(x) \(y) 45\n"
                        default: break
                        }
                    }
                }
                try? text.write(toFile: path, atomically: true, encoding: .utf8)
            }
            if let raster = lastTransitReach?.raster {
                for p in checkPoints {
                    print("point \(p.latitude) \(p.longitude) field \(String(format: "%.2f", raster.minutes(at: p)))")
                }
                fflush(stdout)
            }
            return
        }
        #endif
        origin = Self.osaka
        for mode in [TravelMode.walk, .bike] {
            travel = mode
            startFetch()
            await fetchTask?.value
        }
    }

    private static func polygon(_ polygon: IsochronePolygon, contains p: GeoPoint) -> Bool {
        func inRing(_ ring: [GeoPoint]) -> Bool {
            MarchingSquares.contains(ring.map { (x: $0.longitude, y: $0.latitude) }, (x: p.longitude, y: p.latitude))
        }
        return inRing(polygon.exterior) && !polygon.holes.contains(where: inRing)
    }

    private static func printProbe(
        point: CLLocationCoordinate2D, quota: Int, pool: (Int, Int), capacity: Int, batch: Int, reach: TransitReach?, error: String?
    ) {
        var lines = ["probe transit at \(point.latitude),\(point.longitude) quotaLeftBefore \(quota) identifiers \(pool.0) -> \(pool.1)"]
        if let reach {
            if let d = reach.departure {
                let f = ISO8601DateFormatter()
                f.timeZone = TimeZone(identifier: "Asia/Tokyo")
                lines.append("departure \(f.string(from: d))")
            }
            lines.append("round1 grid  \(reach.coarse)")
            lines.append("round2 far stations + ring cells at 444 m \(reach.refine)")
            let cells = reach.refineSpacing.values.reduce(0, +)
            let byStep = reach.refineSpacing.keys.sorted().map { step in
                "\(Int((TransitGrid.fineKm * Double(step) * 1000).rounded())) m: \(reach.refineSpacing[step]!)"
            }.joined(separator: ", ")
            lines.append("ring cells \(cells) finally measured at \(byStep)")
            lines.append("round3 nodes around far stations hit + ring cells at 222 m \(reach.round3)")
            if let st = reach.stations { lines.append("stations: \(st)") }
            lines.append("far stations within 35 min: \(reach.stationHits.count)")
            for hit in reach.stationHits.sorted(by: { $0.minutes < $1.minutes }) {
                lines.append("  hit \(hit.name) \(hit.minutes) min")
            }
            let sampled = reach.coarse.points + reach.refine.points + reach.round3.points
            let ok = reach.coarse.ok + reach.refine.ok + reach.round3.ok
            let throttled = reach.coarse.throttled + reach.refine.throttled + reach.round3.throttled
            let m = reach.coarseMinutes.sorted()
            if !m.isEmpty {
                lines.append("round1 minutes min \(m[0]) median \(m[m.count / 2]) max \(m[m.count - 1]); <=20: \(m.filter { $0 <= 20 }.count), <=35: \(m.filter { $0 <= 35 }.count) of \(m.count) answered")
            }
            lines.append("first draw after round 1 at \(reach.firstDrawMs) ms; second draw at \(reach.secondDrawMs) ms; final at \(reach.totalMs) ms")
            lines.append("total sampled \(sampled) ok \(ok) throttled \(throttled) in \(reach.totalMs) ms (one tap may use \(capacity)); Apple requests \(reach.coarse.appleRequests + reach.refine.appleRequests + reach.round3.appleRequests), points answered in batches \(reach.coarse.batched + reach.refine.batched + reach.round3.batched); destinations per request now \(batch)")
            let checks: [(String, Double, Double)] = [
                ("Kyoto (dispatch point)", 34.9858, 135.7588), ("Takatsuki (dispatch point)", 34.8433, 135.6170),
                ("Sannomiya (dispatch point)", 34.6901, 135.1955),
                ("Kyoto Station (MapKit)", 34.98534, 135.75831), ("Takatsuki Station (MapKit)", 34.85127, 135.61715),
            ]
            for (name, lat, lon) in checks {
                let p = GeoPoint(latitude: lat, longitude: lon)
                let m = reach.raster?.minutes(at: p) ?? TransitField.overLimit
                let ring = reach.rings.first { $0.minutes == TransitField.limitMinutes }
                let inside = ring?.polygons.contains { Self.polygon($0, contains: p) } ?? false
                lines.append("check \(name) \(lat),\(lon): field \(String(format: "%.1f", m)) min, inside 35-min ring: \(inside ? "yes" : "no")")
            }
            lines.append("rendering: marching squares on the grid (\(Int((TransitGrid.fineKm * 1000).rounded())) m), isochrones at \(TransitField.levels.map(String.init).joined(separator: ", ")) min, drawn as nested MapPolygon rings, opacity 0.5 to 20 min then fading by ring to 0.12 at 35; solid 1.5 pt edge at 35, dashed 1 pt edge at 20, thin 0.75 pt lines between; pieces and holes under 1 km2 dropped except around measured points; measured far stations spread by walking at 80 m/min")
            for ring in reach.rings {
                lines.append("ring \(ring.minutes)min polygons \(ring.polygons.count) vertices \(ring.pointCount)")
            }
        }
        if let error { lines.append("message: \(error)") }
        print(lines.joined(separator: "\n"))
        fflush(stdout)
    }
    #endif
}

#Preview {
    ContentView()
}
