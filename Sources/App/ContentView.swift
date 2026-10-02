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
        case .transit: "公共交通（待接）"
        }
    }

    var symbol: String {
        switch self {
        case .walk: "figure.walk"
        case .bike: "bicycle"
        case .transit: "tram"
        }
    }

    /// System green for walking, system blue for cycling.
    var color: Color {
        switch self {
        case .walk: .green
        case .bike: .blue
        case .transit: .gray
        }
    }

    var isAvailable: Bool { costing != nil }

    var hint: String {
        let limit = ringMinutes.last ?? 0
        return "点地图任意一点，看\(title) \(limit) 分钟能到哪"
    }
}

/// One filled polygon of the isochrone overlay, ready to draw.
private struct RingShape: Identifiable {
    let id: String
    let polygon: MKPolygon
    let color: Color
    let opacity: Double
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

    var body: some View {
        MapReader { proxy in
            Map(position: $position) {
                // Outer rings first so inner ones stack on top.
                ForEach(shapes) { shape in
                    MapPolygon(shape.polygon)
                        .foregroundStyle(shape.color.opacity(shape.opacity))
                        .stroke(shape.color.opacity(0.35), lineWidth: 1)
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
        fetchTask?.cancel()
        let mode = travel
        errorText = nil
        isLoading = true
        fetchTask = Task {
            do {
                let rings = try await IsochroneService.shared.rings(
                    for: mode,
                    from: GeoPoint(latitude: origin.latitude, longitude: origin.longitude)
                )
                try Task.checkCancellation()
                shapes = Self.shapes(for: rings, color: mode.color)
                isLoading = false
            } catch is CancellationError {
                // A newer tap replaced this request; it owns the UI state.
            } catch {
                shapes = []
                errorText = (error as? LocalizedError)?.errorDescription ?? "路线服务连不上，稍后再点一次"
                isLoading = false
            }
        }
    }

    /// Converts rings (innermost first) into polygons ordered outermost
    /// first. The rings overlap, so each ring's own opacity is chosen so the
    /// stacked result fades linearly from 0.45 at the point to 0.12 at the
    /// edge: a_k = 1 - (1 - t_k) / (1 - t_{k+1}).
    private static func shapes(for rings: [IsochroneRing], color: Color) -> [RingShape] {
        let inner = 0.45, outer = 0.12
        let count = rings.count
        let target: [Double] = (0 ..< count).map { k in
            count == 1 ? inner : inner - (inner - outer) * Double(k) / Double(count - 1)
        }
        var result: [RingShape] = []
        for (k, ring) in rings.enumerated().reversed() {
            let below = k + 1 < count ? target[k + 1] : 0
            let opacity = 1 - (1 - target[k]) / (1 - below)
            for (i, polygon) in ring.polygons.enumerated() {
                result.append(RingShape(id: "\(ring.minutes)-\(i)", polygon: mkPolygon(polygon), color: color, opacity: opacity))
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
    private func runProbeIfRequested() async {
        guard ProcessInfo.processInfo.arguments.contains("-probe") else { return }
        origin = Self.osaka
        for mode in [TravelMode.walk, .bike] {
            travel = mode
            startFetch()
            await fetchTask?.value
        }
    }
    #endif
}

#Preview {
    ContentView()
}
