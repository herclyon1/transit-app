import Foundation
import os

// Public-transport reach from a tapped point, built only on Apple's own
// MapKit (MKDirections.calculateETA with .transit), which covers Osaka's
// trains and buses for free.
//
// 1. A regular grid (~400 points, ~1.33 km apart, radius 15 km) is laid
//    around the tapped point and each point's transit minutes are fetched.
// 2. The coarse result is drawn at once. Then every grid cell a ring runs
//    through (corners straddle 20, 25, 30 or 35 minutes; no answer counts
//    as over the limit) is
//    filled in at ~0.22 km (6x6), as far as the minute's quota goes: all
//    such cells at ~0.44 km first, then ~0.22 km cell by cell. The new
//    points are fetched in the background and the map is redrawn.
// 3. Marching squares turns the grid into isochrones at 20, 25, 30 and 35
//    minutes, drawn as nested fading rings like walking/cycling.
//
// Every tap departs at the same weekly time (Wednesday 10:00, Tokyo), so a
// tap at midnight and one at noon give the same map.
//
// Apple throttles ETA requests per code-signing identifier: 50 per 60 s
// ("BurstThrottler", keyed on "app:<identifier>"). The app therefore ships
// the same small eta-helper executable twenty times under different
// identifiers (Contents/Helpers/eta1 ... eta20, see
// Scripts/embed-eta-helpers.sh), signs 180 more copies in the background at
// launch (200 identifiers, 10000 requests a minute; one tap may spend all
// of it), and keeps a
// per-identifier ledger in a file shared by every running Chizu.

/// Bilinear mix of a cell's corner values a (u 0, w 0), b (1, 0), c (0, 1)
/// and d (1, 1) at (u, w).
private func bilinearMix(_ a: Double, _ b: Double, _ c: Double, _ d: Double, u: Double, w: Double) -> Double {
    a * (1 - u) * (1 - w) + b * u * (1 - w) + c * (1 - u) * w + d * u * w
}

// MARK: - Grid

/// A square grid centred on the origin. Coarse nodes sit at every
/// `ratio`-th index of a fine grid; the fine grid is what gets contoured.
struct TransitGrid: Sendable {
    static let radiusKm = 15.0
    static let targetPoints = 400.0
    /// Spacing that puts about `targetPoints` coarse nodes inside the radius.
    static let spacingKm = (Double.pi * radiusKm * radiusKm / targetPoints).squareRoot()
    /// Fine steps per coarse step: ~0.22 km fine spacing. Measured from
    /// Umeda (10-03, 100 points, mean of the four neighbours vs a direct
    /// query): 800 m apart gives median 4.2 min error, 400 m 2.2, 200 m 1.2.
    static let ratio = 6
    /// Coarser fine levels filled in first when the quota is short, finest
    /// last; each divides the one before.
    static let fillSteps = [2, 1]
    static var fineKm: Double { spacingKm / Double(ratio) }

    let origin: GeoPoint
    /// Coarse nodes run -half ... half on each axis; the outermost ring is
    /// beyond the radius, so every contour closes inside the grid.
    let half: Int
    let latStep: Double
    let lonStep: Double

    init(origin: GeoPoint) {
        self.origin = origin
        half = Int((Self.radiusKm / Self.spacingKm).rounded(.up)) + 1
        (latStep, lonStep) = Self.degrees(km: Self.spacingKm, atLatitude: origin.latitude)
    }

    /// Degrees of latitude and of longitude that `km` spans at a latitude.
    static func degrees(km: Double, atLatitude latitude: Double) -> (lat: Double, lon: Double) {
        (km / 111.32, km / (111.32 * cos(latitude * .pi / 180)))
    }

    /// Nodes per side of the fine grid.
    var size: Int { 2 * half * Self.ratio + 1 }
    var centre: Int { half * Self.ratio }

    func index(_ x: Int, _ y: Int) -> Int { y * size + x }

    /// Fine-grid node to coordinate (x grows east, y grows north).
    func coordinate(x: Double, y: Double) -> GeoPoint {
        GeoPoint(
            latitude: origin.latitude + (y - Double(centre)) / Double(Self.ratio) * latStep,
            longitude: origin.longitude + (x - Double(centre)) / Double(Self.ratio) * lonStep
        )
    }

    /// Distance from the origin in km, for a fine-grid node.
    func distanceKm(_ x: Int, _ y: Int) -> Double {
        let dx = Double(x - centre), dy = Double(y - centre)
        return (dx * dx + dy * dy).squareRoot() * Self.fineKm
    }

    /// Coarse nodes inside the radius, excluding the origin itself
    /// (its travel time is 0 by definition), as fine-grid (x, y).
    var coarseQueryNodes: [(x: Int, y: Int)] {
        var nodes: [(x: Int, y: Int)] = []
        for y in stride(from: 0, to: size, by: Self.ratio) {
            for x in stride(from: 0, to: size, by: Self.ratio) where !(x == centre && y == centre) {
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
    /// One solid area up to 20 minutes, then a ring every 5 minutes.
    static let levelStep = 5
    static var levels: [Int] { Array(stride(from: solidMinutes, through: limitMinutes, by: levelStep)) }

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

    /// Contour value of an answered node; nil when it has none yet.
    /// Coarse nodes always have one (no answer counts as over the limit).
    private func known(_ x: Int, _ y: Int) -> Double? {
        switch self[x, y] {
        case let .minutes(m): return m
        case .noRoute: return Self.overLimit
        case .unasked, .unanswered:
            return x % TransitGrid.ratio == 0 && y % TransitGrid.ratio == 0 ? Self.overLimit : nil
        }
    }

    /// Cell sizes (in fine steps) tried for interpolation, smallest first.
    private static let cellSizes = (TransitGrid.fillSteps.filter { $0 > 1 } + [TransitGrid.ratio]).sorted()

    /// Value used for contouring. Coarse nodes without an answer count as
    /// over the limit. A fine node without an answer is interpolated
    /// (bilinear) from the smallest aligned cell around it whose corners all
    /// have answers: a ~0.44 km cell where those were fetched, else the
    /// coarse cell, so an unrefined cell contours like the coarse grid.
    func value(_ x: Int, _ y: Int) -> Double {
        if let v = known(x, y) { return v }
        let last = grid.size - 1
        for s in Self.cellSizes {
            let ax = x - x % s, ay = y - y % s
            let bx = min(ax + s, last), by = min(ay + s, last)
            guard let a = known(ax, ay), let b = known(bx, ay), let c = known(ax, by), let d = known(bx, by) else { continue }
            let u = Double(x - ax) / Double(s), w = Double(y - ay) / Double(s)
            return bilinearMix(a, b, c, d, u: u, w: w)
        }
        return Self.overLimit // not reached: coarse corners are always known
    }

    /// Coarse cells (lower-left fine index) that at least one ring (20, 25,
    /// 30, 35) runs through, i.e. some level L has a corner <= L and one > L
    /// (a corner with no answer counts as over the limit). Cells crossed by
    /// the most rings come first, then the nearest.
    func refineCells() -> [(x: Int, y: Int)] {
        let r = TransitGrid.ratio
        var cells: [(x: Int, y: Int, rings: Int, distance: Double)] = []
        for cy in stride(from: 0, to: grid.size - 1, by: r) {
            for cx in stride(from: 0, to: grid.size - 1, by: r) {
                let corners = [coarseValue(cx, cy), coarseValue(cx + r, cy), coarseValue(cx, cy + r), coarseValue(cx + r, cy + r)]
                let lo = corners.min()!, hi = corners.max()!
                let rings = Self.levels.filter { lo <= Double($0) && Double($0) < hi }.count
                guard rings > 0 else { continue }
                cells.append((cx, cy, rings, grid.distanceKm(cx + r / 2, cy + r / 2)))
            }
        }
        cells.sort { ($0.rings, -$0.distance) > ($1.rings, -$1.distance) }
        return cells.map { ($0.x, $0.y) }
    }

    /// Fine nodes to fetch, in priority order, since the minute's quota may
    /// not cover all of them: first the ~0.44 km lattice of every cell in
    /// `cells`, then the remaining ~0.22 km nodes cell by cell. A short
    /// quota still refines every ring edge some, the busiest cells fully.
    func refineNodes(cells: [(x: Int, y: Int)]? = nil) -> [(x: Int, y: Int)] {
        refinePasses(cells: cells).flatMap { $0 }
    }

    /// `refineNodes` split by pass: one list per `TransitGrid.fillSteps`.
    func refinePasses(cells: [(x: Int, y: Int)]? = nil) -> [[(x: Int, y: Int)]] {
        let r = TransitGrid.ratio
        let cells = cells ?? refineCells()
        var seen = Set<Int>()
        return TransitGrid.fillSteps.map { step in
            var nodes: [(x: Int, y: Int)] = []
            for c in cells {
                for dy in stride(from: 0, through: r, by: step) {
                    for dx in stride(from: 0, through: r, by: step) where !(dx % r == 0 && dy % r == 0) {
                        let x = c.x + dx, y = c.y + dy
                        guard self[x, y] == .unasked, seen.insert(grid.index(x, y)).inserted else { continue }
                        nodes.append((x, y))
                    }
                }
            }
            return nodes
        }
    }

    /// How finely each cell ended up measured: fine steps between answered
    /// nodes (1 = ~0.22 km, 2 = ~0.44 km, `ratio` = coarse only) -> cells.
    func spacing(of cells: [(x: Int, y: Int)]) -> [Int: Int] {
        let r = TransitGrid.ratio
        var counts: [Int: Int] = [:]
        for c in cells {
            let step = TransitGrid.fillSteps.sorted().first { step in
                stride(from: 0, through: r, by: step).allSatisfy { dy in
                    stride(from: 0, through: r, by: step).allSatisfy { dx in known(c.x + dx, c.y + dy) != nil }
                }
            } ?? r
            counts[step, default: 0] += 1
        }
        return counts
    }

    /// Answered fine nodes row by row (south first): minutes, or nil for
    /// no route.
    var answeredNodes: [(x: Int, y: Int, minutes: Double?)] {
        var nodes: [(x: Int, y: Int, minutes: Double?)] = []
        for y in 0 ..< grid.size {
            for x in 0 ..< grid.size {
                switch self[x, y] {
                case let .minutes(m): nodes.append((x, y, m))
                case .noRoute: nodes.append((x, y, nil))
                default: break
                }
            }
        }
        return nodes
    }

    /// Pieces and holes smaller than this are dropped: they read as
    /// speckle, not as reach.
    static let minPieceKm2 = 1.0

    /// One ring per level (20, 25, 30, 35), innermost first, from this grid alone.
    func rings() -> [IsochroneRing] {
        ReachRaster(inner: self, outer: nil).rings()
    }
}

/// The geometry beyond the main grid out to 45 km: a lattice every 3 coarse
/// steps (~4 km) with half nodes (~2 km), (4k+1) per side; even indices are
/// the ~4 km nodes. Far reach comes from stations (see TransitReachService),
/// whose measurements are laid onto the raster; lattice nodes are not asked
/// any more, because a transit ETA to a point includes the walk from the
/// nearest station and ~4 km nodes sit up to 2.8 km from one (measured
/// 06:01 10-03 from Umeda: 302 asked, 0 within 35 minutes).
struct OuterField: Sendable {
    static let radiusKm = 45.0
    /// Fine steps per ~4 km cell (3 coarse steps), and per half cell.
    static let step = 3 * TransitGrid.ratio
    static let halfStep = step / 2

    let grid: TransitGrid
    /// ~4 km nodes run -k ... k from the origin.
    let k: Int
    var states: [NodeState]

    init(grid: TransitGrid) {
        self.grid = grid
        let cellKm = TransitGrid.fineKm * Double(Self.step)
        k = Int((Self.radiusKm / cellKm).rounded(.up)) + 1
        states = Array(repeating: .unasked, count: (4 * k + 1) * (4 * k + 1))
    }

    /// Half-lattice nodes per side.
    var count: Int { 4 * k + 1 }
    /// Raster (fine) nodes per side and the raster index of the origin.
    var rasterSize: Int { 2 * k * Self.step + 1 }
    var rasterCentre: Int { k * Self.step }

    subscript(i: Int, j: Int) -> NodeState {
        get { states[j * count + i] }
        set { states[j * count + i] = newValue }
    }

    func distanceKm(i: Int, j: Int) -> Double {
        let d = Double(Self.halfStep) * TransitGrid.fineKm
        let dx = Double(i - 2 * k), dy = Double(j - 2 * k)
        return (dx * dx + dy * dy).squareRoot() * d
    }

    /// The main grid's fine index of a half-lattice node (outside the main
    /// grid's box when the node is).
    func mainNode(i: Int, j: Int) -> (x: Int, y: Int) {
        ((i - 2 * k) * Self.halfStep + grid.centre, (j - 2 * k) * Self.halfStep + grid.centre)
    }

    func coordinate(i: Int, j: Int) -> GeoPoint {
        let n = mainNode(i: i, j: j)
        return grid.coordinate(x: Double(n.x), y: Double(n.y))
    }

    /// ~4 km nodes between the main grid's radius and 45 km.
    var coarseQueryNodes: [(i: Int, j: Int)] {
        var nodes: [(i: Int, j: Int)] = []
        for j in stride(from: 0, to: count, by: 2) {
            for i in stride(from: 0, to: count, by: 2) {
                let d = distanceKm(i: i, j: j)
                if d > TransitGrid.radiusKm, d <= Self.radiusKm { nodes.append((i, j)) }
            }
        }
        return nodes
    }

    /// Contour value of every half-lattice node. ~4 km nodes inside the main
    /// radius sit exactly on main-grid nodes (3 coarse steps)
    /// and take their minutes; other nodes without an answer interpolate
    /// from the ~4 km nodes around them, as the main grid does.
    func nodeValues(inner: TransitField) -> [Double] {
        let over = TransitField.overLimit
        var v = [Double](repeating: over, count: count * count)
        for j in stride(from: 0, to: count, by: 2) {
            for i in stride(from: 0, to: count, by: 2) {
                if distanceKm(i: i, j: j) <= TransitGrid.radiusKm {
                    let n = mainNode(i: i, j: j)
                    if case let .minutes(m) = inner[n.x, n.y] { v[j * count + i] = m }
                } else if case let .minutes(m) = self[i, j] {
                    v[j * count + i] = m
                }
            }
        }
        for j in 0 ..< count {
            for i in 0 ..< count where i % 2 == 1 || j % 2 == 1 {
                switch self[i, j] {
                case let .minutes(m): v[j * count + i] = m
                case .noRoute: v[j * count + i] = over
                case .unasked, .unanswered:
                    func c(_ a: Int, _ b: Int) -> Double { v[b * count + a] }
                    if i % 2 == 1 && j % 2 == 0 {
                        v[j * count + i] = (c(i - 1, j) + c(i + 1, j)) / 2
                    } else if i % 2 == 0 {
                        v[j * count + i] = (c(i, j - 1) + c(i, j + 1)) / 2
                    } else {
                        v[j * count + i] = (c(i - 1, j - 1) + c(i + 1, j - 1) + c(i - 1, j + 1) + c(i + 1, j + 1)) / 4
                    }
                }
            }
        }
        return v
    }

    /// Bilinear value at a raster node from the half-lattice values.
    func bilinear(_ v: [Double], rx: Int, ry: Int) -> Double {
        let i0 = min(rx / Self.halfStep, count - 2), j0 = min(ry / Self.halfStep, count - 2)
        let u = Double(rx - i0 * Self.halfStep) / Double(Self.halfStep)
        let w = Double(ry - j0 * Self.halfStep) / Double(Self.halfStep)
        let a = v[j0 * count + i0], b = v[j0 * count + i0 + 1]
        let c = v[(j0 + 1) * count + i0], d = v[(j0 + 1) * count + i0 + 1]
        return bilinearMix(a, b, c, d, u: u, w: w)
    }
}

/// The value field that gets contoured: the main grid's fine nodes inside
/// its box, the outer lattice (bilinear) beyond it. Main-grid nodes past
/// the 15 km radius were never asked; they take the outer lattice's value
/// so a corridor crossing 15 km does not pinch there.
struct ReachRaster: Sendable {
    let grid: TransitGrid
    let size: Int
    let centre: Int
    let values: [Double]

    /// Measured points beyond the lattice (stations and the nodes around
    /// them), laid onto their nearest raster node.
    private(set) var seeds: [MarchingSquares.Point] = []

    /// Walking speed around a station: 80 m a minute, the figure Japanese
    /// property listings use for 徒歩 minutes (不動産の表示に関する公正競争
    /// 規約施行規則 第9条). Applied to straight-line distance, so it is a
    /// little optimistic (real paths are longer).
    static let walkMetresPerMinute = 80.0

    /// `overrides`: measured points, set on their nearest raster node.
    /// `stations`: measured stations; nodes within walking reach of one get
    /// at most its minutes plus the walk, so a far station shows as an area
    /// that fades with the walk, like the rest of the map. A walk too short
    /// for the ~0.22 km raster to show is drawn as discs instead
    /// (TransitReachService.withStationDiscs).
    init(inner: TransitField, outer: OuterField?, overrides: [(GeoPoint, Double)] = [], stations: [(GeoPoint, Double)] = []) {
        grid = inner.grid
        guard let outer else {
            size = inner.grid.size
            centre = inner.grid.centre
            var v = [Double](repeating: TransitField.overLimit, count: size * size)
            for y in 0 ..< size { for x in 0 ..< size { v[y * size + x] = inner.value(x, y) } }
            values = v
            return
        }
        let lattice = outer.nodeValues(inner: inner)
        size = outer.rasterSize
        centre = outer.rasterCentre
        let shift = centre - inner.grid.centre
        var main = inner
        for y in stride(from: 0, to: grid.size, by: TransitGrid.ratio) {
            for x in stride(from: 0, to: grid.size, by: TransitGrid.ratio) where main[x, y] == .unasked {
                main[x, y] = .minutes(outer.bilinear(lattice, rx: x + shift, ry: y + shift))
            }
        }
        var v = [Double](repeating: TransitField.overLimit, count: size * size)
        for ry in 0 ..< size {
            for rx in 0 ..< size {
                let fx = rx - shift, fy = ry - shift
                v[ry * size + rx] = fx >= 0 && fy >= 0 && fx < grid.size && fy < grid.size
                    ? main.value(fx, fy)
                    : outer.bilinear(lattice, rx: rx, ry: ry)
            }
        }
        let stepM = TransitGrid.fineKm * 1000
        for (p, m) in stations where m < TransitField.overLimit {
            let (x, y) = Self.rasterPosition(of: p, grid: grid, centre: centre)
            let reach = Int(((TransitField.overLimit - m) * Self.walkMetresPerMinute / stepM).rounded(.up))
            for ry in max(0, Int(y) - reach) ... min(size - 1, Int(y) + reach + 1) {
                for rx in max(0, Int(x) - reach) ... min(size - 1, Int(x) + reach + 1) {
                    let dM = ((Double(rx) - x) * (Double(rx) - x) + (Double(ry) - y) * (Double(ry) - y)).squareRoot() * stepM
                    let walk = m + dM / Self.walkMetresPerMinute
                    if walk < v[ry * size + rx] { v[ry * size + rx] = walk }
                }
            }
        }
        var seeds: [MarchingSquares.Point] = []
        for (p, m) in overrides {
            let (x, y) = Self.rasterPosition(of: p, grid: grid, centre: centre)
            let rx = Int(x.rounded()), ry = Int(y.rounded())
            guard rx > 0, ry > 0, rx < size - 1, ry < size - 1 else { continue }
            v[ry * size + rx] = m
            if m <= Double(TransitField.limitMinutes) { seeds.append((x: Double(rx), y: Double(ry))) }
        }
        // A station's own piece is never dropped as speckle.
        for (p, m) in stations where m <= Double(TransitField.limitMinutes) {
            let (x, y) = Self.rasterPosition(of: p, grid: grid, centre: centre)
            seeds.append((x: x, y: y))
        }
        values = v
        self.seeds = seeds
    }

    static func rasterPosition(of p: GeoPoint, grid: TransitGrid, centre: Int) -> (Double, Double) {
        ((p.longitude - grid.origin.longitude) / grid.lonStep * Double(TransitGrid.ratio) + Double(centre),
         (p.latitude - grid.origin.latitude) / grid.latStep * Double(TransitGrid.ratio) + Double(centre))
    }

    /// Raster nodes half a coarse step (~0.66 km) east, west, north and
    /// south of the node nearest `p`.
    func neighbours(of p: GeoPoint) -> [GeoPoint] {
        let (x, y) = Self.rasterPosition(of: p, grid: grid, centre: centre)
        let rx = Int(x.rounded()), ry = Int(y.rounded()), d = TransitGrid.ratio / 2
        return [(d, 0), (-d, 0), (0, d), (0, -d)].map { coordinate(x: Double(rx + $0.0), y: Double(ry + $0.1)) }
    }

    func coordinate(x: Double, y: Double) -> GeoPoint {
        grid.coordinate(x: x - Double(centre) + Double(grid.centre), y: y - Double(centre) + Double(grid.centre))
    }

    /// Bilinear minutes at a coordinate (for checks), overLimit outside.
    func minutes(at p: GeoPoint) -> Double {
        let (x, y) = Self.rasterPosition(of: p, grid: grid, centre: centre)
        guard x >= 0, y >= 0, x < Double(size - 1), y < Double(size - 1) else { return TransitField.overLimit }
        let x0 = Int(x), y0 = Int(y), u = x - Double(x0), w = y - Double(y0)
        let a = values[y0 * size + x0], b = values[y0 * size + x0 + 1]
        let c = values[(y0 + 1) * size + x0], d = values[(y0 + 1) * size + x0 + 1]
        return bilinearMix(a, b, c, d, u: u, w: w)
    }

    /// One ring per level (20, 25, 30, 35), innermost first. Far pieces (an area
    /// around a fast line's station) may stand alone.
    func rings() -> [IsochroneRing] {
        let cellKm = TransitGrid.fineKm
        let minArea = TransitField.minPieceKm2 / (cellKm * cellKm)
        let c = Double(centre)
        return TransitField.levels.compactMap { level in
            let polygons = MarchingSquares.polygons(
                values: values, width: size, height: size, level: Double(level),
                minArea: minArea, keep: [(x: c, y: c)] + seeds
            ) { x, y in
                coordinate(x: x, y: y)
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
    /// dropped, except exteriors around a `keep` point (the tapped point,
    /// places measured within the limit).
    static func polygons(
        values raw: [Double], width w: Int, height h: Int, level: Double,
        minArea: Double = 0, keep: [Point] = [],
        coordinate: (Double, Double) -> GeoPoint
    ) -> [IsochronePolygon] {
        // A value exactly on the level would put an edge point on a corner
        // and make segments degenerate; nudge it just outside.
        let values = raw.map { $0 == level ? $0 + 1e-6 : $0 }
        func v(_ x: Int, _ y: Int) -> Double { values[y * w + x] }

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
                // Most cells are wholly in or out: decide that without
                // allocating (the raster has ~220k cells).
                let i0 = y * w + x
                let bl = values[i0] <= level, br = values[i0 + 1] <= level
                let tr = values[i0 + w + 1] <= level, tl = values[i0 + w] <= level
                if bl == br && br == tr && tr == tl { continue }
                let c = [(x, y), (x + 1, y), (x + 1, y + 1), (x, y + 1)] // bl, br, tr, tl
                let ins = [bl, br, tr, tl]
                var code = 0
                for (k, i) in ins.enumerated() where i { code |= 1 << k }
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
                return keep.contains { contains(loop, $0) }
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
    var requests: Int = 0
    var batched: Int = 0
    var batchWorks: Bool? = nil
    var results: [Result]

    enum CodingKeys: String, CodingKey { case identifier, elapsedMs, requests, batched, batchWorks, results }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        identifier = try c.decode(String.self, forKey: .identifier)
        elapsedMs = try c.decode(Int.self, forKey: .elapsedMs)
        requests = try c.decodeIfPresent(Int.self, forKey: .requests) ?? 0
        batched = try c.decodeIfPresent(Int.self, forKey: .batched) ?? 0
        batchWorks = try c.decodeIfPresent(Bool.self, forKey: .batchWorks)
        results = try c.decode([Result].self, forKey: .results)
    }
}

/// Per-identifier request ledger mirroring Apple's limits, persisted so a
/// relaunch within the window still knows. Apple counts requests (a batched
/// request with five destinations counts once) per identifier: 50 in 60 s
/// and 400 in 600 s (geod logs, 10-03).
struct QuotaLedger: Codable, Sendable {
    static let perWindow = 50
    static let window: TimeInterval = 62 // Apple's 60 s plus a little slack
    static let perLongWindow = 400
    static let longWindow: TimeInterval = 602

    struct Use: Codable, Sendable {
        var date: Date
        var count: Int
    }

    var uses: [String: [Use]] = [:]
    var blockedUntil: [String: Date] = [:]

    mutating func prune(now: Date) {
        uses = uses.mapValues { $0.filter { now.timeIntervalSince($0.date) < Self.longWindow } }.filter { !$0.value.isEmpty }
        blockedUntil = blockedUntil.filter { $0.value > now }
    }

    /// Requests this identifier may still make now.
    func remaining(_ id: String, now: Date) -> Int {
        if let until = blockedUntil[id], until > now { return 0 }
        let mine = uses[id, default: []]
        let short = mine.filter { now.timeIntervalSince($0.date) < Self.window }.reduce(0) { $0 + $1.count }
        let long = mine.filter { now.timeIntervalSince($0.date) < Self.longWindow }.reduce(0) { $0 + $1.count }
        return max(0, min(Self.perWindow - short, Self.perLongWindow - long))
    }

    mutating func record(_ id: String, count: Int, now: Date) {
        guard count > 0 else { return }
        uses[id, default: []].append(Use(date: now, count: count))
    }

    /// Apple said no: trust it over our own count until its reset time.
    mutating func block(_ id: String, seconds: Int?, now: Date) {
        blockedUntil[id] = now.addingTimeInterval(TimeInterval(seconds ?? 60) + 1)
    }
}

enum TransitError: LocalizedError, Equatable {
    case helpersMissing
    case quotaUsedUp
    case partial
    case offline
    case noRoute

    /// Shown in the app, so written in Chinese for the user.
    var errorDescription: String? {
        switch self {
        case .helpersMissing: "App 里缺少公交查询小程序（Contents/Helpers/eta1…），请用 Xcode 重新编译"
        case .quotaUsedUp: "苹果这一分钟的查询次数用完了，稍后再试"
        case .partial: "苹果这一分钟的查询次数不够，边界没有补到最细，过一分钟再点一次会更准"
        case .offline: "Mac 没有联网，或连不上苹果地图，连上网后再点一次"
        case .noRoute: "这个点附近查不到公共交通，换个点再试"
        }
    }
}

/// Counts for one round of queries.
struct RoundStats: Sendable, Codable, CustomStringConvertible {
    var points = 0
    var ok = 0
    var noRoute = 0
    var failed = 0
    /// Throttled answers; those points were retried on another identifier.
    var throttled = 0
    /// Timed-out or network failures asked once more.
    var retried = 0
    /// Requests Apple saw (a batched request counts once), and points
    /// answered as extra destinations of a batched request.
    var appleRequests = 0
    var batched = 0
    /// Batching stopped working during this round.
    var batchFailed = false
    /// Points left without an answer because the quota ran out.
    var unanswered = 0
    /// Refinement points not asked at all: past what the minute's quota allows.
    var skipped = 0
    /// Helper launches.
    var requests = 0
    var ms = 0

    var description: String {
        "points \(points) ok \(ok) noRoute \(noRoute) failed \(failed) throttled \(throttled) retried \(retried) appleRequests \(appleRequests) batched \(batched)\(batchFailed ? " BATCH FAILED" : "") unanswered \(unanswered) skipped \(skipped) helperRuns \(requests) \(ms) ms"
    }
}

/// The departure time every tap uses. Apple's transit ETA follows the
/// timetable, so "now" makes a tap at 05:00 count the wait for the first
/// train and one at midnight find no service. Measured from Umeda (100
/// points, Wednesday, 12 departures from 06:00 to 23:30): departures from
/// 10:00 to 16:00 agree with the daytime median within 2.4-3.0 minutes for
/// nine points in ten; before 09:00 and after 18:00 they drift far more.
/// So: the next Wednesday 10:00 Tokyo time, rolling forward week by week.
enum TransitSchedule {
    static let timeZone = TimeZone(identifier: "Asia/Tokyo")!
    static let weekday = 4 // Wednesday (Sunday = 1)
    static let hour = 10
    /// Part of the result cache key: change it with the rule above.
    static let rule = "weekly-wed-10:00-Asia/Tokyo"

    /// The first Wednesday 10:00 (Tokyo) strictly after `now`.
    static func departure(after now: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let wanted = DateComponents(hour: hour, minute: 0, second: 0, weekday: weekday)
        return calendar.nextDate(after: now, matching: wanted, matchingPolicy: .nextTime) ?? now
    }
}

struct TransitReach: Sendable {
    var rings: [IsochroneRing]
    var coarse: RoundStats
    /// Round 2: the far stations and the ring cells' ~0.44 km lattice.
    var refine: RoundStats
    /// Round 3: raster nodes around stations reached within 35 minutes and
    /// the ring cells' ~0.22 km fill.
    var round3: RoundStats
    var stations: StationReport?
    /// Far stations (15-45 km) reached within 35 minutes, with minutes.
    var stationHits: [(name: String, minutes: Double)] = []
    var totalMs: Int
    /// Departure time sent to Apple.
    var departure: Date?
    /// Round 2's ring cells by how finely they ended up measured (fine
    /// steps between answered nodes: 1 = ~0.22 km, 2 = ~0.44 km,
    /// TransitGrid.ratio = coarse only) -> cell count.
    var refineSpacing: [Int: Int] = [:]
    /// From the start until the coarse picture was handed to the map.
    var firstDrawMs: Int
    var secondDrawMs = 0
    /// The contoured field, for checks such as "is Kyoto inside 35 minutes".
    var raster: ReachRaster?
    /// The main grid's answers, for the probe's -dump.
    var field: TransitField?
    /// Answered coarse-grid minutes, for the probe's summary.
    var coarseMinutes: [Double]
    /// Shown under the map when the result is incomplete.
    var warning: String?
    /// Read from the result cache (memory or disk), not fetched.
    var fromCache = false

    /// False when any round ran short of quota (points left unanswered or
    /// skipped). Incomplete results are not cached.
    static func isComplete(coarse: RoundStats, refine: RoundStats, round3: RoundStats) -> Bool {
        [coarse, refine, round3].allSatisfy { $0.unanswered == 0 && $0.skipped == 0 }
    }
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

    /// The file's ledger (empty when missing or unreadable); call under the lock.
    private func load() -> QuotaLedger {
        (try? JSONDecoder().decode(QuotaLedger.self, from: Data(contentsOf: url))) ?? QuotaLedger()
    }

    func update<T>(_ body: (inout QuotaLedger) -> T) -> T {
        lock.withLock {
            var ledger = load()
            ledger.prune(now: Date())
            let result = body(&ledger)
            if let data = try? JSONEncoder().encode(ledger) { try? data.write(to: url, options: .atomic) }
            return result
        }
    }

    func read() -> QuotaLedger {
        lock.withLock { load() }
    }
}

// MARK: - Service

/// A rail station found by MapKit search.
struct Station: Codable, Sendable {
    var name: String
    var latitude: Double
    var longitude: Double

    var point: GeoPoint { GeoPoint(latitude: latitude, longitude: longitude) }
}

struct StationReport: Sendable, Codable, CustomStringConvertible {
    var tiles = 0
    var searched = 0
    var cached = 0
    var failed = 0
    var stations = 0
    var ms = 0

    var description: String {
        "tiles \(tiles) (searched \(searched), from cache \(cached), failed \(failed)), stations 15-45 km \(stations), in \(ms) ms"
    }
}

// MARK: - Result cache

/// A complete tap's result as stored on disk: the rings as drawn plus what
/// it takes to rebuild the contoured field (main-grid answers, far station
/// and nearby-node minutes) for checks.
struct StoredReach: Codable, Sendable {
    struct Hit: Codable, Sendable { var name: String; var minutes: Double }

    var key: String
    var savedAt: Date
    var origin: GeoPoint
    var rings: [IsochroneRing]
    var coarse: RoundStats
    var refine: RoundStats
    var round3: RoundStats
    var stations: StationReport?
    var stationHits: [Hit]
    var totalMs: Int
    var firstDrawMs: Int
    var secondDrawMs: Int
    var departure: Date?
    var refineSpacing: [Int: Int]
    var coarseMinutes: [Double]
    /// Answered main-grid nodes: [x, y, minutes], minutes -1 = no route.
    var nodes: [[Double]]
    /// Far stations measured: [lat, lon, minutes].
    var stationMinutes: [[Double]]
    /// Measured points laid onto the raster (round 3): [lat, lon, minutes].
    var overrides: [[Double]]

    init(key: String, savedAt: Date, origin: GeoPoint, reach: TransitReach, field: TransitField,
         stationMinutes: [(GeoPoint, Double)], overrides: [(GeoPoint, Double)]) {
        self.key = key
        self.savedAt = savedAt
        self.origin = origin
        rings = reach.rings
        coarse = reach.coarse
        refine = reach.refine
        round3 = reach.round3
        stations = reach.stations
        stationHits = reach.stationHits.map { Hit(name: $0.name, minutes: $0.minutes) }
        totalMs = reach.totalMs
        firstDrawMs = reach.firstDrawMs
        secondDrawMs = reach.secondDrawMs
        departure = reach.departure
        refineSpacing = reach.refineSpacing
        coarseMinutes = reach.coarseMinutes
        nodes = field.answeredNodes.map { [Double($0.x), Double($0.y), $0.minutes ?? -1] }
        self.stationMinutes = stationMinutes.map { [$0.0.latitude, $0.0.longitude, $0.1] }
        self.overrides = overrides.map { [$0.0.latitude, $0.0.longitude, $0.1] }
    }

    /// The reach as a tap returns it, with the field and raster rebuilt.
    func reach() -> TransitReach {
        let grid = TransitGrid(origin: origin)
        var field = TransitField(grid: grid)
        for n in nodes where n.count == 3 {
            let x = Int(n[0]), y = Int(n[1])
            guard x >= 0, y >= 0, x < grid.size, y < grid.size else { continue }
            field[x, y] = n[2] < 0 ? .noRoute : .minutes(n[2])
        }
        func pairs(_ rows: [[Double]]) -> [(GeoPoint, Double)] {
            rows.filter { $0.count == 3 }.map { (GeoPoint(latitude: $0[0], longitude: $0[1]), $0[2]) }
        }
        var reach = TransitReach(
            rings: rings, coarse: coarse, refine: refine, round3: round3,
            totalMs: totalMs, firstDrawMs: firstDrawMs, coarseMinutes: coarseMinutes, warning: nil
        )
        reach.stations = stations
        reach.stationHits = stationHits.map { ($0.name, $0.minutes) }
        reach.secondDrawMs = secondDrawMs
        reach.departure = departure
        reach.refineSpacing = refineSpacing
        reach.field = field
        reach.raster = ReachRaster(inner: field, outer: OuterField(grid: grid), overrides: pairs(overrides), stations: pairs(stationMinutes))
        reach.fromCache = true
        return reach
    }
}

/// Complete results kept on disk for a week. The departure is a fixed weekly
/// time, so a point's answer only changes when Apple's timetable data does;
/// the key carries the departure rule and `samplingRule`, so changing
/// either makes old entries unreachable (and they expire on their own).
struct ReachDiskCache: Sendable {
    static let lifetime: TimeInterval = 7 * 24 * 3600
    /// Bump whenever the grid, refinement, levels, contouring or the far stations change.
    static let samplingRule = "grid-1.33km-r6-ringcells-444m+222m-levels-20-25-30-35-stations-n02-v2"

    let directory: URL

    static func key(origin: GeoPoint, departureRule: String) -> String {
        "\(samplingRule)|\(departureRule)|\(String(format: "%.5f,%.5f", origin.latitude, origin.longitude))"
    }

    /// File for a key: readable prefix plus a hash of the whole key.
    func url(for key: String) -> URL {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325 // FNV-1a
        for byte in key.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        let place = key.split(separator: "|").last.map(String.init) ?? "x"
        return directory.appendingPathComponent("\(place.replacingOccurrences(of: ",", with: "_"))-\(String(hash, radix: 16)).json")
    }

    func load(_ key: String, now: Date = Date()) -> StoredReach? {
        let file = url(for: key)
        guard let data = try? Data(contentsOf: file) else { return nil }
        guard let stored = try? JSONDecoder().decode(StoredReach.self, from: data) else {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        guard stored.key == key, now.timeIntervalSince(stored.savedAt) < Self.lifetime, stored.savedAt <= now.addingTimeInterval(60) else {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        return stored
    }

    func save(_ stored: StoredReach) {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(stored) { try? data.write(to: url(for: stored.key), options: .atomic) }
        pruneExpired(now: stored.savedAt)
    }

    /// Removes cache files older than `lifetime` so stale entries do not accumulate on disk.
    func pruneExpired(now: Date = Date()) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for file in files where file.pathExtension == "json" {
            if let mtime = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
               now.timeIntervalSince(mtime) >= Self.lifetime {
                try? fm.removeItem(at: file)
            }
        }
    }
}

#if os(macOS)
import MapKit

/// Rail stations around a point. Inside Japan, served directly from the bundled
/// offline MLIT (国土数値情報 N02-24 + S12-23) station catalog sorted by
/// passenger volume descending — zero MapKit quota, zero language-specific
/// query or name blacklist. Outside Japan, falls back to cached ~20 km tiles
/// queried via structured MKLocalPointsOfInterestRequest (.publicTransport).
actor StationIndex {
    static let shared = StationIndex(
        directory: TransitReachService.supportDirectory.appendingPathComponent("stations"),
        catalogURL: Bundle.main.url(forResource: "jp-stations", withExtension: "json")
    )
    static let tileLat = 0.18
    static let tileLon = 0.22

    let directory: URL
    let catalogURL: URL?
    private var loadedCatalog: [Station]?

    init(directory: URL, catalogURL: URL? = nil) {
        self.directory = directory
        self.catalogURL = catalogURL
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    static func loadCatalog(from url: URL) -> [Station] {
        guard let data = try? Data(contentsOf: url),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [[Any]] else { return [] }
        return raw.compactMap { row in
            guard row.count >= 3,
                  let name = row[0] as? String,
                  let lat = (row[1] as? NSNumber)?.doubleValue,
                  let lon = (row[2] as? NSNumber)?.doubleValue else { return nil }
            return Station(name: name, latitude: lat, longitude: lon)
        }
    }

    private func catalog() -> [Station] {
        if let loadedCatalog { return loadedCatalog }
        let items = catalogURL.map(Self.loadCatalog(from:)) ?? []
        loadedCatalog = items
        return items
    }

    static func distanceKm(_ p: GeoPoint, _ q: GeoPoint) -> Double {
        let dy = (p.latitude - q.latitude) * 111.32
        let dx = (p.longitude - q.longitude) * 111.32 * cos(p.latitude * .pi / 180)
        return (dx * dx + dy * dy).squareRoot()
    }

    static func filterAndDedup(_ stations: [Station], around origin: GeoPoint, fromKm: Double, toKm: Double) -> [Station] {
        let (latPad, lonPad) = TransitGrid.degrees(km: toKm, atLatitude: origin.latitude)
        var kept: [Station] = []
        for s in stations {
            if abs(s.latitude - origin.latitude) > latPad || abs(s.longitude - origin.longitude) > lonPad { continue }
            let d = distanceKm(origin, s.point)
            guard d > fromKm, d <= toKm, !kept.contains(where: { distanceKm($0.point, s.point) < 0.3 }) else { continue }
            kept.append(s)
        }
        return kept
    }

    func stations(around origin: GeoPoint, fromKm: Double, toKm: Double) async -> ([Station], StationReport) {
        let start = Date()
        var report = StationReport()
        let (latPad, lonPad) = TransitGrid.degrees(km: toKm, atLatitude: origin.latitude)

        let offline = catalog()
        if !offline.isEmpty {
            let inRegion = offline.contains {
                abs($0.latitude - origin.latitude) <= latPad
                    && abs($0.longitude - origin.longitude) <= lonPad
                    && Self.distanceKm(origin, $0.point) <= toKm
            }
            if inRegion {
                let kept = Self.filterAndDedup(offline, around: origin, fromKm: fromKm, toKm: toKm)
                report.tiles = 1
                report.cached = 1
                report.stations = kept.count
                report.ms = Int(Date().timeIntervalSince(start) * 1000)
                return (kept, report)
            }
        }

        let la0 = Int(((origin.latitude - latPad) / Self.tileLat).rounded(.down))
        let la1 = Int(((origin.latitude + latPad) / Self.tileLat).rounded(.down))
        let lo0 = Int(((origin.longitude - lonPad) / Self.tileLon).rounded(.down))
        let lo1 = Int(((origin.longitude + lonPad) / Self.tileLon).rounded(.down))
        var tiles: [(Int, Int)] = []
        for a in la0 ... la1 { for b in lo0 ... lo1 { tiles.append((a, b)) } }
        report.tiles = tiles.count

        let dir = directory
        let maxSearchConcurrency = 4
        let found = await withTaskGroup(of: ([Station]?, Bool).self) { group in
            var next = 0
            func enqueue() {
                guard next < tiles.count else { return }
                let (a, b) = tiles[next]
                next += 1
                group.addTask {
                    let file = dir.appendingPathComponent("\(a)_\(b).json")
                    if let data = try? Data(contentsOf: file), let cached = try? JSONDecoder().decode([Station].self, from: data) {
                        return (cached, true)
                    }
                    guard let fresh = await Self.search(tileLat: a, tileLon: b) else { return (nil, false) }
                    if let data = try? JSONEncoder().encode(fresh) { try? data.write(to: file, options: .atomic) }
                    return (fresh, false)
                }
            }
            for _ in 0 ..< min(maxSearchConcurrency, tiles.count) { enqueue() }
            var all: [([Station]?, Bool)] = []
            for await item in group {
                all.append(item)
                enqueue()
            }
            return all
        }
        var stations: [Station] = []
        for (list, cached) in found {
            guard let list else { report.failed += 1; continue }
            if cached { report.cached += 1 } else { report.searched += 1 }
            stations += list
        }

        let kept = Self.filterAndDedup(stations, around: origin, fromKm: fromKm, toKm: toKm)
        report.stations = kept.count
        report.ms = Int(Date().timeIntervalSince(start) * 1000)
        return (kept, report)
    }

    /// One tile's public-transport POIs outside the offline Japan catalog, or nil on error.
    @MainActor
    private static func search(tileLat a: Int, tileLon b: Int) async -> [Station]? {
        let region = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: (Double(a) + 0.5) * tileLat, longitude: (Double(b) + 0.5) * tileLon),
            span: MKCoordinateSpan(latitudeDelta: tileLat, longitudeDelta: tileLon)
        )
        let request = MKLocalPointsOfInterestRequest(coordinateRegion: region)
        request.pointOfInterestFilter = MKPointOfInterestFilter(including: [.publicTransport])
        do {
            let response = try await MKLocalSearch(request: request).start()
            return response.mapItems.compactMap { item in
                guard let name = item.name, !name.isEmpty else { return nil }
                let c: CLLocationCoordinate2D
                if #available(macOS 26.0, iOS 26.0, *) {
                    c = item.location.coordinate
                } else {
                    c = item.placemark.coordinate
                }
                return Station(name: name, latitude: c.latitude, longitude: c.longitude)
            }
        } catch {
            // MKError.placemarkNotFound: a tile with no station (sea) is a real answer.
            if (error as NSError).domain == MKErrorDomain, (error as NSError).code == Int(MKError.Code.placemarkNotFound.rawValue) {
                return []
            }
            return nil
        }
    }
}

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
    /// 5-03: 10-10 empirical runs verified 256+ distinct ad-hoc identifiers work cleanly without cross-id throttling,
    /// raising per-minute capacity from 10,000 to 12,800 Apple requests (64,000 batched points).
    static let poolLimit = 256
    static let supportDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Chizu")
    static let shared = TransitReachService(
        bundledDirectory: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers"),
        supportDirectory: supportDirectory
    )
    private static let log = Logger(subsystem: "com.herclyon.chizu", category: "transit")
    /// Helper processes running at once (see `fetch`): 32 stays on the peak 10-40 throughput plateau
    /// while avoiding the 30 s timeout saturation measured at 171 helpers.
    static let helpersAtOnce = 32
    private static let mintPrefix = "eta."
    /// codesign runs at once while filling the pool.
    private static let signingWidth = 8

    let bundledDirectory: URL
    let mintDirectory: URL
    private let ledger: LedgerStore
    private var pool: [EtaHelper]
    private var prewarmTask: Task<PrewarmReport, Never>?
    /// Complete results by cache key (see ReachDiskCache), bounded in RAM and persisted on disk.
    private static let maxMemoryCacheEntries = 16
    private var cache: [String: (date: Date, reach: TransitReach)] = [:]
    private var cacheOrder: [String] = []
    private let diskCache: ReachDiskCache
    /// Set by the probe to measure at another departure time.
    private var departureOverride: Date?

    private func rememberInMemory(_ key: String, date: Date, reach: TransitReach) {
        if cache[key] == nil {
            cacheOrder.append(key)
        }
        cache[key] = (date, reach)
        while cacheOrder.count > Self.maxMemoryCacheEntries {
            let oldest = cacheOrder.removeFirst()
            cache.removeValue(forKey: oldest)
        }
    }

    func setDepartureOverride(_ date: Date?) {
        departureOverride = date
        cache = [:]
        cacheOrder = []
    }

    init(bundledDirectory: URL, supportDirectory: URL) {
        self.bundledDirectory = bundledDirectory
        mintDirectory = supportDirectory.appendingPathComponent("helpers")
        try? FileManager.default.createDirectory(at: mintDirectory, withIntermediateDirectories: true)
        ledger = LedgerStore(url: supportDirectory.appendingPathComponent("quota-ledger.json"))
        diskCache = ReachDiskCache(directory: supportDirectory.appendingPathComponent("reach-cache"))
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
    /// Points Apple will still answer this minute, over the whole pool
    /// (requests left x destinations per request).
    func quotaLeft() -> Int {
        let now = Date()
        let current = ledger.read()
        return pool.reduce(0) { $0 + current.remaining($1.identifier, now: now) } * batchSize
    }

    /// Points one minute of the whole pool covers.
    var capacity: Int { pool.count * QuotaLedger.perWindow * batchSize }

    /// Destinations per Apple request: 5 while batching works (see
    /// Sources/EtaHelper/main.swift, EtaBatch), 1 after a helper reports it
    /// does not.
    private(set) var batchSize = 5
    /// Probe only: "skip" or "drop" makes the helpers' batching fail, to
    /// test the fallback.
    private var breakBatch: String?

    func setBreakBatch(_ mode: String?) {
        breakBatch = mode
        cache = [:]
        cacheOrder = []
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

    /// Round 1: the main grid (~1.33 km); its rings go to `draw` at once.
    /// Round 2 (in the background): the far stations (15-45 km) and the
    /// ~0.44 km lattice of every cell a ring runs through, then `draw`
    /// again. Round 3: the nodes around far stations reached in time and
    /// the ~0.22 km fill of the ring cells; the final rings are returned.
    /// One tap spends at most one minute of the pool. A cache hit skips
    /// `draw`.
    func reach(
        from tapped: GeoPoint, departure requested: Date? = nil,
        draw: @Sendable ([IsochroneRing]) async -> Void = { _ in }
    ) async throws -> TransitReach {
        let origin = IsochroneService.rounded(tapped)
        let fixed = requested ?? departureOverride
        let departureRule = fixed.map { "at-\(ISO8601DateFormatter().string(from: $0))" } ?? TransitSchedule.rule
        let cacheKey = ReachDiskCache.key(origin: origin, departureRule: departureRule)
        // The fallback test (breakBatch) must really ask Apple.
        if breakBatch == nil {
            if let hit = cache[cacheKey], Date().timeIntervalSince(hit.date) < ReachDiskCache.lifetime {
                Self.log.notice("cache hit (memory) transit at \(origin.latitude, privacy: .public),\(origin.longitude, privacy: .public)")
                var reach = hit.reach
                reach.fromCache = true
                return reach
            }
            if let stored = diskCache.load(cacheKey) {
                let reach = stored.reach()
                rememberInMemory(cacheKey, date: stored.savedAt, reach: reach)
                Self.log.notice("cache hit (disk) transit at \(origin.latitude, privacy: .public),\(origin.longitude, privacy: .public) saved \(stored.savedAt, privacy: .public)")
                return reach
            }
        }
        guard FileManager.default.isExecutableFile(atPath: bundledDirectory.appendingPathComponent("eta1").path) else {
            throw TransitError.helpersMissing
        }

        // A tap right after launch waits for the pool to be filled.
        _ = await prewarm()
        let start = Date()
        let departure = fixed ?? TransitSchedule.departure(after: start)
        let grid = TransitGrid(origin: origin)
        var field = TransitField(grid: grid)
        // Far stations are looked up (or read from cache) while round 1 runs.
        async let stationsTask = StationIndex.shared.stations(
            around: origin, fromKm: TransitGrid.radiusKm, toKm: OuterField.radiusKm
        )

        // Round 1.
        let coarseNodes = grid.coarseQueryNodes
        let (coarseResults, coarse) = try await fetch(coarseNodes.map { grid.coordinate(x: Double($0.x), y: Double($0.y)) }, from: origin, departure: departure, single: true)
        for (n, r) in zip(coarseNodes, coarseResults) { field[n.x, n.y] = Self.state(r) }
        if coarse.ok == 0 {
            if coarse.unanswered > 0 { throw TransitError.quotaUsedUp }
            if coarse.noRoute > 0 { throw TransitError.noRoute }
            throw TransitError.offline
        }
        try Task.checkCancellation()
        await draw(field.rings())
        let firstDrawMs = Int(Date().timeIntervalSince(start) * 1000)
        try Task.checkCancellation()

        // Round 2: far stations first (they decide whether far places show
        // at all), then the ring cells at ~0.44 km, as far as the quota goes.
        // A tap spends at most one minute of the whole pool (identifiers x
        // 50).
        let (stations, stationReport) = await stationsTask
        let outer = OuterField(grid: grid)
        let ringCells = field.refineCells()
        let passes = field.refinePasses(cells: ringCells)
        // Budgets in points: requests left (this tap's minute and the pool's
        // ledger) x destinations per request.
        let tapRequests = pool.count * QuotaLedger.perWindow
        var spent = coarse.appleRequests
        func budget() -> Int { max(0, min(quotaLeft(), (tapRequests - spent) * batchSize)) }
        let budget2 = budget()
        let stationTake = min(stations.count, budget2)
        let take2 = min(passes[0].count, budget2 - stationTake)
        let round2Points = stations.prefix(stationTake).map(\.point)
            + passes[0].prefix(take2).map { grid.coordinate(x: Double($0.x), y: Double($0.y)) }
        var (round2Results, refine) = try await fetch(round2Points, from: origin, departure: departure)
        spent += refine.appleRequests
        for (n, r) in zip(passes[0].prefix(take2), round2Results.dropFirst(stationTake)) { field[n.x, n.y] = Self.state(r) }
        var measured: [(GeoPoint, Double)] = []
        var hits: [(station: Station, minutes: Double)] = []
        for (s, r) in zip(stations.prefix(stationTake), round2Results.prefix(stationTake)) {
            guard let m = r?.minutes else { continue }
            measured.append((s.point, m))
            if m <= Double(TransitField.limitMinutes) { hits.append((s, m)) }
        }
        round2Results = []
        try Task.checkCancellation()
        let stationMinutes = measured
        var raster = ReachRaster(inner: field, outer: outer, stations: stationMinutes)
        await draw(Self.withStationDiscs(raster.rings(), hits: hits))
        let secondDrawMs = Int(Date().timeIntervalSince(start) * 1000)
        try Task.checkCancellation()

        // Round 3: the raster nodes ~0.66 km around each station reached in
        // time (so an area served by several stations joins up), then the
        // ring cells at ~0.22 km (plus any ~0.44 km nodes round 2 had no
        // quota for).
        let around = hits.flatMap { raster.neighbours(of: $0.station.point) }
        let fill = Array(passes[0].dropFirst(take2)) + passes.dropFirst().flatMap { $0 }
        let budget3 = budget()
        let aroundTake = min(around.count, budget3)
        let fillTake = min(fill.count, budget3 - aroundTake)
        let round3Points = Array(around.prefix(aroundTake))
            + fill.prefix(fillTake).map { grid.coordinate(x: Double($0.x), y: Double($0.y)) }
        var (round3Results, round3) = try await fetch(round3Points, from: origin, departure: departure)
        refine.skipped = stations.count - stationTake
        round3.skipped = (around.count - aroundTake) + (fill.count - fillTake)
        for (p, r) in zip(around.prefix(aroundTake), round3Results) {
            measured.append((p, r?.minutes ?? TransitField.overLimit))
        }
        for (n, r) in zip(fill.prefix(fillTake), round3Results.dropFirst(aroundTake)) { field[n.x, n.y] = Self.state(r) }
        round3Results = []
        let refineSpacing = field.spacing(of: ringCells)
        try Task.checkCancellation()
        let overrides = Array(measured.dropFirst(stationMinutes.count))
        raster = ReachRaster(inner: field, outer: outer, overrides: overrides, stations: stationMinutes)

        let rings = Self.withStationDiscs(raster.rings(), hits: hits)
        let totalMs = Int(Date().timeIntervalSince(start) * 1000)
        let complete = TransitReach.isComplete(coarse: coarse, refine: refine, round3: round3)
        var reach = TransitReach(
            rings: rings, coarse: coarse, refine: refine, round3: round3,
            totalMs: totalMs, firstDrawMs: firstDrawMs,
            coarseMinutes: coarseNodes.compactMap {
                if case let .minutes(m) = field[$0.x, $0.y] { return m } else { return nil }
            },
            warning: complete ? nil : coarse.unanswered > 0 ? TransitError.quotaUsedUp.errorDescription : TransitError.partial.errorDescription
        )
        reach.stations = stationReport
        reach.stationHits = hits.map { ($0.station.name, $0.minutes) }
        reach.secondDrawMs = secondDrawMs
        reach.departure = departure
        reach.refineSpacing = refineSpacing
        reach.raster = raster
        reach.field = field
        let summary = rings.map { "\($0.minutes)min:\($0.pointCount)pts" }.joined(separator: " ")
        Self.log.notice("transit at \(origin.latitude, privacy: .public),\(origin.longitude, privacy: .public) in \(totalMs, privacy: .public) ms; coarse \(coarse.description, privacy: .public); round2 \(refine.description, privacy: .public) cells \(refineSpacing.description, privacy: .public); stations \(stationReport.description, privacy: .public) hits \(hits.count, privacy: .public); round3 \(round3.description, privacy: .public); rings \(summary, privacy: .public)")
        // Only a complete map is kept: a tap that ran short of quota is
        // asked again next time instead of being kept for a week.
        if complete {
            let now = Date()
            rememberInMemory(cacheKey, date: now, reach: reach)
            diskCache.save(StoredReach(
                key: cacheKey, savedAt: now, origin: origin, reach: reach, field: field,
                stationMinutes: stationMinutes, overrides: overrides
            ))
        }
        return reach
    }

    /// For each far station reached within the limit, the area within
    /// walking distance (80 m a minute, straight line) at every ring level it
    /// reaches, where the raster does not already cover the station at that
    /// level: e.g. Kyoto Station at 33 minutes is only 160 m of walk inside
    /// 35, far below the raster's ~0.66 km step. Each level's disc is nested
    /// in the next, so the fade and the 35-minute edge look as elsewhere.
    static func withStationDiscs(_ rings: [IsochroneRing], hits: [(station: Station, minutes: Double)]) -> [IsochroneRing] {
        guard !hits.isEmpty else { return rings }
        var byLevel = Dictionary(uniqueKeysWithValues: rings.map { ($0.minutes, $0) })
        for level in TransitField.levels {
            for hit in hits where hit.minutes < Double(level) {
                let p = hit.station.point
                let ring = byLevel[level] ?? IsochroneRing(minutes: level, polygons: [])
                let covered = ring.polygons.contains { poly in
                    MarchingSquares.contains(poly.exterior.map { (x: $0.longitude, y: $0.latitude) }, (x: p.longitude, y: p.latitude))
                }
                guard !covered else { continue }
                let radiusKm = (Double(level) - hit.minutes) * ReachRaster.walkMetresPerMinute / 1000
                let (dLat, dLon) = TransitGrid.degrees(km: radiusKm, atLatitude: p.latitude)
                let disc = (0 ..< 24).map { k -> GeoPoint in
                    let a = Double(k) / 24 * 2 * .pi
                    return GeoPoint(latitude: p.latitude + dLat * sin(a), longitude: p.longitude + dLon * cos(a))
                }
                byLevel[level] = IsochroneRing(minutes: level, polygons: ring.polygons + [IsochronePolygon(exterior: disc, holes: [])])
            }
        }
        return byLevel.values.sorted { $0.minutes < $1.minutes }
    }

    /// Node state for one fetch result; nil means it was never answered.
    /// A query that failed (timeout, network) is not "no route": it stays
    /// unanswered, so a fine node interpolates instead of counting as over
    /// the limit.
    private static func state(_ r: HelperOutput.Result?) -> NodeState {
        guard let r else { return .unanswered }
        if let m = r.minutes { return .minutes(m) }
        return r.error == "notFound" ? .noRoute : .unanswered
    }

    /// Fetches travel times to `points`, spreading them over identifiers
    /// with quota left and retrying throttled points elsewhere. Results are
    /// in input order; nil where the quota ran out first.
    /// `single`: one destination per request even while batching works.
    /// More requests in flight answer a small round sooner (10-03, Umeda,
    /// 400 grid points: 3.1 s one by one, 5.5 s in fives), so round 1 asks
    /// one by one; the bigger rounds batch to spare the quota.
    private func fetch(_ points: [GeoPoint], from origin: GeoPoint, departure: Date, single: Bool = false) async throws -> ([HelperOutput.Result?], RoundStats) {
        var stats = RoundStats(points: points.count)
        var results = [HelperOutput.Result?](repeating: nil, count: points.count)
        guard !points.isEmpty else { return (results, stats) }
        let start = Date()
        let departureText = ISO8601DateFormatter().string(from: departure)
        let originPair = [origin.latitude, origin.longitude]
        var pending = Array(points.indices)
        var retried = Set<Int>()

        while !pending.isEmpty {
            // Hand out batches to identifiers with quota left, fullest first,
            // reserving them in the shared ledger in one locked step.
            // Points are spread over at least `helpersAtOnce` helpers, so
            // none of them carries a long tail.
            let helpers = pool
            let want = pending.count
            let batch = single ? 1 : batchSize
            let chunk = max(10, (want + Self.helpersAtOnce - 1) / Self.helpersAtOnce)
            let plan: [(helper: EtaHelper, take: Int, reserved: Int, allowed: Int)] = ledger.update { ledger in
                let now = Date()
                var left = want
                var plan: [(helper: EtaHelper, take: Int, reserved: Int, allowed: Int)] = []
                let ids = helpers
                    .map { (helper: $0, left: ledger.remaining($0.identifier, now: now)) }
                    .filter { $0.left > 0 }
                    .sorted { $0.left > $1.left }
                for id in ids where left > 0 {
                    let take = min(id.left * batch, left, chunk)
                    let reserved = (take + batch - 1) / batch
                    plan.append((id.helper, take, reserved, id.left))
                    left -= take
                    ledger.record(id.helper.identifier, count: reserved, now: now)
                }
                return plan
            }
            var batches: [(helper: EtaHelper, indices: [Int], reserved: Int, allowed: Int)] = []
            for step in plan {
                batches.append((step.helper, Array(pending.prefix(step.take)), step.reserved, step.allowed))
                pending.removeFirst(step.take)
            }
            if batches.isEmpty { break }

            // At most `helpersAtOnce` run together. Apple's answer rate is the
            // limit, not the helpers: measured 10-03 (Umeda ring points,
            // batched), 1 helper 76 points a second, 2 helpers 122, 5 149,
            // 10-40 helpers 169-180; with 171 at once a third of them hit the
            // helper's 30 s deadline. The rate depends on the origin: 20 x
            // 250 points ran at 95-180 a second from Umeda, 327-342 from
            // Kyoto, 430 from Sannomiya.
            let outputs = try await withThrowingTaskGroup(of: (EtaHelper, [Int], Int, HelperOutput?).self) { group in
                var queue = batches[...]
                func input(_ b: (helper: EtaHelper, indices: [Int], reserved: Int, allowed: Int)) throws -> Data {
                    let coords = b.indices.map { [points[$0].latitude, points[$0].longitude] }
                    var json: [String: Any] = [
                        "origin": originPair, "points": coords, "departure": departureText,
                        "batch": batch, "maxRequests": b.allowed,
                    ]
                    if let breakBatch { json["breakBatch"] = breakBatch }
                    return try JSONSerialization.data(withJSONObject: json)
                }
                func launch(_ b: (helper: EtaHelper, indices: [Int], reserved: Int, allowed: Int)) throws {
                    let data = try input(b)
                    group.addTask { (b.helper, b.indices, b.reserved, try await Self.run(helper: b.helper.url, input: data)) }
                }
                while queue.count > batches.count - Self.helpersAtOnce, let b = queue.popFirst() { try launch(b) }
                var all: [(EtaHelper, [Int], Int, HelperOutput?)] = []
                for try await item in group {
                    all.append(item)
                    if let b = queue.popFirst() { try launch(b) }
                }
                return all
            }
            stats.requests += batches.count

            for (helper, indices, reserved, output) in outputs {
                if let output {
                    stats.appleRequests += output.requests
                    stats.batched += output.batched
                    // Batching fell back to one request a point: book the
                    // extra requests, and stop batching for this session.
                    if output.requests > reserved {
                        let id = helper.identifier, extra = output.requests - reserved
                        ledger.update { $0.record(id, count: extra, now: Date()) }
                    }
                    if batchSize > 1, output.batchWorks == false {
                        Self.log.error("batched ETA did not work in \(helper.url.lastPathComponent, privacy: .public); one destination per request from now on")
                        batchSize = 1
                        stats.batchFailed = true
                    }
                }
                guard let output, output.results.count == indices.count else {
                    Self.log.error("helper \(helper.url.lastPathComponent, privacy: .public) gave no usable output")
                    stats.failed += indices.count
                    for i in indices { results[i] = HelperOutput.Result(minutes: nil, error: "other", detail: "helper failed", resetSeconds: nil) }
                    continue
                }
                var blocked = false
                for (i, r) in zip(indices, output.results) {
                    if r.minutes != nil {
                        results[i] = r
                        stats.ok += 1
                    } else if r.error == "timeout" || r.error == "network", retried.insert(i).inserted {
                        // Once more on another identifier; a second miss stands.
                        stats.retried += 1
                        pending.append(i)
                    } else if r.error == "retry" {
                        // Not asked (batching fell back and ran out of requests).
                        pending.append(i)
                    } else if r.error == "throttled" {
                        stats.throttled += 1
                        pending.append(i)
                        if !blocked {
                            blocked = true
                            let id = helper.identifier, reset = r.resetSeconds
                            ledger.update { $0.block(id, seconds: reset, now: Date()) }
                        }
                    } else {
                        results[i] = r
                        if r.error == "notFound" { stats.noRoute += 1 } else { stats.failed += 1 }
                    }
                }
            }
            try Task.checkCancellation()
        }

        stats.unanswered = pending.count
        stats.ms = Int(Date().timeIntervalSince(start) * 1000)
        return (results, stats)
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
            try Task.checkCancellation()
            try process.run()
            try? stdin.fileHandleForWriting.write(contentsOf: input)
            try? stdin.fileHandleForWriting.close()
            // Read to EOF and wait for the exit off the cooperative pool, so a
            // full pipe never blocks the helper and no Swift thread blocks.
            let data = await withCheckedContinuation { (continuation: CheckedContinuation<Data, Never>) in
                DispatchQueue.global().async {
                    let data = stdout.fileHandleForReading.readDataToEndOfFile()
                    try? stdout.fileHandleForReading.close()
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
