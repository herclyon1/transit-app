import Foundation
import os

/// How the user travels from the tapped point. Each mode maps to a Valhalla
/// costing model and the minute rings drawn on the map.
enum TravelMode: String, CaseIterable, Identifiable, Sendable {
    case walk, bike, transit

    var id: Self { self }

    /// Valhalla costing model; nil for transit, which comes from Apple's
    /// MapKit ETAs instead (TransitReachService).
    var costing: String? {
        switch self {
        case .walk: "pedestrian"
        case .bike: "bicycle"
        case .transit: nil
        }
    }

    /// Ring boundaries in minutes, innermost first.
    /// Walk: 15 minutes. Bike: 25 minutes, used as the equivalent of the
    /// user's "5 km or 25 minutes" (Valhalla's default cycling speed is
    /// about 20 km/h, so 25 minutes is the time bound).
    var ringMinutes: [Int] {
        switch self {
        case .walk: [5, 10, 15]
        case .bike: [5, 10, 15, 20, 25]
        // Transit is contoured at 20, 25, 30 and 35 minutes (TransitField.levels),
        // not fetched from Valhalla.
        case .transit: []
        }
    }

    /// The outermost reach drawn, in minutes.
    var limitMinutes: Int {
        switch self {
        case .walk, .bike: ringMinutes.last ?? 0
        case .transit: 35
        }
    }
}

/// A plain latitude/longitude pair, kept free of CoreLocation so the parser
/// can be compiled and checked from the command line.
struct GeoPoint: Hashable, Sendable, Codable {
    var latitude: Double
    var longitude: Double
}

/// One polygon of an isochrone ring: an outer boundary plus optional holes
/// (areas inside the boundary that cannot be reached in time).
struct IsochronePolygon: Sendable, Codable {
    var exterior: [GeoPoint]
    var holes: [[GeoPoint]]

    var pointCount: Int { exterior.count + holes.reduce(0) { $0 + $1.count } }
}

/// Everything reachable within `minutes`. Valhalla can return a ring as
/// several disjoint polygons (MultiPolygon), e.g. across a river.
struct IsochroneRing: Sendable, Codable {
    var minutes: Int
    var polygons: [IsochronePolygon]

    var pointCount: Int { polygons.reduce(0) { $0 + $1.pointCount } }
}

enum IsochroneError: LocalizedError, Equatable {
    case offline
    case timedOut
    case unreachable
    case busy
    case server(code: Int?, message: String)
    case badResponse

    /// Shown in the app, so written in Chinese for the user.
    var errorDescription: String? {
        switch self {
        case .offline: "没有联网，连上网后再点一次"
        case .timedOut: "路线服务响应太慢，稍后再点一次"
        case .unreachable: "路线服务连不上，稍后再点一次"
        case .busy: "路线服务现在太忙，稍后再点一次"
        case let .server(code, _):
            // 171: "No suitable edges near location" (sea, mountains, etc.).
            if code == 171 {
                "这个点附近没有能走的路，换个点再试"
            } else {
                "路线服务算不出这个点（错误 \(code.map(String.init) ?? "未知")），换个点再试"
            }
        case .badResponse: "路线服务返回的数据读不懂，稍后再点一次"
        }
    }
}

/// Parses Valhalla's isochrone GeoJSON (a FeatureCollection whose features
/// carry `properties.contour` in minutes and a Polygon or MultiPolygon).
enum IsochroneParser {
    private struct FeatureCollection: Decodable {
        var features: [Feature]
    }

    private struct Feature: Decodable {
        var properties: Properties
        var geometry: Geometry
    }

    private struct Properties: Decodable {
        var contour: Double
    }

    private struct Geometry: Decodable {
        var type: String
        var polygons: [[[[Double]]]]

        enum CodingKeys: String, CodingKey { case type, coordinates }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            type = try c.decode(String.self, forKey: .type)
            switch type {
            case "Polygon":
                polygons = [try c.decode([[[Double]]].self, forKey: .coordinates)]
            case "MultiPolygon":
                polygons = try c.decode([[[[Double]]]].self, forKey: .coordinates)
            default:
                // LineString contours appear only when polygons=false.
                polygons = []
            }
        }
    }

    /// Returns rings sorted by minutes, innermost first. Features with the
    /// same contour (should not happen, but cheap to handle) are merged.
    static func parse(_ data: Data) throws -> [IsochroneRing] {
        let collection: FeatureCollection
        do {
            collection = try JSONDecoder().decode(FeatureCollection.self, from: data)
        } catch {
            throw IsochroneError.badResponse
        }
        var byMinutes: [Int: [IsochronePolygon]] = [:]
        for feature in collection.features {
            let minutes = Int(feature.properties.contour.rounded())
            let polygons = feature.geometry.polygons.compactMap(polygon(from:))
            byMinutes[minutes, default: []] += polygons
        }
        return byMinutes
            .map { IsochroneRing(minutes: $0.key, polygons: $0.value) }
            .filter { !$0.polygons.isEmpty }
            .sorted { $0.minutes < $1.minutes }
    }

    /// GeoJSON positions are [longitude, latitude].
    private static func polygon(from rings: [[[Double]]]) -> IsochronePolygon? {
        let converted = rings.map { ring in
            ring.compactMap { pos in
                pos.count >= 2 ? GeoPoint(latitude: pos[1], longitude: pos[0]) : nil
            }
        }
        guard let exterior = converted.first, exterior.count >= 3 else { return nil }
        return IsochronePolygon(exterior: exterior, holes: converted.dropFirst().filter { $0.count >= 3 })
    }
}

/// One cached walk/bike isochrone result on disk.
struct StoredIsochrone: Codable, Sendable {
    var key: String
    var savedAt: Date
    var rings: [IsochroneRing]
}

/// Persistent disk cache for walk/bike isochrones so reopening Chizu or hitting a busy/offline
/// Valhalla server can reuse previously computed rings without losing them on restart.
struct IsochroneDiskCache: Sendable {
    static let lifetime: TimeInterval = 14 * 24 * 3600
    static let rule = "valhalla-iso-v1"

    let directory: URL

    static func key(costing: String, minutes: [Int], point: GeoPoint) -> String {
        let mins = minutes.map(String.init).joined(separator: ",")
        return "\(rule)|\(costing)|\(mins)|\(String(format: "%.5f,%.5f", point.latitude, point.longitude))"
    }

    func url(for key: String) -> URL {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325 // FNV-1a
        for byte in key.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        let place = key.split(separator: "|").last.map(String.init) ?? "x"
        return directory.appendingPathComponent("\(place.replacingOccurrences(of: ",", with: "_"))-\(String(hash, radix: 16)).json")
    }

    /// Loads a cached entry. Corrupt/mismatched files are removed immediately. When `allowExpired`
    /// is false, entries older than `lifetime` return nil without deleting the file yet so an
    /// offline/busy network failure can still fall back to it via `allowExpired: true`.
    func load(_ key: String, now: Date = Date(), allowExpired: Bool = false) -> StoredIsochrone? {
        let file = url(for: key)
        guard let data = try? Data(contentsOf: file) else { return nil }
        guard let stored = try? JSONDecoder().decode(StoredIsochrone.self, from: data),
              stored.key == key, !stored.rings.isEmpty,
              stored.savedAt <= now.addingTimeInterval(60) else {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        if !allowExpired, now.timeIntervalSince(stored.savedAt) >= Self.lifetime {
            return nil
        }
        return stored
    }

    func save(_ stored: StoredIsochrone) {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(stored) {
            try? data.write(to: url(for: stored.key), options: .atomic)
        }
        pruneExpired(now: stored.savedAt)
    }

    func pruneExpired(now: Date = Date()) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        // Keep stale files up to 2x lifetime as offline fallback before reclaiming disk space.
        let hardMax = Self.lifetime * 2
        for file in files where file.pathExtension == "json" {
            if let mtime = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
               now.timeIntervalSince(mtime) >= hardMax {
                try? fm.removeItem(at: file)
            }
        }
    }
}

/// Fetches isochrones from the FOSSGIS Valhalla server
/// (valhalla1.openstreetmap.de), caching in memory and on disk by mode and rounded coordinate.
actor IsochroneService {
    static let shared = IsochroneService()

    static let defaultCacheDirectory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Chizu/isochrone-cache", isDirectory: true)

    /// The public FOSSGIS server rejects more than 4 contours per request
    /// ("error_code 152: Exceeded max contours: 4"), so the bike's five
    /// rings are fetched as two concurrent requests and merged.
    static let maxContoursPerRequest = 4

    private static let endpoint = URL(string: "https://valhalla1.openstreetmap.de/isochrone")!
    private static let log = Logger(subsystem: "com.herclyon.chizu", category: "isochrone")
    private static let maxCacheEntries = 128
    private static let userAgent: String = {
        let ver = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.1"
        return "Chizu/\(ver) (com.herclyon.chizu)"
    }()

    private let session: URLSession
    private let diskCache: IsochroneDiskCache?
    private var cache: [CacheKey: [IsochroneRing]] = [:]
    private var cacheOrder: [CacheKey] = []
    private var inFlight: [CacheKey: Task<[IsochroneRing], Error>] = [:]
    private var inFlightWaiters: [CacheKey: Set<UUID>] = [:]

    private struct CacheKey: Hashable {
        var costing: String
        var point: GeoPoint
    }

    init(session: URLSession = .shared, cacheDirectory: URL? = IsochroneService.defaultCacheDirectory) {
        self.session = session
        self.diskCache = cacheDirectory.map { IsochroneDiskCache(directory: $0) }
    }

    private func dropWaiter(_ id: UUID, for key: CacheKey, task: Task<[IsochroneRing], Error>, cancelIfEmpty: Bool) {
        guard var waiters = inFlightWaiters[key] else { return }
        waiters.remove(id)
        if waiters.isEmpty {
            inFlightWaiters.removeValue(forKey: key)
            if cancelIfEmpty {
                task.cancel()
            }
        } else {
            inFlightWaiters[key] = waiters
        }
    }

    private func awaitShared(_ key: CacheKey, task: Task<[IsochroneRing], Error>) async throws -> [IsochroneRing] {
        let waiterId = UUID()
        inFlightWaiters[key, default: []].insert(waiterId)
        defer {
            dropWaiter(waiterId, for: key, task: task, cancelIfEmpty: false)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            Task { await self.dropWaiter(waiterId, for: key, task: task, cancelIfEmpty: true) }
        }
    }

    /// Rounds to 5 decimals (about 1 m): the request and the cache key use
    /// the same point, so a repeated tap on the same spot is a cache hit.
    static func rounded(_ p: GeoPoint) -> GeoPoint {
        GeoPoint(
            latitude: (p.latitude * 1e5).rounded() / 1e5,
            longitude: (p.longitude * 1e5).rounded() / 1e5
        )
    }

    /// Splits contours into the fewest requests the server allows, sized
    /// evenly: 3 rings -> [5,10,15]; 5 rings -> [5,10,15] + [20,25].
    static func chunked(_ minutes: [Int]) -> [[Int]] {
        guard !minutes.isEmpty else { return [] }
        let requests = (minutes.count + maxContoursPerRequest - 1) / maxContoursPerRequest
        let size = (minutes.count + requests - 1) / requests
        return stride(from: 0, to: minutes.count, by: size).map {
            Array(minutes[$0 ..< min($0 + size, minutes.count)])
        }
    }

    private func storeCached(_ rings: [IsochroneRing], for key: CacheKey) {
        if cache[key] == nil {
            cacheOrder.append(key)
        }
        cache[key] = rings
        while cacheOrder.count > Self.maxCacheEntries {
            let oldest = cacheOrder.removeFirst()
            cache.removeValue(forKey: oldest)
        }
    }

    private static func isTransientFallbackError(_ error: Error) -> Bool {
        guard let e = error as? IsochroneError else { return false }
        switch e {
        case .offline, .timedOut, .unreachable, .busy: return true
        case .server, .badResponse: return false
        }
    }

    func rings(for mode: TravelMode, from origin: GeoPoint) async throws -> [IsochroneRing] {
        guard let costing = mode.costing else { return [] }
        let point = Self.rounded(origin)
        let key = CacheKey(costing: costing, point: point)
        if let cached = cache[key] {
            Self.log.notice("cache hit (memory) \(costing, privacy: .public) at \(point.latitude, privacy: .public),\(point.longitude, privacy: .public)")
            return cached
        }
        let diskKey = IsochroneDiskCache.key(costing: costing, minutes: mode.ringMinutes, point: point)
        if let stored = diskCache?.load(diskKey) {
            storeCached(stored.rings, for: key)
            Self.log.notice("cache hit (disk) \(costing, privacy: .public) at \(point.latitude, privacy: .public),\(point.longitude, privacy: .public)")
            return stored.rings
        }
        if let existing = inFlight[key] {
            return try await awaitShared(key, task: existing)
        }

        let chunks = Self.chunked(mode.ringMinutes)
        let task = Task<[IsochroneRing], Error> {
            let start = ContinuousClock.now
            let parts = try await withThrowingTaskGroup(of: [IsochroneRing].self) { group in
                for minutes in chunks {
                    group.addTask { try await self.request(costing: costing, point: point, minutes: minutes) }
                }
                var all: [IsochroneRing] = []
                for try await part in group { all += part }
                return all
            }
            let rings = parts.sorted { $0.minutes < $1.minutes }
            let elapsed = start.duration(to: .now)
            let ms = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)

            let summary = rings.map { "\($0.minutes)min:\($0.pointCount)pts" }.joined(separator: " ")
            Self.log.notice("fetched \(costing, privacy: .public) at \(point.latitude, privacy: .public),\(point.longitude, privacy: .public) in \(ms, privacy: .public) ms over \(chunks.count, privacy: .public) request(s): \(summary, privacy: .public)")
            return rings
        }
        inFlight[key] = task
        do {
            let rings = try await awaitShared(key, task: task)
            if inFlight[key] == task {
                inFlight.removeValue(forKey: key)
            }
            try Task.checkCancellation()
            storeCached(rings, for: key)
            diskCache?.save(StoredIsochrone(key: diskKey, savedAt: Date(), rings: rings))
            return rings
        } catch {
            if inFlight[key] == task && (inFlightWaiters[key]?.isEmpty ?? true) {
                inFlight.removeValue(forKey: key)
            }
            if Self.isTransientFallbackError(error), let stale = diskCache?.load(diskKey, allowExpired: true) {
                Self.log.notice("using stale disk cache for \(costing, privacy: .public) after transient error: \(error.localizedDescription, privacy: .public)")
                storeCached(stale.rings, for: key)
                return stale.rings
            }
            throw error
        }
    }

    private nonisolated func request(costing: String, point: GeoPoint, minutes: [Int]) async throws -> [IsochroneRing] {
        let body: [String: Any] = [
            "locations": [["lat": point.latitude, "lon": point.longitude]],
            "costing": costing,
            "contours": minutes.map { ["time": $0] },
            "polygons": true,
        ]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        var components = URLComponents(url: Self.endpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "json", value: json)]

        var request = URLRequest(url: components.url!, timeoutInterval: 20)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            switch error.code {
            case .cancelled: throw CancellationError()
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed: throw IsochroneError.offline
            case .timedOut: throw IsochroneError.timedOut
            default:
                Self.log.error("request failed: \(error.localizedDescription, privacy: .public)")
                throw IsochroneError.unreachable
            }
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let detail = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let code = detail?["error_code"] as? Int
            let message = detail?["error"] as? String ?? String(decoding: data.prefix(200), as: UTF8.self)
            Self.log.error("HTTP \(status, privacy: .public) error_code \(code ?? -1, privacy: .public): \(message, privacy: .public)")
            if status == 429 { throw IsochroneError.busy }
            if status >= 500 { throw IsochroneError.unreachable }
            throw IsochroneError.server(code: code, message: message)
        }
        return try IsochroneParser.parse(data)
    }
}
