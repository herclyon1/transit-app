// Command-line check for the map-layer reader (Sources/Data/Layers.swift).
// Run: Tests/LayersCheck/run.sh [<exported layer dir>]
import CryptoKit
import Foundation
import MapKit

func check(_ cond: Bool, _ msg: String) { if !cond { print("FAIL: \(msg)"); exit(1) } }

@main
struct LayersCheck {
    static func main() async throws {
        // 1. GCJ-02 -> WGS-84, against lulc.py gcj2wgs (python, 10-16):
        //    Beimen 43.805181,87.622858 -> 43.8039605995712,87.62000561699234.
        let w = ChinaDatum.gcjToWgs(latitude: 43.805181, longitude: 87.622858)
        check(abs(w.latitude - 43.8039605995712) < 1e-7 && abs(w.longitude - 87.62000561699234) < 1e-7, "gcjToWgs matches lulc.py")
        let back = ChinaDatum.wgsToGcj(latitude: w.latitude, longitude: w.longitude)
        check(abs(back.0 - 43.805181) < 1e-6 && abs(back.1 - 87.622858) < 1e-6, "round trip within 0.1 m")
        let p = LayerGeometry.coordinate(lon: 135.5, lat: 34.6, datum: "wgs84")
        check(p.latitude == 34.6 && p.longitude == 135.5, "wgs84 passes through")
        let g = LayerGeometry.coordinate(lon: 87.622858, lat: 43.805181, datum: "gcj02")
        check(abs(g.latitude - w.latitude) < 1e-9, "gcj02 layers are converted for MapKit")
        print("datum: ok (Urumqi Beimen moves \(Int(((43.805181 - w.latitude) * 111195).rounded())) m north, \(Int(((87.622858 - w.longitude) * 111195 * cos(43.8 * .pi / 180)).rounded())) m east)")

        // 2. A synthetic layer: outline + hole, decode, convert, sync from file:// with checksum.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("chizu-layers-check-\(UUID().uuidString)")
        let src = tmp.appendingPathComponent("src"), cache = tmp.appendingPathComponent("cache")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let layerJSON = ##"{"id":"t","group":"测试","title":"测试图层","datum":"wgs84","updated":"2026-10-16 00:00","source":"测试","legend":[{"color":"#F09300","text":"坐车 40 分"}],"notes":[],"parts":[{"name":"a","fill":"#F09300","fillOpacity":0.2,"stroke":"#F09300","strokeOpacity":1,"lineWidth":2,"polygons":[[[[0,0],[1,0],[1,1],[0,1]],[[0.2,0.2],[0.4,0.2],[0.4,0.4]]],[[[5,5],[6,5],[6,6]]]]}],"points":[{"name":"家","lat":0.5,"lon":0.5,"color":"#FFD60A"}],"region":{"lat":3,"lon":3,"latDelta":6,"lonDelta":6}}"##
        func write(_ layer: String) throws {
            let data = Data(layer.utf8)
            let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            try data.write(to: src.appendingPathComponent("t.json"))
            let index = #"{"format":1,"generated":"x","layers":[{"id":"t","group":"测试","title":"测试图层","file":"t.json","sha256":"\#(sha)","bytes":\#(data.count),"updated":"x"}]}"#
            try Data(index.utf8).write(to: src.appendingPathComponent("index.json"))
        }
        try write(layerJSON)
        let indexURL = src.appendingPathComponent("index.json")
        check(try await LayerStore.sync(indexURL: indexURL, directory: cache), "first sync copies the files")
        check(try await LayerStore.sync(indexURL: indexURL, directory: cache) == false, "second sync finds nothing new")
        let files = LayerStore.cached(in: cache)
        check(files.count == 1, "cached layer decodes")
        let layer = LayerGeometry.layer(files[0])
        check(layer.shapes.count == 2, "one shape per polygon")
        check(layer.shapes[0].polygon.interiorPolygons?.count == 1, "hole kept")
        check(layer.shapes[0].polygon.pointCount == 4, "outline points kept")
        check(layer.points.count == 1, "home point kept")
        // A changed file whose bytes do not match the index must not replace the cache.
        try write(layerJSON.replacingOccurrences(of: "坐车 40 分", with: "坐车 45 分"))
        var index = try String(contentsOf: indexURL, encoding: .utf8)
        index = index.replacingOccurrences(of: #""sha256":""#, with: #""sha256":"0"#)
        try index.write(to: indexURL, atomically: true, encoding: .utf8)
        do { _ = try await LayerStore.sync(indexURL: indexURL, directory: cache); check(false, "bad checksum should throw") }
        catch let e as LayerError { print("bad checksum:", e.errorDescription!) }
        check(LayerStore.cached(in: cache).first?.legend.first?.text == "坐车 40 分", "old copy kept after a failed update")
        // A good update replaces it.
        try write(layerJSON.replacingOccurrences(of: "坐车 40 分", with: "坐车 45 分"))
        check(try await LayerStore.sync(indexURL: indexURL, directory: cache), "update copies the new file")
        check(LayerStore.cached(in: cache).first?.legend.first?.text == "坐车 45 分", "updated layer read")
        // Corrupt cached file while index.json still matches remote must self-heal.
        try Data("corrupted".utf8).write(to: cache.appendingPathComponent("t.json"), options: .atomic)
        check(try await LayerStore.sync(indexURL: indexURL, directory: cache), "corrupted cached file triggers re-download")
        check(LayerStore.cached(in: cache).first?.legend.first?.text == "坐车 45 分", "corrupted cached file restored")

        // Multi-file atomic update: if file 2 fails checksum, file 1 on disk must NOT be overwritten.
        let t2JSON = layerJSON.replacingOccurrences(of: #""id":"t""#, with: #""id":"t2""#).replacingOccurrences(of: "坐车 40 分", with: "图二旧版")
        func writePair(_ l1: String, _ l2: String, corruptSecondSha: Bool = false) throws {
            let d1 = Data(l1.utf8), d2 = Data(l2.utf8)
            let s1 = SHA256.hash(data: d1).map { String(format: "%02x", $0) }.joined()
            var s2 = SHA256.hash(data: d2).map { String(format: "%02x", $0) }.joined()
            if corruptSecondSha { s2 = "0" + String(s2.dropFirst()) }
            try d1.write(to: src.appendingPathComponent("t.json"))
            try d2.write(to: src.appendingPathComponent("t2.json"))
            let idx = #"{"format":1,"generated":"x","layers":[{"id":"t","group":"测试","title":"测试图层","file":"t.json","sha256":"\#(s1)","bytes":\#(d1.count),"updated":"x"},{"id":"t2","group":"测试","title":"测试图层2","file":"t2.json","sha256":"\#(s2)","bytes":\#(d2.count),"updated":"x"}]}"#
            try Data(idx.utf8).write(to: src.appendingPathComponent("index.json"))
        }
        try writePair(layerJSON.replacingOccurrences(of: "坐车 40 分", with: "图一旧版"), t2JSON)
        check(try await LayerStore.sync(indexURL: indexURL, directory: cache), "pair initial sync")
        try writePair(layerJSON.replacingOccurrences(of: "坐车 40 分", with: "图一新版"), t2JSON.replacingOccurrences(of: "图二旧版", with: "图二新版"), corruptSecondSha: true)
        do { _ = try await LayerStore.sync(indexURL: indexURL, directory: cache); check(false, "pair bad checksum should throw") }
        catch is LayerError {}
        let afterFail = LayerStore.cached(in: cache)
        check(afterFail.count == 2 && afterFail[0].legend.first?.text == "图一旧版" && afterFail[1].legend.first?.text == "图二旧版", "atomic sync leaves BOTH files at old copy when file 2 fails")
        print("cache sync: ok")

        // Open lines, dashes and named places (cn-tw): optional, so the older layers decode unchanged.
        let linesJSON = ##"{"id":"l","group":"测试","title":"线","datum":"wgs84","updated":"x","source":"x","legend":[],"notes":[],"parts":[{"name":"界","fill":"#CF6E6E","fillOpacity":0,"stroke":"#954F4F","strokeOpacity":0.9,"lineWidth":0.8,"polygons":[],"lines":[[[0,0],[1,1],[2,1]],[[3,3]]]},{"name":"争议","fill":"#5A5A5A","fillOpacity":0,"stroke":"#5A5A5A","strokeOpacity":1,"lineWidth":1.2,"dash":[5,4],"polygons":[[[[0,0],[1,0],[1,1]]]]}],"points":[{"name":"臺北市","lat":25,"lon":121.5,"color":"#425475","kind":"seat"},{"name":"藏南","lat":28,"lon":94,"color":"#5A5A5A","kind":"area"},{"name":"家","lat":0,"lon":0,"color":"#FFD60A"}],"region":{"lat":0,"lon":0,"latDelta":1,"lonDelta":1},"base":"muted"}"##
        let lined = LayerGeometry.layer(try JSONDecoder().decode(LayerFile.self, from: Data(linesJSON.utf8)))
        check(lined.lines.count == 1 && lined.lines[0].polyline.pointCount == 3, "a line of 3 points drawn, a 1-point line skipped")
        check(lined.lines[0].dash.isEmpty && lined.shapes[0].dash == [5, 4], "dash only where the part asks for it")
        check(lined.points.map(\.kind) == [.seat, .area, .home], "point kinds read; absent = home marker")
        check(lined.mutedBase && !layer.mutedBase, "muted base map only when the layer asks")
        let lined2 = LayerGeometry.layer(
            try JSONDecoder().decode(LayerFile.self, from: Data(linesJSON.replacingOccurrences(of: #""strokeOpacity":1"#, with: #""strokeOpacity":0.5"#).utf8))
        )
        check(lined.shapes[0].id != lined2.shapes[0].id, "style change produces new shape id without rebuilding entire Map")
        let lined3 = LayerGeometry.layer(
            try JSONDecoder().decode(LayerFile.self, from: Data(linesJSON.replacingOccurrences(of: #""lat":25"#, with: #""lat":25.1"#).utf8))
        )
        check(lined.points[0].id != lined3.points[0].id, "point change produces new point id without rebuilding entire Map")
        print("lines, dashes, places, style identity: ok")

        // 3. Real exported layers, if given: every polygon becomes one MKPolygon with its holes.
        if CommandLine.arguments.count > 1 {
            let dir = URL(fileURLWithPath: CommandLine.arguments[1])
            let real = LayerStore.cached(in: dir)
            check(!real.isEmpty, "exported layers decode")
            for f in real {
                let l = LayerGeometry.layer(f)
                let polys = f.parts.reduce(0) { $0 + $1.polygons.count }
                let holes = f.parts.reduce(0) { $0 + $1.polygons.reduce(0) { $0 + $1.count - 1 } }
                let drawnHoles = l.shapes.reduce(0) { $0 + ($1.polygon.interiorPolygons?.count ?? 0) }
                let points = f.parts.reduce(0) { $0 + $1.polygons.reduce(0) { $0 + $1.reduce(0) { $0 + $1.count } } }
                let drawnPoints = l.shapes.reduce(0) { $0 + $1.polygon.pointCount + ($1.polygon.interiorPolygons ?? []).reduce(0) { $0 + $1.pointCount } }
                check(l.shapes.count == polys && drawnHoles == holes && drawnPoints == points, "\(f.id): every polygon, hole and point drawn")
                let lines = f.parts.reduce(0) { $0 + ($1.lines ?? []).filter { $0.count >= 2 }.count }
                check(l.lines.count == lines, "\(f.id): every line drawn")
                print("\(f.id) [\(f.datum)]: \(polys) polygons, \(holes) holes, \(points) points" +
                      (lines > 0 ? ", \(lines) lines" : "") + ", \(l.points.count) places")
            }
        }
        print("all layer checks passed")
    }
}
