// Command-line check for the transit grid, refinement and contouring.
// Run: Tests/TransitCheck/run.sh
import Foundation

func check(_ cond: Bool, _ msg: String) { if !cond { print("FAIL: \(msg)"); exit(1) } }

// Child mode for check 8: `--hammer <ledger file> <identifier> <count>` records
// one request at a time through the shared, locked ledger file.
if CommandLine.arguments.count == 5, CommandLine.arguments[1] == "--hammer" {
    let store = LedgerStore(url: URL(fileURLWithPath: CommandLine.arguments[2]))
    for _ in 0 ..< Int(CommandLine.arguments[4])! {
        store.update { $0.record(CommandLine.arguments[3], count: 1, now: Date()) }
    }
    exit(0)
}

// 1. Grid: about 400 coarse points inside 15 km, ~1.33 km apart.
let umeda = GeoPoint(latitude: 34.7025, longitude: 135.4959)
let grid = TransitGrid(origin: umeda)
let coarse = grid.coarseQueryNodes
print("grid spacing \(String(format: "%.3f", TransitGrid.spacingKm)) km, half \(grid.half), fine size \(grid.size), coarse points \(coarse.count)")
check((380 ... 420).contains(coarse.count), "about 400 coarse points")
let r = TransitGrid.ratio
check(coarse.allSatisfy { $0.x % r == 0 && $0.y % r == 0 }, "coarse nodes on every ratio-th fine index")
let east = grid.coordinate(x: Double(grid.centre + r), y: Double(grid.centre))
let dxKm = (east.longitude - umeda.longitude) * 111.32 * cos(umeda.latitude * .pi / 180)
check(abs(dxKm - TransitGrid.spacingKm) < 1e-9 && east.latitude == umeda.latitude, "one coarse step east is one spacing")
check(grid.distanceKm(0, grid.centre) > TransitGrid.radiusKm, "border is outside the radius")

// 2. Marching squares on a cone v = r: each level is one CCW disc of radius level.
let w = 41
var cone = [Double](repeating: 0, count: w * w)
for y in 0 ..< w { for x in 0 ..< w { cone[y * w + x] = Double(((x - 20) * (x - 20) + (y - 20) * (y - 20))).squareRoot() } }
for level in [5.0, 12.5, 19.0] {
    let polys = MarchingSquares.polygons(values: cone, width: w, height: w, level: level) { GeoPoint(latitude: $1, longitude: $0) }
    check(polys.count == 1 && polys[0].holes.isEmpty, "cone level \(level): one disc")
    let loop = polys[0].exterior.map { (x: $0.longitude, y: $0.latitude) }
    let area = MarchingSquares.signedArea(loop)
    let ratio = area / (Double.pi * level * level)
    print("cone level \(level): \(loop.count) vertices, area / pi r^2 = \(String(format: "%.3f", ratio))")
    check(area > 0 && ratio > 0.95 && ratio < 1.0, "disc area close to pi r^2 and CCW")
}

// 3. Annulus: low values on a ring, high in the middle -> one polygon with one hole.
var ring = [Double](repeating: 50, count: w * w)
for y in 0 ..< w { for x in 0 ..< w {
    let r = Double(((x - 20) * (x - 20) + (y - 20) * (y - 20))).squareRoot()
    ring[y * w + x] = abs(r - 10) * 3
} }
let annulus = MarchingSquares.polygons(values: ring, width: w, height: w, level: 9) { GeoPoint(latitude: $1, longitude: $0) }
check(annulus.count == 1 && annulus[0].holes.count == 1, "annulus has one hole")
let hole = annulus[0].holes[0].map { (x: $0.longitude, y: $0.latitude) }
check(MarchingSquares.signedArea(hole) < 0, "hole runs clockwise")
check(MarchingSquares.contains(annulus[0].exterior.map { (x: $0.longitude, y: $0.latitude) }, (x: 20, y: 20)), "hole centre inside the exterior")
print("annulus: exterior \(annulus[0].exterior.count) vertices, hole \(annulus[0].holes[0].count)")

// 4. Two separate islands, saddle cell between them, and values exactly on the level.
var islands = [Double](repeating: 40, count: 7 * 7)
islands[2 * 7 + 2] = 10; islands[4 * 7 + 4] = 10; islands[3 * 7 + 3] = 20 // exactly on level 20
let two = MarchingSquares.polygons(values: islands, width: 7, height: 7, level: 20) { GeoPoint(latitude: $1, longitude: $0) }
check(two.count == 2, "two islands stay apart (saddle resolved by the mean)")
let joined = MarchingSquares.polygons(values: islands, width: 7, height: 7, level: 31) { GeoPoint(latitude: $1, longitude: $0) }
check(joined.count == 1, "higher level joins them")

// 5. Field: refinement picks every cell a ring 20...35 runs through,
// contours give 16 nested rings.
var field = TransitField(grid: grid)
for (x, y) in coarse { field[x, y] = .minutes(grid.distanceKm(x, y) * 2.4) } // 35 min at ~14.6 km
let ringCells = field.refineCells()
let refine = field.refineNodes(cells: ringCells)
print("synthetic field: ring cells \(ringCells.count), refine nodes \(refine.count), fine spacing \(String(format: "%.0f", TransitGrid.fineKm * 1000)) m")
check(!refine.isEmpty && refine.allSatisfy { !($0.x % r == 0 && $0.y % r == 0) }, "refine nodes are new fine nodes")
func cornerKm(_ c: (x: Int, y: Int)) -> [Double] {
    [grid.distanceKm(c.x, c.y), grid.distanceKm(c.x + r, c.y), grid.distanceKm(c.x, c.y + r), grid.distanceKm(c.x + r, c.y + r)]
}
check(ringCells.allSatisfy { cornerKm($0).max()! * 2.4 > 20 }, "cells wholly under 20 minutes are not refined")
check(ringCells.allSatisfy { cornerKm($0).min()! * 2.4 <= 35 }, "cells wholly over 35 minutes are not refined")
let mid = ringCells.filter { cornerKm($0).allSatisfy { $0 * 2.4 > 20 && $0 * 2.4 <= 35 } }
check(!mid.isEmpty, "cells crossed only by the 25 or 30 ring are refined too")
check(ringCells.allSatisfy { c in TransitField.levels.contains { l in cornerKm(c).min()! * 2.4 <= Double(l) && cornerKm(c).max()! * 2.4 > Double(l) } }, "every refined cell has a ring through it")
// Departure: the next Wednesday 10:00 Tokyo, strictly after now.
let iso = ISO8601DateFormatter()
for (now, want) in [("2026-10-03T07:20:00+09:00", "2026-10-07T01:00:00Z"), ("2026-10-07T09:59:00+09:00", "2026-10-07T01:00:00Z"),
                    ("2026-10-07T10:00:00+09:00", "2026-10-14T01:00:00Z"), ("2026-10-06T23:59:00Z", "2026-10-07T01:00:00Z"), ("2026-10-07T01:30:00Z", "2026-10-14T01:00:00Z")] {
    check(iso.string(from: TransitSchedule.departure(after: iso.date(from: now)!)) == want, "departure after \(now) is \(want)")
}
check(Set(refine.map { grid.index($0.x, $0.y) }).count == refine.count, "no node asked twice")
// Priority: the ~0.44 km lattice of every cell comes before any ~0.22 km node.
let firstOdd = refine.firstIndex { $0.x % 2 == 1 || $0.y % 2 == 1 }!
check(refine[..<firstOdd].allSatisfy { $0.x % 2 == 0 && $0.y % 2 == 0 } && refine[firstOdd...].allSatisfy { $0.x % 2 == 1 || $0.y % 2 == 1 }, "0.44 km pass first")
// Only the 0.44 km pass answered: odd nodes interpolate from 0.44 km cells.
var half = field
for n in refine[..<firstOdd] { half[n.x, n.y] = .minutes(grid.distanceKm(n.x, n.y) * 2.4 + 3) }
let probe = refine[firstOdd]
let ax = probe.x - probe.x % 2, ay = probe.y - probe.y % 2
func hv(_ x: Int, _ y: Int) -> Double { if case let .minutes(m) = half[x, y] { return m }; return -1 }
let expect = (hv(ax, ay) * Double(ax + 2 - probe.x) + hv(ax + 2, ay) * Double(probe.x - ax)) / 2 * Double(ay + 2 - probe.y) / 2
    + (hv(ax, ay + 2) * Double(ax + 2 - probe.x) + hv(ax + 2, ay + 2) * Double(probe.x - ax)) / 2 * Double(probe.y - ay) / 2
check(abs(half.value(probe.x, probe.y) - expect) < 1e-9, "unasked fine node uses the answered 0.44 km cell")
check(half.spacing(of: ringCells) == [2: ringCells.count], "spacing: all ring cells at 0.44 km")
var full = half
for n in refine[firstOdd...] { full[n.x, n.y] = .noRoute }
check(full.spacing(of: ringCells) == [1: ringCells.count] && field.spacing(of: ringCells) == [r: ringCells.count], "spacing: 0.22 km when complete, coarse when nothing came")
let rings = field.rings()
check(rings.map(\.minutes) == [20, 25, 30, 35], "rings at 20, 25, 30, 35")
for r in rings {
    check(r.polygons.count == 1, "ring \(r.minutes) is one polygon")
}
let r20 = rings[0].polygons[0].exterior, r35 = rings[3].polygons[0].exterior
func meanKm(_ pts: [GeoPoint]) -> Double {
    pts.map { p in
        let dy = (p.latitude - umeda.latitude) * 111.32
        let dx = (p.longitude - umeda.longitude) * 111.32 * cos(umeda.latitude * .pi / 180)
        return (dx * dx + dy * dy).squareRoot()
    }.reduce(0, +) / Double(pts.count)
}
print("ring 20 mean radius \(String(format: "%.2f", meanKm(r20))) km (expect \(String(format: "%.2f", 20 / 2.4))), ring 35 \(String(format: "%.2f", meanKm(r35))) km (expect \(String(format: "%.2f", 35 / 2.4)))")
check(abs(meanKm(r20) - 20 / 2.4) < 0.3, "ring 20 at the right distance")
check(abs(meanKm(r35) - 35 / 2.4) < 0.5, "ring 35 at the right distance")
// A no-route node inside the 20-minute area punches a dent, not a crash.
field[grid.centre + r, grid.centre] = .noRoute
check(field.rings()[0].polygons[0].holes.count == 1, "a no-route node becomes a hole")

// 5b. Speckle: pieces and holes under the minimum area are dropped, the
// piece around the kept point stays however small.
var speck = [Double](repeating: 40, count: 9 * 9)
speck[2 * 9 + 2] = 10            // lone node: a small island
for y in 4 ... 7 { for x in 4 ... 7 { speck[y * 9 + x] = 10 } }
speck[5 * 9 + 5] = 40            // a pin-hole inside the big piece... (one node)
let all = MarchingSquares.polygons(values: speck, width: 9, height: 9, level: 20) { GeoPoint(latitude: $1, longitude: $0) }
check(all.count == 2 && all.contains { $0.holes.count == 1 }, "without a minimum: island, piece and hole")
let clean = MarchingSquares.polygons(values: speck, width: 9, height: 9, level: 20, minArea: 1.5) { GeoPoint(latitude: $1, longitude: $0) }
check(clean.count == 1 && clean[0].holes.isEmpty, "minimum drops the island and the hole")
let kept = MarchingSquares.polygons(values: speck, width: 9, height: 9, level: 20, minArea: 1.5, keep: [(x: 2, y: 2)]) { GeoPoint(latitude: $1, longitude: $0) }
check(kept.count == 2, "the piece around the tapped point stays")

// 5c. Outer ring: a field that keeps growing past 15 km contours through
// the seam without a pinch, and a fast far station stands alone.
func kmFromOrigin(_ p: GeoPoint) -> Double {
    let dy = (p.latitude - umeda.latitude) * 111.32
    let dx = (p.longitude - umeda.longitude) * 111.32 * cos(umeda.latitude * .pi / 180)
    return (dx * dx + dy * dy).squareRoot()
}
var slowMain = TransitField(grid: grid)
for (x, y) in coarse { slowMain[x, y] = .minutes(grid.distanceKm(x, y) * 1.5) } // 35 min at 23.3 km
var slowOuter = OuterField(grid: grid)
for n in slowOuter.coarseQueryNodes { slowOuter[n.i, n.j] = .minutes(slowOuter.distanceKm(i: n.i, j: n.j) * 1.5) }
print("outer lattice k \(slowOuter.k), coarse outer nodes \(slowOuter.coarseQueryNodes.count), raster \(slowOuter.rasterSize)")
let ringsStart = Date()
let slowRaster = ReachRaster(inner: slowMain, outer: slowOuter)
let rasterMs = Int(Date().timeIntervalSince(ringsStart) * 1000)
let slowRings = slowRaster.rings()
print("raster \(slowRaster.size)x\(slowRaster.size) built in \(rasterMs) ms, \(TransitField.levels.count) rings in \(Int(Date().timeIntervalSince(ringsStart) * 1000) - rasterMs) ms (unoptimized build)")
let slow35 = slowRings.first { $0.minutes == 35 }!
let radii = slow35.polygons[0].exterior.map(kmFromOrigin)
print("seam check: ring 35 polygons \(slow35.polygons.count), radius min \(String(format: "%.1f", radii.min()!)) max \(String(format: "%.1f", radii.max()!)) km (expect 23.3)")
check(slow35.polygons.count == 1 && slow35.polygons[0].holes.isEmpty, "one ring 35 across the 15 km seam")
check(radii.min()! > 21.5 && radii.max()! < 25, "no pinch at the seam")

var fastOuter = OuterField(grid: grid)
for n in fastOuter.coarseQueryNodes { fastOuter[n.i, n.j] = .minutes(fastOuter.distanceKm(i: n.i, j: n.j) * 2.4) }
let far = fastOuter.coarseQueryNodes.first { abs(fastOuter.distanceKm(i: $0.i, j: $0.j) - 35) < 2.5 }!
fastOuter[far.i, far.j] = .minutes(25)
for (di, dj) in [(2, 0), (-2, 0), (0, 2), (0, -2)] { fastOuter[far.i + di, far.j + dj] = .minutes(40) } // station area
let farPoint = fastOuter.coordinate(i: far.i, j: far.j)
let fastRaster = ReachRaster(inner: field, outer: fastOuter)
let fast35 = fastRaster.rings().first { $0.minutes == 35 }!
let island = fast35.polygons.filter { MarchingSquares.contains($0.exterior.map { (x: $0.longitude, y: $0.latitude) }, (x: farPoint.longitude, y: farPoint.latitude)) }
print("far station at \(String(format: "%.1f", kmFromOrigin(farPoint))) km: ring 35 polygons \(fast35.polygons.count), around the station \(island.count), field there \(String(format: "%.1f", fastRaster.minutes(at: farPoint)))")
check(fast35.polygons.count >= 2 && island.count == 1, "far fast station is its own piece")
check(abs(fastRaster.minutes(at: farPoint) - 25) < 0.01, "raster value at a node is the node's minutes")
// A measured far station laid onto the raster survives the 1 km2 filter
// even when only the station itself is inside 35 minutes.
let station = GeoPoint(latitude: 34.9858, longitude: 135.7588) // Kyoto Station, 39.6 km
let bare = OuterField(grid: grid)
let withStation = ReachRaster(inner: field, outer: bare, overrides: [(station, 33)])
let stationRings = withStation.rings()
check(stationRings.first { $0.minutes == 35 }!.polygons.count == 2, "a 33-min far station keeps its own small piece")
check(abs(withStation.minutes(at: station) - 33) < 8, "station minutes land on the nearest raster node")
check(ReachRaster(inner: field, outer: bare).rings().first { $0.minutes == 35 }!.polygons.count == 1, "without it, nothing far")
#if os(macOS)
// As a station hit, the raster alone may miss the exact spot (snapped to a
// node away); the walking disc puts it back: 35 - 33 = 2 minutes,
// 160 m around the station, in the 35 ring.
let kyoto = Station(name: "Kyoto Station", latitude: station.latitude, longitude: station.longitude)
let asHit = ReachRaster(inner: field, outer: bare, stations: [(station, 33)])
let withDiscs = TransitReachService.withStationDiscs(asHit.rings(), hits: [(kyoto, 33)])
func covers(_ ring: IsochroneRing?, _ p: GeoPoint) -> Bool {
    ring?.polygons.contains { MarchingSquares.contains($0.exterior.map { (x: $0.longitude, y: $0.latitude) }, (x: p.longitude, y: p.latitude)) } ?? false
}
check(covers(withDiscs.first { $0.minutes == 35 }, station), "a far station hit is drawn at its own position")
check(!covers(withDiscs.first { $0.minutes == 30 }, station), "but not in a ring before its own minutes")
let off = GeoPoint(latitude: station.latitude + 0.3 / 111.32, longitude: station.longitude) // 300 m north
check(!covers(withDiscs.first { $0.minutes == 35 }, off) || covers(asHit.rings().first { $0.minutes == 35 }, off), "the disc is only the 2-minute walk")
print("Kyoto Station hit at 33 min: inside the 35-min ring at its own position")
#endif

// 5d. Result cache on disk: round trip, rule change, expiry.
let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("chizu-reach-cache-\(getpid())")
let disk = ReachDiskCache(directory: cacheDir)
let key = ReachDiskCache.key(origin: umeda, departureRule: TransitSchedule.rule)
var cachedReach = TransitReach(rings: rings, coarse: RoundStats(points: 400), refine: RoundStats(), round3: RoundStats(),
                               totalMs: 1234, firstDrawMs: 300, coarseMinutes: [1, 2])
cachedReach.stationHits = [("Kyoto Station", 29)]
let farHit = (GeoPoint(latitude: 34.9853, longitude: 135.7583), 29.0)
let saved = Date()
disk.save(StoredReach(key: key, savedAt: saved, origin: umeda, reach: cachedReach, field: field, stationMinutes: [farHit], overrides: []))
let back = disk.load(key)!.reach()
check(back.fromCache && back.rings.map(\.minutes) == rings.map(\.minutes) && back.rings.map(\.pointCount) == rings.map(\.pointCount), "rings survive the disk")
let liveRaster = ReachRaster(inner: field, outer: OuterField(grid: grid), stations: [farHit])
let probes = [GeoPoint(latitude: 34.75, longitude: 135.52), GeoPoint(latitude: 34.66, longitude: 135.45), farHit.0]
check(probes.allSatisfy { abs(back.raster!.minutes(at: $0) - liveRaster.minutes(at: $0)) < 1e-9 }, "rebuilt field gives the same minutes")
check(back.stationHits.first?.name == "Kyoto Station" && back.totalMs == 1234, "stats survive the disk")
let otherRule = ReachDiskCache.key(origin: umeda, departureRule: "at-2026-10-07T01:00:00Z")
check(otherRule != key && disk.load(otherRule) == nil, "another departure rule misses")
check(key.hasPrefix(ReachDiskCache.samplingRule + "|"), "the sampling rule version is part of the key")
check(disk.load(key, now: saved.addingTimeInterval(ReachDiskCache.lifetime - 60)) != nil, "kept for almost a week")
check(disk.load(key, now: saved.addingTimeInterval(ReachDiskCache.lifetime + 1)) == nil && disk.load(key) == nil, "gone after a week (file removed)")
// A file whose stored key differs (an older rule hashed to the same name) is not used.
var stale = StoredReach(key: key, savedAt: saved, origin: umeda, reach: cachedReach, field: field, stationMinutes: [], overrides: [])
stale.key = "old-rule|" + key
try! JSONEncoder().encode(stale).write(to: disk.url(for: key))
check(disk.load(key) == nil, "an entry written under another rule is ignored")
// Corrupt JSON file on disk is cleaned up on load.
try! Data("not-json".utf8).write(to: disk.url(for: key))
check(disk.load(key) == nil && !FileManager.default.fileExists(atPath: disk.url(for: key).path), "corrupt cache file is removed")
try? FileManager.default.removeItem(at: cacheDir)
print("result cache: round trip, rule change, expiry ok")

// 6. Quota ledger.
// Incomplete taps are not cached: any round short of quota counts.
var fullRound = RoundStats(points: 10); fullRound.ok = 10
var short = fullRound; short.skipped = 3
var lost = fullRound; lost.unanswered = 1
check(TransitReach.isComplete(coarse: fullRound, refine: fullRound, round3: fullRound), "all rounds answered: complete")
check(!TransitReach.isComplete(coarse: fullRound, refine: short, round3: fullRound) && !TransitReach.isComplete(coarse: fullRound, refine: fullRound, round3: lost)
      && !TransitReach.isComplete(coarse: lost, refine: fullRound, round3: fullRound), "a round short of quota: incomplete")

var ledger = QuotaLedger()
let t0 = Date()
ledger.record("a", count: 30, now: t0)
check(ledger.remaining("a", now: t0) == 20 && ledger.remaining("b", now: t0) == 50, "per-identifier counts")
check(ledger.remaining("a", now: t0.addingTimeInterval(63)) == 50, "window slides")
ledger.block("b", seconds: 40, now: t0)
check(ledger.remaining("b", now: t0.addingTimeInterval(30)) == 0 && ledger.remaining("b", now: t0.addingTimeInterval(42)) == 50, "throttle block until reset")
let data = try JSONEncoder().encode(ledger)
check(try JSONDecoder().decode(QuotaLedger.self, from: data).remaining("a", now: t0) == 20, "ledger survives encoding")
// The 600 s window: 400 requests, however they spread over the minutes.
var long = QuotaLedger()
for m in 0 ..< 8 { long.record("c", count: 50, now: t0.addingTimeInterval(Double(m) * 63)) }
let t8 = t0.addingTimeInterval(8 * 63)
check(long.remaining("c", now: t8) == 0, "400 in 600 s: none left although the last minute is clear")
check(long.remaining("c", now: t0.addingTimeInterval(603)) == 50, "first minute leaves the 600 s window")

// 7. Helper output with nulls decodes.
let out = try JSONDecoder().decode(HelperOutput.self, from: Data(#"{"identifier":"com.herclyon.chizu.eta1","elapsedMs":800,"results":[{"minutes":12.5},{"minutes":null,"error":"throttled","detail":"quota resets in 26 s","resetSeconds":26},{"minutes":null,"error":"notFound","detail":"no transit route"}]}"#.utf8))
check(out.results.count == 3 && out.results[0].minutes == 12.5 && out.results[1].resetSeconds == 26 && out.results[2].error == "notFound", "helper output")

// 8. Two processes writing the same ledger file at once lose nothing
// (the bug before: each Chizu kept its own copy and the last save won).
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chizu-ledger-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let ledgerFile = dir.appendingPathComponent("quota-ledger.json")
let me = URL(fileURLWithPath: CommandLine.arguments[0])
let children = (0 ..< 2).map { _ -> Process in
    let p = Process()
    p.executableURL = me
    p.arguments = ["--hammer", ledgerFile.path, "com.herclyon.chizu.eta1", "300"]
    try! p.run()
    return p
}
children.forEach { $0.waitUntilExit() }
let shared = LedgerStore(url: ledgerFile).read()
let used = QuotaLedger.perWindow - shared.remaining("com.herclyon.chizu.eta1", now: Date())
let recorded = shared.uses["com.herclyon.chizu.eta1"]?.count ?? 0
print("two processes x 300 records -> \(recorded) in the shared ledger")
check(recorded == 600 && used == 50, "no lost updates across processes")
try? FileManager.default.removeItem(at: dir)

// 9. Offline MLIT Japan station catalog: fast, passenger-ranked, 300 m deduped, zero MapKit calls.
let catalogURL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Data/jp-stations.json")
let catalog = StationIndex.loadCatalog(from: catalogURL)
check(catalog.count > 8000, "bundled Japan MLIT catalog has >8000 stations (got \(catalog.count))")
let stDir = FileManager.default.temporaryDirectory.appendingPathComponent("chizu-stations-\(getpid())")
let stIndex = StationIndex(directory: stDir, catalogURL: catalogURL)
let stSema = DispatchSemaphore(value: 0)
var stOut: ([Station], StationReport) = ([], StationReport())
Task {
    stOut = await stIndex.stations(around: umeda, fromKm: TransitGrid.radiusKm, toKm: OuterField.radiusKm)
    stSema.signal()
}
stSema.wait()
try? FileManager.default.removeItem(at: stDir)
check(stOut.1.searched == 0 && stOut.1.cached == 1, "Japan station lookup uses offline catalog (0 MapKit searches)")
check(stOut.0.first?.name == "京都", "Kyoto ranks #1 by MLIT passenger volume in 15-45 km around Umeda (got \(stOut.0.first?.name ?? "nil"))")
let sanno = stOut.0.filter { StationIndex.distanceKm($0.point, GeoPoint(latitude: 34.6946, longitude: 135.1950)) < 0.3 }
check(sanno.count == 1 && sanno[0].name == "三ノ宮", "300 m dedup keeps highest-pax 三ノ宮 only")
let urumqi = GeoPoint(latitude: 43.8256, longitude: 87.6168)
check(StationIndex.filterAndDedup(catalog, around: urumqi, fromKm: 0, toKm: 45).isEmpty, "outside Japan produces 0 offline hits")
print("offline station catalog: \(catalog.count) JP stations, \(stOut.0.count) in 15-45 km around Umeda (#1 \(stOut.0[0].name)) in \(stOut.1.ms) ms")

#if os(macOS)
check(TransitReachService.poolLimit >= 256, "5-03: poolLimit raised to >= 256 (got \(TransitReachService.poolLimit))")
check(TransitReachService.helpersAtOnce >= 32, "5-03: helpersAtOnce raised to >= 32 (got \(TransitReachService.helpersAtOnce))")
#endif

print("ALL TRANSIT CHECKS PASSED")
