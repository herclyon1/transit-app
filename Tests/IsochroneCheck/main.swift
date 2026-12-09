// Command-line check for the isochrone parser and service.
// Run: Tests/IsochroneCheck/run.sh          (fixtures only)
//      Tests/IsochroneCheck/run.sh --live   (also hits the Valhalla server)
import Foundation

func check(_ cond: Bool, _ msg: String) { if !cond { print("FAIL: \(msg)"); exit(1) } }

// 1. Fixtures captured from valhalla1.openstreetmap.de at 34.69,135.50 on 2026-10-03.
let dir = CommandLine.arguments[1]
let ped = try IsochroneParser.parse(Data(contentsOf: URL(fileURLWithPath: dir + "/pedestrian-osaka.json")))
print("pedestrian fixture:", ped.map { "\($0.minutes)min:\($0.pointCount)pts" })
check(ped.map(\.minutes) == [5, 10, 15], "ped minutes ascending")
check(ped.map(\.pointCount) == [10, 17, 32], "ped point counts match python")
let bike4 = try IsochroneParser.parse(Data(contentsOf: URL(fileURLWithPath: dir + "/bicycle-4rings-osaka.json")))
print("bicycle 4-contour fixture:", bike4.map { "\($0.minutes)min:\($0.pointCount)pts" })
check(bike4.map(\.minutes) == [5, 10, 15, 20], "bike minutes ascending")

// 2. MultiPolygon with a hole, contours out of order.
let multi = #"{"type":"FeatureCollection","features":[{"properties":{"contour":10.0},"geometry":{"type":"MultiPolygon","coordinates":[[[[0,0],[1,0],[1,1],[0,0]],[[0.1,0.1],[0.2,0.1],[0.2,0.2],[0.1,0.1]]],[[[5,5],[6,5],[6,6],[5,5]]]]}},{"properties":{"contour":5.0},"geometry":{"type":"Polygon","coordinates":[[[0,0],[1,0],[1,1],[0,0]]]}}]}"#
let m = try IsochroneParser.parse(Data(multi.utf8))
check(m.map(\.minutes) == [5, 10], "multi sorted")
check(m[1].polygons.count == 2 && m[1].polygons[0].holes.count == 1, "multipolygon + hole kept")
check(m[0].polygons[0].exterior[1].longitude == 1 && m[0].polygons[0].exterior[1].latitude == 0, "lon/lat order")

// 3. Error body is not a FeatureCollection.
do { _ = try IsochroneParser.parse(Data(#"{"error_code":152,"error":"Exceeded max contours: 4"}"#.utf8)); check(false, "should throw") }
catch let e as IsochroneError { check(e == .badResponse, "badResponse"); print("error text:", e.errorDescription!) }
print(IsochroneError.server(code: 171, message: "").errorDescription!)

// 4. Request splitting under the server's 4-contour limit.
check(IsochroneService.chunked([5, 10, 15]) == [[5, 10, 15]], "walk is one request")
check(IsochroneService.chunked([5, 10, 15, 20, 25]) == [[5, 10, 15], [20, 25]], "bike is two even requests")
check(IsochroneService.chunked(TravelMode.transit.ringMinutes).isEmpty, "transit sends nothing")

// 4b. Persistent disk cache: round-trip across service restarts, corrupt-file self-heal, stale offline fallback.
do {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("chizu-iso-cache-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let disk = IsochroneDiskCache(directory: tmp)
    let origin = GeoPoint(latitude: 34.69, longitude: 135.50)
    let key = IsochroneDiskCache.key(costing: "pedestrian", minutes: TravelMode.walk.ringMinutes, point: origin)
    let now = Date()
    disk.save(StoredIsochrone(key: key, savedAt: now, rings: ped))
    check(disk.load(key, now: now)?.rings.map(\.minutes) == [5, 10, 15], "disk cache round-trips walk rings")
    check(disk.load(key, now: now.addingTimeInterval(IsochroneDiskCache.lifetime + 10)) == nil, "expired entry misses fresh load")
    check(disk.load(key, now: now.addingTimeInterval(IsochroneDiskCache.lifetime + 10), allowExpired: true)?.rings.map(\.minutes) == [5, 10, 15],
          "expired entry survives for offline/busy fallback")

    // Service initialized cold against the same disk directory serves the cached rings with zero network.
    let semCache = DispatchSemaphore(value: 0)
    var fromDisk: [IsochroneRing] = []
    Task {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 0.2
        let svc = IsochroneService(session: URLSession(configuration: cfg), cacheDirectory: tmp)
        fromDisk = (try? await svc.rings(for: .walk, from: origin)) ?? []
        semCache.signal()
    }
    semCache.wait()
    check(fromDisk.map(\.minutes) == [5, 10, 15], "cold IsochroneService serves persisted disk cache without network")

    // Corrupt JSON on disk is removed cleanly on load.
    try Data("{bad json".utf8).write(to: disk.url(for: key))
    check(disk.load(key) == nil && !FileManager.default.fileExists(atPath: disk.url(for: key).path), "corrupt isochrone cache file removed")
    print("disk cache: round-trip, expiry fallback, cold restart hit, corrupt self-heal ok")
}

guard CommandLine.arguments.contains("--live") else { print("ALL OFFLINE CHECKS PASSED"); exit(0) }

// 5. Live: the service itself, both modes (bike = two requests merged).
let sem = DispatchSemaphore(value: 0)
_ = Task {
    for mode in [TravelMode.walk, .bike] {
        let t0 = Date()
        let rings = try! await IsochroneService.shared.rings(for: mode, from: GeoPoint(latitude: 34.69, longitude: 135.50))
        print("live \(mode.rawValue) \(Int(Date().timeIntervalSince(t0) * 1000)) ms:", rings.map { "\($0.minutes)min:\($0.pointCount)pts" })
        check(rings.map(\.minutes) == mode.ringMinutes, "live \(mode) rings")
        let t1 = Date()
        _ = try! await IsochroneService.shared.rings(for: mode, from: GeoPoint(latitude: 34.690001, longitude: 135.500001))
        print("  repeat (cache) \(Int(Date().timeIntervalSince(t1) * 1000)) ms")
    }
    print("ALL CHECKS PASSED")
    sem.signal()
}
sem.wait()
