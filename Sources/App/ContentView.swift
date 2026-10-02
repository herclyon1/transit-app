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

    var style: MapStyle {
        switch self {
        case .explore:
            .standard(elevation: .realistic)
        case .driving:
            .standard(elevation: .realistic, showsTraffic: true)
        case .transit:
            // MapKit has no transit map style (no transit-line layer like
            // Apple Maps' Transit mode); the closest it offers is limiting
            // points of interest to public-transport stations.
            .standard(elevation: .realistic, pointsOfInterest: .including([.publicTransport]))
        case .satellite:
            .hybrid(elevation: .realistic)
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
    /// 0.45 up to 20 minutes, then fades by the minute to nothing at 35.
    func fade(for rings: [IsochroneRing]) -> [Double] {
        let inner = 0.45, outer = 0.12
        switch self {
        case .walk, .bike:
            let count = rings.count
            return (0 ..< count).map { k in
                count == 1 ? inner : inner - (inner - outer) * Double(k) / Double(count - 1)
            }
        case .transit:
            let solid = 20.0, limit = Double(limitMinutes)
            return rings.map { ring in
                let m = Double(ring.minutes)
                // The band between m-1 and m takes the value at its middle.
                return m <= solid ? inner : max(0, inner * (limit - (m - 0.5)) / (limit - solid))
            }
        }
    }

    /// Transit draws sixteen one-minute rings; outlines would show as steps.
    var strokesRings: Bool { self != .transit }
}

/// One filled polygon of the isochrone overlay, ready to draw.
private struct RingShape: Identifiable {
    let id: String
    let polygon: MKPolygon
    let color: Color
    let opacity: Double
    let stroked: Bool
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

    var body: some View {
        MapReader { proxy in
            Map(position: $position) {
                // Outer rings first so inner ones stack on top.
                ForEach(shapes) { shape in
                    MapPolygon(shape.polygon)
                        .foregroundStyle(shape.color.opacity(shape.opacity))
                        .stroke(shape.stroked ? shape.color.opacity(0.35) : .clear, lineWidth: 1)
                        // Above roads, below labels, so street names stay readable.
                        .mapOverlayLevel(level: .aboveRoads)
                }
                if let origin {
                    Marker("出发点", systemImage: travel.symbol, coordinate: origin)
                        .tint(travel.color)
                }
            }
            .mapStyle(mode.style)
            .onTapGesture { location in
                if let coordinate = proxy.convert(location, from: .local) {
                    origin = coordinate
                    startFetch()
                }
            }
        }
        .ignoresSafeArea()
        .overlay(alignment: .topTrailing) {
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
        #if DEBUG
        .task { await runProbeIfRequested() }
        #endif
    }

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
                    color: mode.color, opacity: opacity, stroked: mode.strokesRings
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
    /// `Chizu -probe`: fetches walking then cycling rings at the Osaka
    /// default center, as if the user clicked there, so a run from the
    /// command line leaves per-ring evidence in the unified log
    /// (subsystem com.herclyon.chizu, category isochrone).
    ///
    /// `Chizu -probe transit <lat,lon>`: clicks that point in transit mode
    /// and prints the query counts of both rounds, the total time and each
    /// ring's vertex count to stdout (run the binary inside Chizu.app
    /// directly to see it). Costs up to ~1000 Apple queries.
    private func runProbeIfRequested() async {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-probe") else { return }
        #if os(macOS)
        if args.count > i + 2, args[i + 1] == "transit" {
            let parts = args[i + 2].split(separator: ",").compactMap { Double($0) }
            guard parts.count == 2 else { print("probe: expected -probe transit <lat,lon>"); return }
            let point = CLLocationCoordinate2D(latitude: parts[0], longitude: parts[1])
            position = .region(MKCoordinateRegion(center: point, span: MKCoordinateSpan(latitudeDelta: 0.32, longitudeDelta: 0.32)))
            travel = .transit
            origin = point
            let quota = await TransitReachService.shared.quotaLeft()
            startFetch()
            await fetchTask?.value
            Self.printProbe(point: point, quota: quota, reach: lastTransitReach, error: errorText)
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

    private static func printProbe(point: CLLocationCoordinate2D, quota: Int, reach: TransitReach?, error: String?) {
        var lines = ["probe transit at \(point.latitude),\(point.longitude) quotaLeftBefore \(quota)"]
        if let reach {
            lines.append("round1 grid  \(reach.coarse)")
            lines.append("round2 refine \(reach.refine)")
            let sampled = reach.coarse.points + reach.refine.points
            let ok = reach.coarse.ok + reach.refine.ok
            let throttled = reach.coarse.throttled + reach.refine.throttled
            let m = reach.coarseMinutes.sorted()
            if !m.isEmpty {
                lines.append("round1 minutes min \(m[0]) median \(m[m.count / 2]) max \(m[m.count - 1]); <=20: \(m.filter { $0 <= 20 }.count), <=35: \(m.filter { $0 <= 35 }.count) of \(m.count) answered")
            }
            lines.append("first draw after round 1 at \(reach.firstDrawMs) ms; round 2 ran in the background for \(reach.refine.ms) ms")
            lines.append("total sampled \(sampled) ok \(ok) throttled \(throttled) in \(reach.totalMs) ms")
            lines.append("rendering: marching squares on the grid, one isochrone per minute 20...35, drawn as nested MapPolygon rings (no stroke), opacity 0.45 to 20 min then fading by minute to 0 at 35")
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
