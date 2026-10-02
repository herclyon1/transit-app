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

/// Full-screen Apple map, Explore style by default. With `.realistic`
/// elevation the map becomes a 3D globe when zoomed all the way out.
struct ContentView: View {
    /// Initial camera: central Osaka.
    @State private var position: MapCameraPosition = .region(
        MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 34.69, longitude: 135.50),
            span: MKCoordinateSpan(latitudeDelta: 0.3, longitudeDelta: 0.3)
        )
    )
    @State private var mode: MapMode = .explore

    var body: some View {
        Map(position: $position)
            .mapStyle(mode.style)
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
    }
}

#Preview {
    ContentView()
}
