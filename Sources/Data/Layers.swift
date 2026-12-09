import CryptoKit
import Foundation
import MapKit
import OSLog
import SwiftUI

// Computed map layers: shapes worked out elsewhere (the travel-time tools in
// ~/Money/styl-work/remote-ref/tools/travel-time) and drawn here over the
// Apple base map. Scripts/export-layers.py writes them as one small index plus
// one JSON file per layer; the app fetches the index from a URL, downloads
// the files whose SHA-256 changed, keeps them under
// Application Support/Chizu/layers/, and draws from that cache - so a new or
// updated map shows up without a new build, and the last good copy stays
// when the network is down.

/// index.json: what layers exist and the SHA-256 of each file.
struct LayerIndex: Codable, Sendable {
    struct Entry: Codable, Hashable, Sendable {
        let id: String
        let group: String
        let title: String
        let file: String
        let sha256: String
        let bytes: Int
        let updated: String
    }

    let format: Int
    let generated: String
    let layers: [Entry]
}

/// One layer file, as Scripts/export-layers.py writes it.
struct LayerFile: Codable, Sendable {
    struct LegendItem: Codable, Hashable, Sendable {
        let color: String
        let text: String
    }

    /// Polygons drawn with one style. Each polygon is [outline, hole, hole, ...];
    /// each ring is a list of [longitude, latitude]. Optional: `lines`, open
    /// lines (lists of [longitude, latitude]) in the stroke style, e.g. borders
    /// between provinces that the country outline does not already draw; `dash`,
    /// dash and gap lengths in points for the stroke.
    struct Part: Codable, Sendable {
        let name: String
        let fill: String
        let fillOpacity: Double
        let stroke: String
        let strokeOpacity: Double
        let lineWidth: Double
        let polygons: [[[[Double]]]]
        let lines: [[[Double]]]?
        let dash: [Double]?
    }

    /// A named place. `kind` absent: a marker with a house (home, start point).
    /// "seat": a capital or county seat, drawn as a dot with the division's name.
    /// "area": a name written over an area (no dot), e.g. a disputed area.
    struct Point: Codable, Sendable {
        let name: String
        let lat: Double
        let lon: Double
        let color: String
        let kind: String?
    }

    struct Region: Codable, Sendable {
        let lat: Double
        let lon: Double
        let latDelta: Double
        let lonDelta: Double
    }

    let id: String
    let group: String
    let title: String
    /// "wgs84", or "gcj02" for the mainland-China grids (see LayerGeometry.coordinate).
    let datum: String
    let updated: String
    let source: String
    let legend: [LegendItem]
    let notes: [String]
    let parts: [Part]
    let points: [Point]
    let region: Region
    /// "muted": draw the base map with muted emphasis while this layer is on.
    let base: String?
}

/// One polygon of a layer, ready for MapPolygon.
struct LayerShape: Identifiable {
    let id: String
    let polygon: MKPolygon
    let fill: Color
    let fillOpacity: Double
    let stroke: Color
    let strokeOpacity: Double
    let lineWidth: CGFloat
    let dash: [CGFloat]
}

/// One open line of a layer, ready for MapPolyline.
struct LayerLine: Identifiable {
    let id: String
    let polyline: MKPolyline
    let stroke: Color
    let strokeOpacity: Double
    let lineWidth: CGFloat
    let dash: [CGFloat]
}

struct LayerPoint: Identifiable {
    enum Kind { case home, seat, area }

    let id: String
    let name: String
    let coordinate: CLLocationCoordinate2D
    let color: Color
    let kind: Kind
}

/// A layer converted for drawing.
struct MapLayer: Identifiable {
    let id: String
    let group: String
    let title: String
    let updated: String
    let source: String
    let legend: [LayerFile.LegendItem]
    let notes: [String]
    let shapes: [LayerShape]
    let lines: [LayerLine]
    let points: [LayerPoint]
    let region: MKCoordinateRegion
    let mutedBase: Bool
}

enum LayerGeometry {
    /// The Urumqi grids were computed in GCJ-02 (China's offset datum, the one
    /// Amap draws in). MapKit takes WGS-84 here: on this Mac (region Japan,
    /// 10-16) the Urumqi walk area only lines up with the roads the way it does
    /// on Amap's own tiles after GCJ-02 -> WGS-84; drawn unconverted it sits
    /// about 270 m north-east (README "Map layers"). The DEBUG switch
    /// -layersKeepGcj YES draws them unconverted, to see that shift.
    static func coordinate(lon: Double, lat: Double, datum: String) -> CLLocationCoordinate2D {
        guard datum == "gcj02" else { return CLLocationCoordinate2D(latitude: lat, longitude: lon) }
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "layersKeepGcj") {
            return CLLocationCoordinate2D(latitude: lat, longitude: lon)
        }
        #endif
        return ChinaDatum.gcjToWgs(latitude: lat, longitude: lon)
    }

    static func color(_ hex: String) -> Color {
        let v = UInt32(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0
        return Color(
            red: Double((v >> 16) & 0xFF) / 255,
            green: Double((v >> 8) & 0xFF) / 255,
            blue: Double(v & 0xFF) / 255
        )
    }

    private static func styleTag(_ part: LayerFile.Part, updated: String, sha256: String?) -> String {
        let dashStr = (part.dash ?? []).map { String(format: "%.3f", $0) }.joined(separator: ",")
        let raw = "\(sha256 ?? "")|\(updated)|\(part.fill)|\(part.fillOpacity)|\(part.stroke)|\(part.strokeOpacity)|\(part.lineWidth)|\(dashStr)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    private static func pointTag(_ p: LayerFile.Point, updated: String, sha256: String?) -> String {
        let raw = "\(sha256 ?? "")|\(updated)|\(p.name)|\(p.lat)|\(p.lon)|\(p.color)|\(p.kind ?? "")"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    static func layer(_ file: LayerFile, sha256: String? = nil) -> MapLayer {
        var shapes: [LayerShape] = []
        var lines: [LayerLine] = []
        func coordinates(_ list: [[Double]]) -> [CLLocationCoordinate2D] {
            list.compactMap { $0.count == 2 ? coordinate(lon: $0[0], lat: $0[1], datum: file.datum) : nil }
        }
        for (p, part) in file.parts.enumerated() {
            let fill = color(part.fill), stroke = color(part.stroke)
            let dash = (part.dash ?? []).map { CGFloat($0) }
            let tag = styleTag(part, updated: file.updated, sha256: sha256)
            for (i, polygon) in part.polygons.enumerated() {
                let rings = polygon.map(coordinates)
                guard let outline = rings.first, outline.count >= 3 else { continue }
                let holes = rings.dropFirst().filter { $0.count >= 3 }.map { MKPolygon(coordinates: $0, count: $0.count) }
                shapes.append(LayerShape(
                    id: "\(file.id)@\(tag)/\(p)/\(i)",
                    polygon: MKPolygon(coordinates: outline, count: outline.count, interiorPolygons: holes),
                    fill: fill, fillOpacity: part.fillOpacity,
                    stroke: stroke, strokeOpacity: part.lineWidth > 0 ? part.strokeOpacity : 0,
                    lineWidth: part.lineWidth, dash: dash
                ))
            }
            for (i, line) in (part.lines ?? []).enumerated() {
                let coords = coordinates(line)
                guard coords.count >= 2, part.lineWidth > 0 else { continue }
                lines.append(LayerLine(
                    id: "\(file.id)@\(tag)/\(p)/line\(i)",
                    polyline: MKPolyline(coordinates: coords, count: coords.count),
                    stroke: stroke, strokeOpacity: part.strokeOpacity, lineWidth: part.lineWidth, dash: dash
                ))
            }
        }
        let points = file.points.enumerated().map { i, p in
            let ptag = pointTag(p, updated: file.updated, sha256: sha256)
            return LayerPoint(id: "\(file.id)@\(ptag)/pt\(i)", name: p.name,
                              coordinate: coordinate(lon: p.lon, lat: p.lat, datum: file.datum), color: color(p.color),
                              kind: p.kind == "seat" ? .seat : p.kind == "area" ? .area : .home)
        }
        let centre = coordinate(lon: file.region.lon, lat: file.region.lat, datum: file.datum)
        return MapLayer(
            id: file.id, group: file.group, title: file.title, updated: file.updated, source: file.source,
            legend: file.legend, notes: file.notes, shapes: shapes, lines: lines, points: points,
            region: MKCoordinateRegion(center: centre, span: MKCoordinateSpan(latitudeDelta: file.region.latDelta, longitudeDelta: file.region.lonDelta)),
            mutedBase: file.base == "muted"
        )
    }
}

/// GCJ-02 <-> WGS-84 (the published conversion; the inverse is three fixed-point steps,
/// as lulc.py gcj2wgs does).
enum ChinaDatum {
    static func wgsToGcj(latitude: Double, longitude: Double) -> (Double, Double) {
        let a = 6378245.0, ee = 0.00669342162296594323
        let x = longitude - 105.0, y = latitude - 35.0
        var dLat = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
        dLat += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        dLat += (20.0 * sin(y * .pi) + 40.0 * sin(y / 3.0 * .pi)) * 2.0 / 3.0
        dLat += (160.0 * sin(y / 12.0 * .pi) + 320 * sin(y * .pi / 30.0)) * 2.0 / 3.0
        var dLon = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
        dLon += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        dLon += (20.0 * sin(x * .pi) + 40.0 * sin(x / 3.0 * .pi)) * 2.0 / 3.0
        dLon += (150.0 * sin(x / 12.0 * .pi) + 300.0 * sin(x / 30.0 * .pi)) * 2.0 / 3.0
        let rad = latitude / 180.0 * .pi
        var magic = sin(rad)
        magic = 1 - ee * magic * magic
        let s = sqrt(magic)
        dLat = (dLat * 180.0) / ((a * (1 - ee)) / (magic * s) * .pi)
        dLon = (dLon * 180.0) / (a / s * cos(rad) * .pi)
        return (latitude + dLat, longitude + dLon)
    }

    static func gcjToWgs(latitude: Double, longitude: Double) -> CLLocationCoordinate2D {
        var lat = latitude, lon = longitude
        for _ in 0 ..< 3 {
            let g = wgsToGcj(latitude: lat, longitude: lon)
            lat -= g.0 - latitude
            lon -= g.1 - longitude
        }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }
}

/// Fetches, caches and holds the layers; remembers which are switched on.
@MainActor @Observable
final class LayerStore {
    static let shared = LayerStore()

    /// Every layer in index order (the order they stack on the map).
    private(set) var layers: [MapLayer] = []
    private(set) var enabled: Set<String>
    private(set) var visibleShapes: [LayerShape] = []
    private(set) var visibleLines: [LayerLine] = []
    private(set) var visiblePoints: [LayerPoint] = []
    private(set) var wantsMutedBase = false
    private(set) var groups: [(name: String, layers: [MapLayer])] = []
    /// Shown in the layer panel: when the index was last read, or why not.
    private(set) var status: String?
    private(set) var isRefreshing = false
    private var lastRefresh: Date?

    private static let log = Logger(subsystem: "com.herclyon.chizu", category: "layers")
    private static let enabledKey = "layersEnabled"
    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()
    nonisolated static let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Chizu/layers", isDirectory: true)

    /// Where index.json lives: UserDefaults "layerIndexURL" (also settable for one
    /// run with the launch argument `-layerIndexURL <url>`), else the build's
    /// ChizuLayerIndexURL (Config/Local.xcconfig, kept out of git). http(s) or
    /// file URLs. Empty: the app shows what is cached and does not go online.
    static var indexURL: URL? {
        let candidates = [
            UserDefaults.standard.string(forKey: "layerIndexURL"),
            Bundle.main.object(forInfoDictionaryKey: "ChizuLayerIndexURL") as? String,
        ]
        for case let text? in candidates {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty, let url = URL(string: t), url.scheme != nil { return url }
        }
        return nil
    }

    private init() {
        enabled = Set(UserDefaults.standard.stringArray(forKey: Self.enabledKey) ?? [])
        #if DEBUG
        // -layersOn id,id: switch exactly these on for this run (screenshots).
        if let on = UserDefaults.standard.string(forKey: "layersOn") {
            enabled = Set(on.split(separator: ",").map(String.init))
        }
        #endif
    }

    private func rebuildDerived() {
        let visible = layers.filter { enabled.contains($0.id) }
        visibleShapes = visible.flatMap(\.shapes)
        visibleLines = visible.flatMap(\.lines)
        wantsMutedBase = visible.contains { $0.mutedBase }
        // One marker per place even when several layers of the same city are on.
        var seen = Set<String>()
        visiblePoints = visible.flatMap(\.points).filter { p in
            seen.insert("\(p.name) \(p.coordinate.latitude) \(p.coordinate.longitude)").inserted
        }
        var order: [String] = []
        var byGroup: [String: [MapLayer]] = [:]
        for layer in layers {
            if byGroup[layer.group] == nil { order.append(layer.group) }
            byGroup[layer.group, default: []].append(layer)
        }
        groups = order.map { ($0, byGroup[$0]!) }
    }

    func isOn(_ id: String) -> Bool { enabled.contains(id) }

    func set(_ id: String, on: Bool) {
        if on { enabled.insert(id) } else { enabled.remove(id) }
        UserDefaults.standard.set(enabled.sorted(), forKey: Self.enabledKey)
        rebuildDerived()
    }

    /// Cached layers first (instant, offline), then the network.
    func start() async {
        await loadCache()
        await refresh()
    }

    /// Re-reads the index unless that happened in the last ten minutes.
    func refreshIfStale() async {
        if let lastRefresh, Date().timeIntervalSince(lastRefresh) < 600 { return }
        await refresh()
    }

    func refresh() async {
        guard !isRefreshing else { return }
        guard let url = Self.indexURL else {
            status = layers.isEmpty ? "没有设图层地址，也没有存着的图层" : "没有设图层地址，显示存着的图层"
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            let changed = try await Self.sync(indexURL: url)
            lastRefresh = Date()
            if changed || layers.isEmpty { await loadCache() }
            status = "图层 \(Self.clock(Date())) 已检查，共 \(layers.count) 张"
            Self.log.info("layers synced from \(url.absoluteString, privacy: .private), changed \(changed)")
        } catch {
            Self.log.error("layer sync failed: \(error.localizedDescription, privacy: .public)")
            status = "图层更新失败（\(error.localizedDescription)），显示存着的版本"
        }
    }

    private static func clock(_ date: Date) -> String {
        clockFormatter.string(from: date)
    }

    private func loadCache() async {
        let built = await Task.detached(priority: .userInitiated) { () -> [MapLayer] in
            LayerStore.cachedEntries(in: LayerStore.directory).map { LayerGeometry.layer($0.file, sha256: $0.sha256) }
        }.value
        layers = built
        rebuildDerived()
    }

    /// The index.json cached in `dir`; nil when missing or unreadable.
    nonisolated private static func cachedIndex(in dir: URL) -> LayerIndex? {
        (try? Data(contentsOf: dir.appendingPathComponent("index.json")))
            .flatMap { try? JSONDecoder().decode(LayerIndex.self, from: $0) }
    }

    /// The layer files with their index SHA-256 (unreadable ones skipped).
    nonisolated static func cachedEntries(in dir: URL) -> [(file: LayerFile, sha256: String)] {
        guard let index = cachedIndex(in: dir) else { return [] }
        return index.layers.compactMap { entry in
            guard let d = try? Data(contentsOf: dir.appendingPathComponent(entry.file)),
                  let f = try? JSONDecoder().decode(LayerFile.self, from: d) else { return nil }
            return (f, entry.sha256)
        }
    }

    /// The layer files the cached index lists, decoded (unreadable ones skipped).
    nonisolated static func cached(in dir: URL) -> [LayerFile] {
        cachedEntries(in: dir).map(\.file)
    }

    nonisolated private static func localMatches(_ entry: LayerIndex.Entry, in directory: URL) -> Bool {
        guard let have = try? Data(contentsOf: directory.appendingPathComponent(entry.file)) else { return false }
        return sha256(have) == entry.sha256
    }

    /// Downloads the index and every file whose local SHA-256 does not match the
    /// index (missing, updated, or corrupted on disk), verifies every download
    /// before touching disk, then commits the new files and swaps index.json last
    /// so a mid-update failure never leaves a mixed or partial cache.
    /// Returns true when anything changed.
    nonisolated static func sync(indexURL: URL, directory: URL = LayerStore.directory) async throws -> Bool {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let indexData = try await fetch(indexURL)
        let index = try JSONDecoder().decode(LayerIndex.self, from: indexData)
        for entry in index.layers {
            guard !entry.file.contains("/"), !entry.file.hasPrefix(".") else { throw LayerError.badName(entry.file) }
        }
        let needed = index.layers.filter { !localMatches($0, in: directory) }
        let oldIndex = cachedIndex(in: directory)
        if needed.isEmpty, oldIndex.map({ $0.layers == index.layers }) == true {
            return false
        }
        let baseURL = indexURL.deletingLastPathComponent()
        let downloaded: [(LayerIndex.Entry, Data)] = try await withThrowingTaskGroup(of: (LayerIndex.Entry, Data).self) { group in
            for entry in needed {
                group.addTask {
                    let data = try await fetch(baseURL.appendingPathComponent(entry.file))
                    guard sha256(data) == entry.sha256 else { throw LayerError.checksum(entry.file) }
                    _ = try JSONDecoder().decode(LayerFile.self, from: data)
                    return (entry, data)
                }
            }
            var all: [(LayerIndex.Entry, Data)] = []
            for try await item in group { all.append(item) }
            return all
        }
        for (entry, data) in downloaded {
            try data.write(to: directory.appendingPathComponent(entry.file), options: .atomic)
        }
        try indexData.write(to: directory.appendingPathComponent("index.json"), options: .atomic)
        let keep = Set(index.layers.map(\.file) + ["index.json"])
        for name in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? [] where !keep.contains(name) {
            try? fm.removeItem(at: directory.appendingPathComponent(name))
        }
        return true
    }

    nonisolated private static func fetch(_ url: URL) async throws -> Data {
        if url.isFileURL { return try Data(contentsOf: url) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw LayerError.http(http.statusCode, url.lastPathComponent) }
        return data
    }

    nonisolated private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

enum LayerError: LocalizedError {
    case http(Int, String)
    case checksum(String)
    case badName(String)

    var errorDescription: String? {
        switch self {
        case let .http(code, name): "\(name) 返回 HTTP \(code)"
        case let .checksum(name): "\(name) 下载不完整"
        case let .badName(name): "图层文件名不对：\(name)"
        }
    }
}
