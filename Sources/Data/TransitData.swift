import Foundation
import os

// Public-transport reach from a tapped point, built only on Apple's own
// MapKit (MKDirections.calculateETA with .transit), which covers Osaka's
// trains and buses for free.
//
// 1. A regular grid (~400 points, ~1.33 km apart, radius 15 km) is laid
//    around the tapped point and each point's transit minutes are fetched.
// 2. The coarse result is drawn at once. Then grid cells whose corners
//    straddle 20-35 minutes (or have no answer) are split 2x2, the new
//    points are fetched in the background, and the map is redrawn.
// 3. Marching squares turns the grid into one isochrone per minute
//    (20, 21, ... 35), drawn as nested fading rings like walking/cycling.
//
// Apple throttles ETA requests per code-signing identifier: 50 per 60 s
// ("BurstThrottler", keyed on "app:<identifier>"). The app therefore ships
// the same small eta-helper executable twenty times under different
// identifiers (Contents/Helpers/eta1 ... eta20, see
// Scripts/embed-eta-helpers.sh), signs 80 more copies in the background at
// launch (100 identifiers, 5000 requests a minute), and keeps a
// per-identifier ledger in a file shared by every running Chizu.

// MARK: - Grid

/// A square grid centred on the origin. Coarse nodes sit at even indices of
/// a fine grid with half the spacing; the fine grid is what gets contoured.
struct TransitGrid: Sendable {
    static let radiusKm = 15.0
    static let targetPoints = 400.0
    /// Spacing that puts about `targetPoints` coarse nodes inside the radius.
    static let spacingKm = (Double.pi * radiusKm * radiusKm / targetPoints).squareRoot()

    let origin: GeoPoint
    /// Coarse nodes run -half ... half on each axis; the outermost ring is
    /// beyond the radius, so every contour closes inside the grid.
    let half: Int
    let latStep: Double
    let lonStep: Double

    init(origin: GeoPoint) {
        self.origin = origin
        half = Int((Self.radiusKm / Self.spacingKm).rounded(.up)) + 1
        latStep = Self.spacingKm / 111.32
        lonStep = Self.spacingKm / (111.32 * cos(origin.latitude * .pi / 180))
    }

    /// Nodes per side of the fine grid.
    var size: Int { 4 * half + 1 }
    var centre: Int { 2 * half }

    func index(_ x: Int, _ y: Int) -> Int { y * size + x }

    /// Fine-grid node to coordinate (x grows east, y grows north).
    func coordinate(x: Double, y: Double) -> GeoPoint {
        GeoPoint(
            latitude: origin.latitude + (y - Double(centre)) / 2 * latStep,
            longitude: origin.longitude + (x - Double(centre)) / 2 * lonStep
        )
    }

    /// Distance from the origin in km, for a fine-grid node.
    func distanceKm(_ x: Int, _ y: Int) -> Double {
        let dx = Double(x - centre) / 2, dy = Double(y - centre) / 2
        return (dx * dx + dy * dy).squareRoot() * Self.spacingKm
    }

    /// Coarse nodes inside the radius, excluding the origin itself
    /// (its travel time is 0 by definition), as fine-grid (x, y).
    var coarseQueryNodes: [(x: Int, y: Int)] {
        var nodes: [(x: Int, y: Int)] = []
        for y in stride(from: 0, to: size, by: 2) {
            for x in stride(from: 0, to: size, by: 2) where !(x == centre && y == centre) {
                if distanceKm(x, y) <= Self.radiusKm { nodes.append((x, y)) }
            }
        }
        return nodes
    }
}

/// What is known about one grid node.
enum NodeState: Sendable, Equatable {
    case unasked
    case minutes(Double)
    /// Apple answered but there is no transit route (sea, no service) or the
    /// query failed outright: drawn as "over the limit".
    case noRoute
    /// Never answered because the minute's quota ran out.
    case unanswered
}

/// Grid values and the refine/contour steps.
struct TransitField: Sendable {
    /// Minutes given to nodes that cannot be reached, failed, or were never
    /// asked: past the last isochrone, so they count as "over 35 minutes".
    static let overLimit = 45.0
    static let solidMinutes = 20
    static let limitMinutes = 35
    static var levels: [Int] { Array(solidMinutes ... limitMinutes) }

    let grid: TransitGrid
    var states: [NodeState]

    init(grid: TransitGrid) {
        self.grid = grid
        states = Array(repeating: .unasked, count: grid.size * grid.size)
        states[grid.index(grid.centre, grid.centre)] = .minutes(0)
    }

    subscript(x: Int, y: Int) -> NodeState {
        get { states[grid.index(x, y)] }
        set { states[grid.index(x, y)] = newValue }
    }

    private func coarseValue(_ x: Int, _ y: Int) -> Double {
        if case let .minutes(m) = self[x, y] { return m }
        return Self.overLimit
    }

    /// Value used for contouring. Coarse nodes without an answer count as
    /// over the limit; fine nodes that were not (successfully) asked are
    /// interpolated from the coarse corners around them, so an un-refined
    /// cell contours exactly like the coarse grid would.
    func value(_ x: Int, _ y: Int) -> Double {
        switch self[x, y] {
        case let .minutes(m): return m
        case .noRoute: return Self.overLimit
        case .unasked, .unanswered:
            if x % 2 == 0 && y % 2 == 0 { return Self.overLimit }
            if x % 2 == 1 && y % 2 == 0 { return (coarseValue(x - 1, y) + coarseValue(x + 1, y)) / 2 }
            if x % 2 == 0 && y % 2 == 1 { return (coarseValue(x, y - 1) + coarseValue(x, y + 1)) / 2 }
            return (coarseValue(x - 1, y - 1) + coarseValue(x + 1, y - 1) + coarseValue(x - 1, y + 1) + coarseValue(x + 1, y + 1)) / 4
        }
    }

    /// Fine nodes to fetch in the second round: the five new nodes of every
    /// coarse cell whose corners straddle the 20-35 minute band (a corner
    /// with no answer counts as over the limit). The list is in priority
    /// order, since the minute's quota may not cover all of it: cells on the
    /// outer edge (straddling 35, or next to a no-answer corner) first, then
    /// cells on the solid 20-minute edge, then the fading band between.
    func refineNodes() -> [(x: Int, y: Int)] {
        var cells: [(x: Int, y: Int, tier: Int, distance: Double)] = []
        for cy in stride(from: 0, to: grid.size - 1, by: 2) {
            for cx in stride(from: 0, to: grid.size - 1, by: 2) {
                let corners = [coarseValue(cx, cy), coarseValue(cx + 2, cy), coarseValue(cx, cy + 2), coarseValue(cx + 2, cy + 2)]
                let lo = corners.min()!, hi = corners.max()!
                guard lo <= Double(Self.limitMinutes), hi >= Double(Self.solidMinutes), lo < hi else { continue }
                let tier = hi > Double(Self.limitMinutes) ? 0 : lo <= Double(Self.solidMinutes) ? 1 : 2
                cells.append((cx, cy, tier, grid.distanceKm(cx + 1, cy + 1)))
            }
        }
        cells.sort { ($0.tier, $0.distance) < ($1.tier, $1.distance) }
        var seen = Set<Int>()
        var nodes: [(x: Int, y: Int)] = []
        for c in cells {
            for (dx, dy) in [(1, 0), (0, 1), (2, 1), (1, 2), (1, 1)] {
                let x = c.x + dx, y = c.y + dy
                guard self[x, y] == .unasked, seen.insert(grid.index(x, y)).inserted else { continue }
                nodes.append((x, y))
            }
        }
        return nodes
    }

    /// Pieces and holes smaller than this are dropped: they read as
    /// speckle, not as reach.
    static let minPieceKm2 = 1.0

    /// One ring per level (20 ... 35), innermost first.
    func rings() -> [IsochroneRing] {
        let n = grid.size
        var values = [Double](repeating: Self.overLimit, count: n * n)
        for y in 0 ..< n { for x in 0 ..< n { values[y * n + x] = value(x, y) } }
        let cellKm = TransitGrid.spacingKm / 2
        let minArea = Self.minPieceKm2 / (cellKm * cellKm)
        let centre = Double(grid.centre)
        return Self.levels.compactMap { level in
            let polygons = MarchingSquares.polygons(
                values: values, width: n, height: n, level: Double(level),
                minArea: minArea, keep: (x: centre, y: centre)
            ) { x, y in
                grid.coordinate(x: x, y: y)
            }
            return polygons.isEmpty ? nil : IsochroneRing(minutes: level, polygons: polygons)
        }
    }
}

// MARK: - Marching squares

/// Filled iso-regions {value <= level} of a regular grid, traced as closed
/// polygons with holes. Values are linearly interpolated along cell edges;
/// the two saddle cases are resolved by the cell's mean value. The grid's
/// border must lie outside the region so every boundary closes.
enum MarchingSquares {
    typealias Point = (x: Double, y: Double)

    /// Edge ids: horizontal edge (x,y)-(x+1,y) is 2*(y*w+x), vertical edge
    /// (x,y)-(x,y+1) is 2*(y*w+x)+1.
    /// Exteriors and holes smaller than `minArea` (grid units squared) are
    /// dropped, except an exterior around `keep` (the tapped point).
    static func polygons(
        values raw: [Double], width w: Int, height h: Int, level: Double,
        minArea: Double = 0, keep: Point? = nil,
        coordinate: (Double, Double) -> GeoPoint
    ) -> [IsochronePolygon] {
        // A value exactly on the level would put an edge point on a corner
        // and make segments degenerate; nudge it just outside.
        let values = raw.map { $0 == level ? $0 + 1e-6 : $0 }
        func v(_ x: Int, _ y: Int) -> Double { values[y * w + x] }
        func inside(_ x: Int, _ y: Int) -> Bool { v(x, y) <= level }

        // Point on an edge, in grid units.
        func point(onEdge id: Int) -> Point {
            let base = id / 2, x = base % w, y = base / w
            let (x2, y2) = id % 2 == 0 ? (x + 1, y) : (x, y + 1)
            let a = v(x, y), b = v(x2, y2)
            let t = (level - a) / (b - a)
            return (Double(x) + t * Double(x2 - x), Double(y) + t * Double(y2 - y))
        }

        // next[startEdge] = endEdge, each segment oriented with the inside
        // region on its left, so exteriors run counter-clockwise and holes
        // clockwise.
        var next: [Int: Int] = [:]
        for y in 0 ..< h - 1 {
            for x in 0 ..< w - 1 {
                let c = [(x, y), (x + 1, y), (x + 1, y + 1), (x, y + 1)] // bl, br, tr, tl
                let ins = c.map { inside($0.0, $0.1) }
                var code = 0
                for (k, i) in ins.enumerated() where i { code |= 1 << k }
                if code == 0 || code == 15 { continue }
                // Cell edges: 0 bottom (bl-br), 1 right (br-tr), 2 top (tr-tl), 3 left (tl-bl).
                // Edge k joins corner k and corner k+1.
                let edge = [2 * (y * w + x), 2 * (y * w + x + 1) + 1, 2 * ((y + 1) * w + x), 2 * (y * w + x) + 1]
                var pairs: [(Int, Int)]
                if code == 5 || code == 10 {
                    let mean = (v(x, y) + v(x + 1, y) + v(x + 1, y + 1) + v(x, y + 1)) / 4
                    let centreInside = mean <= level
                    // Either cut off corners br and tl, or corners bl and tr.
                    pairs = (code == 5) == centreInside ? [(0, 1), (2, 3)] : [(3, 0), (1, 2)]
                } else {
                    let crossed = (0 ..< 4).filter { ins[$0] != ins[($0 + 1) % 4] }
                    pairs = [(crossed[0], crossed[1])]
                }
                for (ea, eb) in pairs {
                    // Reference corner: the one both edges touch, else bl.
                    let ref: Int
                    switch (min(ea, eb), max(ea, eb)) {
                    case (0, 1): ref = 1
                    case (1, 2): ref = 2
                    case (2, 3): ref = 3
                    case (0, 3): ref = 0
                    default: ref = 0
                    }
                    let a = point(onEdge: edge[ea]), b = point(onEdge: edge[eb])
                    let r: Point = (Double(c[ref].0), Double(c[ref].1))
                    let cross = (b.x - a.x) * (r.y - a.y) - (b.y - a.y) * (r.x - a.x)
                    // Inside on the left: the reference corner is left of a->b
                    // exactly when it is inside.
                    if (cross > 0) == ins[ref] { next[edge[ea]] = edge[eb] } else { next[edge[eb]] = edge[ea] }
                }
            }
        }

        // Link segments into closed loops.
        var loops: [[Point]] = []
        var remaining = next
        while let start = remaining.keys.first {
            var loop: [Point] = []
            var e = start
            while let to = remaining.removeValue(forKey: e) {
                loop.append(point(onEdge: e))
                e = to
            }
            if loop.count >= 3 { loops.append(loop) }
        }

        let exteriors = loops
            .filter { signedArea($0) > 0 }
            .filter { loop in
                if signedArea(loop) >= minArea { return true }
                guard let keep else { return false }
                return contains(loop, keep)
            }
            .sorted { signedArea($0) < signedArea($1) }
        let holes = loops.filter { signedArea($0) <= -minArea && signedArea($0) < 0 }
        var holesOf = [[[Point]]](repeating: [], count: exteriors.count)
        for hole in holes {
            // The smallest exterior around a hole owns it.
            if let k = exteriors.firstIndex(where: { contains($0, hole[0]) }) { holesOf[k].append(hole) }
        }
        func geo(_ loop: [Point]) -> [GeoPoint] { loop.map { coordinate($0.x, $0.y) } }
        return exteriors.indices.map { k in
            IsochronePolygon(exterior: geo(exteriors[k]), holes: holesOf[k].map(geo))
        }
    }

    /// Positive for counter-clockwise loops (x east, y north).
    static func signedArea(_ loop: [Point]) -> Double {
        var s = 0.0
        for i in loop.indices {
            let p = loop[i], q = loop[(i + 1) % loop.count]
            s += p.x * q.y - q.x * p.y
        }
        return s / 2
    }

    static func contains(_ loop: [Point], _ p: Point) -> Bool {
        var inside = false
        var j = loop.count - 1
        for i in loop.indices {
            let a = loop[i], b = loop[j]
            if (a.y > p.y) != (b.y > p.y), p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x { inside.toggle() }
            j = i
        }
        return inside
    }
}

// MARK: - Helper protocol and quota

/// Output of one eta-helper run (see Sources/EtaHelper/main.swift).
struct HelperOutput: Decodable, Sendable {
    struct Result: Decodable, Sendable {
        var minutes: Double?
        var error: String?
        var detail: String?
        var resetSeconds: Int?
    }

    var identifier: String
    var elapsedMs: Int
    var results: [Result]
}

/// Per-identifier request ledger mirroring Apple's limit (50 requests per
/// 60 s window), persisted so a relaunch within the minute still knows.
struct QuotaLedger: Codable, Sendable {
    static let perWindow = 50
    static let window: TimeInterval = 62 // Apple's 60 s plus a little slack

    var uses: [String: [Date]] = [:]
    var blockedUntil: [String: Date] = [:]

    mutating func prune(now: Date) {
        uses = uses.mapValues { $0.filter { now.timeIntervalSince($0) < Self.window } }.filter { !$0.value.isEmpty }
        blockedUntil = blockedUntil.filter { $0.value > now }
    }

    func remaining(_ id: String, now: Date) -> Int {
        if let until = blockedUntil[id], until > now { return 0 }
        let used = uses[id, default: []].filter { now.timeIntervalSince($0) < Self.window }.count
        return max(0, Self.perWindow - used)
    }

    mutating func record(_ id: String, count: Int, now: Date) {
        uses[id, default: []] += Array(repeating: now, count: count)
    }

    /// Apple said no: trust it over our own count until its reset time.
    mutating func block(_ id: String, seconds: Int?, now: Date) {
        blockedUntil[id] = now.addingTimeInterval(TimeInterval(seconds ?? 60) + 1)
    }
}

enum TransitError: LocalizedError, Equatable {
    case helpersMissing
    case quotaUsedUp
    case offline
    case noRoute

    /// Shown in the app, so written in Chinese for the user.
    var errorDescription: String? {
        switch self {
        case .helpersMissing: "App 里缺少公交查询小程序（Contents/Helpers/eta1…），请用 Xcode 重新编译"
        case .quotaUsedUp: "苹果这一分钟的查询次数用完了，稍后再试"
        case .offline: "Mac 没有联网，或连不上苹果地图，连上网后再点一次"
        case .noRoute: "这个点附近查不到公共交通，换个点再试"
        }
    }
}

/// Counts for one round of queries.
struct RoundStats: Sendable, CustomStringConvertible {
    var points = 0
    var ok = 0
    var noRoute = 0
    var failed = 0
    /// Throttled answers; those points were retried on another identifier.
    var throttled = 0
    /// Points left without an answer because the quota ran out.
    var unanswered = 0
    /// Refinement points not asked at all: past what the minute's quota allows.
    var skipped = 0
    /// Helper launches.
    var requests = 0
    var ms = 0

    var description: String {
        "points \(points) ok \(ok) noRoute \(noRoute) failed \(failed) throttled \(throttled) unanswered \(unanswered) skipped \(skipped) helperRuns \(requests) \(ms) ms"
    }
}

struct TransitReach: Sendable {
    var rings: [IsochroneRing]
    var coarse: RoundStats
    var refine: RoundStats
    var totalMs: Int
    /// From the start until the coarse picture was handed to the map.
    var firstDrawMs: Int
    /// Answered coarse-grid minutes, for the probe's summary.
    var coarseMinutes: [Double]
    /// Shown under the map when the result is incomplete.
    var warning: String?
}

// MARK: - Shared files

/// An exclusive advisory lock (flock) on a file, shared by every Chizu
/// process on the Mac.
struct FileLock {
    let path: String

    func lock() -> Int32 {
        let fd = open(path, O_CREAT | O_RDWR, 0o644)
        if fd >= 0 { flock(fd, LOCK_EX) }
        return fd
    }

    func unlock(_ fd: Int32) {
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN)
        close(fd)
    }

    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        let fd = lock()
        defer { unlock(fd) }
        return try body()
    }
}

/// The quota ledger as a JSON file guarded by a file lock, so several
/// Chizu instances (all sharing the same identifiers) never overwrite each
/// other's counts: every change is read-modify-write under the lock.
struct LedgerStore: Sendable {
    let url: URL

    private var lock: FileLock { FileLock(path: url.path + ".lock") }

    func update<T>(_ body: (inout QuotaLedger) -> T) -> T {
        lock.withLock {
            var ledger = (try? JSONDecoder().decode(QuotaLedger.self, from: Data(contentsOf: url))) ?? QuotaLedger()
            ledger.prune(now: Date())
            let result = body(&ledger)
            if let data = try? JSONEncoder().encode(ledger) { try? data.write(to: url, options: .atomic) }
            return result
        }
    }

    func read() -> QuotaLedger {
        lock.withLock {
            (try? JSONDecoder().decode(QuotaLedger.self, from: Data(contentsOf: url))) ?? QuotaLedger()
        }
    }
}

// MARK: - Service

#if os(macOS)
/// One signed copy of eta-helper; Apple counts its quota by `identifier`.
struct EtaHelper: Sendable {
    let identifier: String
    let url: URL
}

/// What filling the helper pool at launch did.
struct PrewarmReport: Sendable, CustomStringConvertible {
    var reused = 0
    var signed = 0
    /// Existing copies re-signed (same identifier) because the bundled
    /// helper changed since they were made.
    var refreshed = 0
    var failed = 0
    var pool = 0
    var codesignMs: [Int] = []
    var ms = 0

    var description: String {
        let each = codesignMs.isEmpty ? "" : ", codesign ms min \(codesignMs.min()!) max \(codesignMs.max()!)"
        return "pool \(pool): reused \(reused), signed \(signed), refreshed \(refreshed), failed \(failed), in \(ms) ms\(each)"
    }
}

/// Runs the helpers and builds the reach. It launches helper executables
/// with Process, so the app only uses it on macOS.
///
/// The pool is the twenty helpers in the app bundle plus copies in
/// ~/Library/Application Support/Chizu/helpers, each ad-hoc signed with its
/// own identifier (com.herclyon.chizu.eta.<random>). Right after launch the
/// app fills the pool to `poolLimit` identifiers in the background
/// (`prewarm`), so a tap never waits for codesign. Copies are kept across
/// launches; they are re-signed only when the bundled helper changed.
/// Identifiers whose minute has passed are simply used again.
actor TransitReachService {
    static let bundledCount = 20
    static let poolLimit = 100
    static let supportDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Chizu")
    static let shared = TransitReachService(
        bundledDirectory: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers"),
        supportDirectory: supportDirectory
    )
    private static let log = Logger(subsystem: "com.herclyon.chizu", category: "transit")
    private static let cacheLifetime: TimeInterval = 600
    private static let mintPrefix = "eta."
    /// codesign runs at once while filling the pool.
    private static let signingWidth = 8

    let bundledDirectory: URL
    let mintDirectory: URL
    private let ledger: LedgerStore
    private var pool: [EtaHelper]
    private var prewarmTask: Task<PrewarmReport, Never>?
    private var cache: [GeoPoint: (date: Date, reach: TransitReach)] = [:]

    init(bundledDirectory: URL, supportDirectory: URL) {
        self.bundledDirectory = bundledDirectory
        mintDirectory = supportDirectory.appendingPathComponent("helpers")
        try? FileManager.default.createDirectory(at: mintDirectory, withIntermediateDirectories: true)
        ledger = LedgerStore(url: supportDirectory.appendingPathComponent("quota-ledger.json"))
        pool = Self.bundled(in: bundledDirectory) + Self.minted(in: mintDirectory)
        // The ledger used to live in UserDefaults (per process, overwritten
        // by whichever instance saved last); it is a shared file now.
        UserDefaults.standard.removeObject(forKey: "etaQuotaLedger")
    }

    private static func bundled(in directory: URL) -> [EtaHelper] {
        (1 ... bundledCount).map {
            EtaHelper(identifier: "com.herclyon.chizu.eta\($0)", url: directory.appendingPathComponent("eta\($0)"))
        }
    }

    private static func minted(in directory: URL) -> [EtaHelper] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.sorted().filter { $0.hasPrefix(mintPrefix) }.map { name in
            EtaHelper(identifier: "com.herclyon.chizu.eta.\(name.dropFirst(mintPrefix.count))", url: directory.appendingPathComponent(name))
        }
    }

    /// Requests Apple will still take this minute, over the whole pool.
    func quotaLeft() -> Int {
        let now = Date()
        let current = ledger.read()
        return pool.reduce(0) { $0 + current.remaining($1.identifier, now: now) }
    }

    var poolSize: Int { pool.count }

    /// Fills the pool to `poolLimit` once per launch; later calls (and taps
    /// that arrive while it runs) wait for the same work.
    func prewarm() async -> PrewarmReport {
        if let prewarmTask { return await prewarmTask.value }
        let task = Task { await self.fillPool() }
        prewarmTask = task
        return await task.value
    }

    /// Under the helpers-folder lock (another Chizu may be filling it too):
    /// re-sign stale copies, sign new ones up to the limit, reload the pool.
    private func fillPool() async -> PrewarmReport {
        let start = Date()
        var report = PrewarmReport()
        let source = bundledDirectory.appendingPathComponent("eta1")
        guard let sourceData = try? Data(contentsOf: source) else { return report }
        let folderLock = FileLock(path: mintDirectory.appendingPathComponent(".lock").path)
        let fd = folderLock.lock()
        defer { folderLock.unlock(fd) }

        var existing = Self.minted(in: mintDirectory)
        // Which build the copies came from: the bundled helper's bytes.
        let stampURL = mintDirectory.appendingPathComponent(".source")
        let fingerprint = Self.fingerprint(sourceData)
        let stale = (try? String(contentsOf: stampURL, encoding: .utf8)) != fingerprint

        var jobs: [(identifier: String, url: URL)] = []
        if stale { jobs += existing.map { ($0.identifier, $0.url) } }
        let missing = max(0, Self.poolLimit - Self.bundledCount - existing.count)
        for _ in 0 ..< missing {
            let tag = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
            jobs.append(("com.herclyon.chizu.eta.\(tag)", mintDirectory.appendingPathComponent(Self.mintPrefix + tag)))
        }
        report.reused = stale ? 0 : existing.count

        var results: [(ok: Bool, ms: Int, url: URL)] = []
        await withTaskGroup(of: (Bool, Int, URL).self) { group in
            var next = 0
            func add() {
                guard next < jobs.count else { return }
                let job = jobs[next]
                next += 1
                group.addTask { await Self.sign(source: source, to: job.url, identifier: job.identifier) }
            }
            for _ in 0 ..< Self.signingWidth { add() }
            for await r in group {
                results.append((r.0, r.1, r.2))
                add()
            }
        }
        let existingURLs = Set(existing.map(\.url))
        for r in results {
            report.codesignMs.append(r.ms)
            if !r.ok { report.failed += 1 } else if existingURLs.contains(r.url) { report.refreshed += 1 } else { report.signed += 1 }
        }
        if report.failed == 0 { try? fingerprint.write(to: stampURL, atomically: true, encoding: .utf8) }

        existing = Self.minted(in: mintDirectory)
        pool = Self.bundled(in: bundledDirectory) + existing
        report.pool = pool.count
        report.ms = Int(Date().timeIntervalSince(start) * 1000)
        Self.log.notice("prewarm \(report.description, privacy: .public)")
        return report
    }

    /// Size plus a cheap checksum of the helper's bytes; changes when a
    /// rebuild changes the helper.
    private static func fingerprint(_ data: Data) -> String {
        var a: UInt64 = 1, b: UInt64 = 0
        for byte in data {
            a = (a &+ UInt64(byte)) % 4_294_967_291
            b = (b &+ a) % 4_294_967_291
        }
        return "\(data.count)-\(a)-\(b)"
    }

    /// Copies the helper to `url` and ad-hoc signs it with `identifier`.
    private static func sign(source: URL, to url: URL, identifier: String) async -> (Bool, Int, URL) {
        let start = Date()
        let fm = FileManager.default
        var ok = false
        do {
            if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
            try fm.copyItem(at: source, to: url)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            process.arguments = ["--force", "--sign", "-", "--identifier", identifier, url.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            ok = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                process.terminationHandler = { continuation.resume(returning: $0.terminationStatus == 0) }
                do { try process.run() } catch {
                    process.terminationHandler = nil
                    continuation.resume(returning: false)
                }
            }
        } catch {
            ok = false
        }
        if !ok {
            log.error("could not sign \(url.lastPathComponent, privacy: .public)")
            try? fm.removeItem(at: url)
        }
        return (ok, Int(Date().timeIntervalSince(start) * 1000), url)
    }

    /// Fetches the coarse grid, hands its rings to `firstDraw` so the map can
    /// show them at once, then refines the edges and returns the final rings
    /// (the caller redraws with them). A cache hit skips `firstDraw`.
    func reach(
        from tapped: GeoPoint, departure: Date = Date(),
        firstDraw: @Sendable ([IsochroneRing]) async -> Void = { _ in }
    ) async throws -> TransitReach {
        let origin = IsochroneService.rounded(tapped)
        if let hit = cache[origin], Date().timeIntervalSince(hit.date) < Self.cacheLifetime {
            Self.log.notice("cache hit transit at \(origin.latitude, privacy: .public),\(origin.longitude, privacy: .public)")
            return hit.reach
        }
        guard FileManager.default.isExecutableFile(atPath: bundledDirectory.appendingPathComponent("eta1").path) else {
            throw TransitError.helpersMissing
        }

        // A tap right after launch waits for the pool to be filled.
        _ = await prewarm()
        let start = Date()
        let grid = TransitGrid(origin: origin)
        var field = TransitField(grid: grid)

        let coarse = try await fetch(grid.coarseQueryNodes, into: &field, departure: departure)
        if coarse.ok == 0 {
            if coarse.unanswered > 0 { throw TransitError.quotaUsedUp }
            if coarse.noRoute > 0 { throw TransitError.noRoute }
            throw TransitError.offline
        }
        try Task.checkCancellation()
        await firstDraw(field.rings())
        let firstDrawMs = Int(Date().timeIntervalSince(start) * 1000)
        try Task.checkCancellation()

        // Refine as far as the quota goes; cells left out keep the coarse
        // interpolation, which is still a complete picture.
        let wanted = field.refineNodes()
        let affordable = min(wanted.count, quotaLeft())
        var refine = try await fetch(Array(wanted.prefix(affordable)), into: &field, departure: departure)
        refine.skipped = wanted.count - affordable
        try Task.checkCancellation()

        let rings = field.rings()
        let totalMs = Int(Date().timeIntervalSince(start) * 1000)
        let complete = coarse.unanswered == 0
        let reach = TransitReach(
            rings: rings, coarse: coarse, refine: refine, totalMs: totalMs, firstDrawMs: firstDrawMs,
            coarseMinutes: grid.coarseQueryNodes.compactMap {
                if case let .minutes(m) = field[$0.x, $0.y] { return m } else { return nil }
            },
            warning: complete ? nil : TransitError.quotaUsedUp.errorDescription
        )
        let summary = rings.map { "\($0.minutes)min:\($0.pointCount)pts" }.joined(separator: " ")
        Self.log.notice("transit at \(origin.latitude, privacy: .public),\(origin.longitude, privacy: .public) in \(totalMs, privacy: .public) ms; coarse \(coarse.description, privacy: .public); refine \(refine.description, privacy: .public); rings \(summary, privacy: .public)")
        if complete { cache[origin] = (Date(), reach) }
        return reach
    }

    /// Fetches the given fine-grid nodes, spreading them over identifiers
    /// with quota left and retrying throttled points elsewhere.
    private func fetch(_ nodes: [(x: Int, y: Int)], into field: inout TransitField, departure: Date) async throws -> RoundStats {
        var stats = RoundStats(points: nodes.count)
        guard !nodes.isEmpty else { return stats }
        let start = Date()
        let grid = field.grid
        let originPair = [grid.origin.latitude, grid.origin.longitude]
        let departureText = ISO8601DateFormatter().string(from: departure)
        var pending = nodes

        while !pending.isEmpty {
            // Hand out batches to identifiers with quota left, fullest first,
            // reserving them in the shared ledger in one locked step.
            let helpers = pool
            let want = pending.count
            let plan: [(helper: EtaHelper, take: Int)] = ledger.update { ledger in
                let now = Date()
                var left = want
                var plan: [(helper: EtaHelper, take: Int)] = []
                let ids = helpers
                    .map { (helper: $0, left: ledger.remaining($0.identifier, now: now)) }
                    .filter { $0.left > 0 }
                    .sorted { $0.left > $1.left }
                for id in ids where left > 0 {
                    let take = min(id.left, left)
                    plan.append((id.helper, take))
                    left -= take
                    ledger.record(id.helper.identifier, count: take, now: now)
                }
                return plan
            }
            var batches: [(helper: EtaHelper, nodes: [(x: Int, y: Int)])] = []
            for step in plan {
                batches.append((step.helper, Array(pending.prefix(step.take))))
                pending.removeFirst(step.take)
            }
            if batches.isEmpty { break }

            let outputs = try await withThrowingTaskGroup(of: (EtaHelper, [(x: Int, y: Int)], HelperOutput?).self) { group in
                for batch in batches {
                    let points = batch.nodes.map { n -> [Double] in
                        let p = grid.coordinate(x: Double(n.x), y: Double(n.y))
                        return [p.latitude, p.longitude]
                    }
                    let input = try JSONSerialization.data(withJSONObject: [
                        "origin": originPair, "points": points, "departure": departureText,
                    ] as [String: Any])
                    group.addTask {
                        let output = try await Self.run(helper: batch.helper.url, input: input)
                        return (batch.helper, batch.nodes, output)
                    }
                }
                var all: [(EtaHelper, [(x: Int, y: Int)], HelperOutput?)] = []
                for try await item in group { all.append(item) }
                return all
            }
            stats.requests += batches.count

            for (helper, batchNodes, output) in outputs {
                guard let output, output.results.count == batchNodes.count else {
                    Self.log.error("helper \(helper.url.lastPathComponent, privacy: .public) gave no usable output")
                    stats.failed += batchNodes.count
                    for n in batchNodes { field[n.x, n.y] = .noRoute }
                    continue
                }
                var blocked = false
                for (n, r) in zip(batchNodes, output.results) {
                    if let m = r.minutes {
                        field[n.x, n.y] = .minutes(m)
                        stats.ok += 1
                    } else if r.error == "throttled" {
                        stats.throttled += 1
                        pending.append(n)
                        if !blocked {
                            blocked = true
                            let id = helper.identifier, reset = r.resetSeconds
                            ledger.update { $0.block(id, seconds: reset, now: Date()) }
                        }
                    } else {
                        field[n.x, n.y] = .noRoute
                        if r.error == "notFound" { stats.noRoute += 1 } else { stats.failed += 1 }
                    }
                }
            }
            try Task.checkCancellation()
        }

        for n in pending { field[n.x, n.y] = .unanswered }
        stats.unanswered = pending.count
        stats.ms = Int(Date().timeIntervalSince(start) * 1000)
        return stats
    }

    /// Runs one helper; nil when it crashed or printed something unreadable.
    /// Cancelling the calling task terminates the helper.
    private static func run(helper: URL, input: Data) async throws -> HelperOutput? {
        let process = Process()
        process.executableURL = helper
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice

        // Exit is observed through terminationHandler, set before launch.
        // waitUntilExit spins the calling thread's run loop and, on a Swift
        // concurrency thread, was seen to hang for good after the helper had
        // already exited (05:29, sampled: stuck in -[NSConcreteTask waitUntilExit]).
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }

        return try await withTaskCancellationHandler {
            try process.run()
            stdin.fileHandleForWriting.write(input)
            try? stdin.fileHandleForWriting.close()
            // Read to EOF and wait for the exit off the cooperative pool, so a
            // full pipe never blocks the helper and no Swift thread blocks.
            let data = await withCheckedContinuation { (continuation: CheckedContinuation<Data, Never>) in
                DispatchQueue.global().async {
                    let data = stdout.fileHandleForReading.readDataToEndOfFile()
                    exited.wait()
                    continuation.resume(returning: data)
                }
            }
            try Task.checkCancellation()
            guard process.terminationStatus == 0 else {
                log.error("\(helper.lastPathComponent, privacy: .public) exited \(process.terminationStatus, privacy: .public)")
                return nil
            }
            return try? JSONDecoder().decode(HelperOutput.self, from: data)
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}
#endif
