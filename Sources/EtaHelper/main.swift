// eta-helper: asks Apple Maps (MKDirections.calculateETA, transit) how long
// public transport takes from one origin to many points.
//
// Apple rate-limits these requests per code-signing identifier (about 50 per
// minute), so the app ships this one executable as twenty copies, each ad-hoc
// signed with its own identifier (com.herclyon.chizu.eta1 ... eta20), and
// spreads a grid over them. See Scripts/embed-eta-helpers.sh.
//
// stdin:  {"origin":[lat,lon], "points":[[lat,lon],...],
//          "departure":"2026-10-03T05:00:00+09:00"?, "timeout":30?}
// stdout: {"identifier":"com.herclyon.chizu.eta1", "elapsedMs":1600,
//          "results":[{"minutes":23.5},
//                     {"minutes":null,"error":"throttled","detail":"...","resetSeconds":47}]}
// One result per input point, in input order. Error kinds:
//   throttled  Apple refused: this identifier's per-minute quota is used up
//   notFound   no transit route (sea, no service at this hour)
//   network    the Mac could not reach Apple
//   timeout    no answer before the deadline
//   other      anything else; detail has domain, code and message
import Foundation
import MapKit
import Security

struct Input: Decodable {
    var origin: [Double]
    var points: [[Double]]
    var departure: String?
    var timeout: Double?
}

struct PointResult: Encodable {
    var minutes: Double?
    var error: String?
    var detail: String?
    /// For "throttled": seconds until Apple resets this identifier's quota.
    var resetSeconds: Int?

    enum CodingKeys: String, CodingKey { case minutes, error, detail, resetSeconds }

    // Always writes "minutes" (null on failure) so the caller sees every point.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(minutes, forKey: .minutes)
        try c.encodeIfPresent(error, forKey: .error)
        try c.encodeIfPresent(detail, forKey: .detail)
        try c.encodeIfPresent(resetSeconds, forKey: .resetSeconds)
    }
}

struct Output: Encodable {
    var identifier: String
    var elapsedMs: Int
    var results: [PointResult]
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("eta-helper: \(message)\n".utf8))
    exit(2)
}

/// The code-signing identifier Apple sees for this process.
func signingIdentifier() -> String {
    var code: SecCode?
    var staticCode: SecStaticCode?
    var info: CFDictionary?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
          SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
          SecCodeCopySigningInformation(staticCode, [], &info) == errSecSuccess,
          let dict = info as? [String: Any],
          let id = dict[kSecCodeInfoIdentifier as String] as? String
    else { return "unknown" }
    return id
}

func mapItem(_ p: [Double]) -> MKMapItem {
    let coordinate = CLLocationCoordinate2D(latitude: p[0], longitude: p[1])
    if #available(macOS 26.0, *) {
        return MKMapItem(location: CLLocation(latitude: p[0], longitude: p[1]), address: nil)
    } else {
        return MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
    }
}

/// Sorts a calculateETA failure. On macOS 27 both a throttled request and a
/// point with no route come back as MKErrorDomain 4 ("Directions are not
/// available"); they differ only in the GEO error tucked into userInfo:
///   throttled: NSUnderlyingError GEOErrorDomain -3 whose details carry
///              intervalType BurstThrottler, maxRequests 50, windowSize 60,
///              timeUntilReset N, keyPath "app:<signing identifier>/..."
///   no route:  NSDebugDescription FAILED_NO_RESULT
func classify(_ error: Error) -> PointResult {
    let ns = error as NSError
    let geo = ns.userInfo["MKErrorGEOErrorUserInfo"] as? [String: Any] ?? [:]
    let underlying = (geo[NSUnderlyingErrorKey] as? NSError) ?? (ns.userInfo[NSUnderlyingErrorKey] as? NSError)
    let debug = geo[NSDebugDescriptionErrorKey] as? String ?? ""
    let text = "\(ns.domain) \(ns.code) \(debug) \(underlying.map { "\($0.domain) \($0.code) \($0.userInfo)" } ?? "")"

    if text.contains("Throttler") || (underlying?.domain == "GEOErrorDomain" && underlying?.code == -3)
        || (ns.domain == MKErrorDomain && ns.code == Int(MKError.Code.loadingThrottled.rawValue)) {
        let reset = (underlying?.userInfo["timeUntilReset"] as? NSNumber)?.intValue
        return PointResult(error: "throttled", detail: reset.map { "quota resets in \($0) s" } ?? "throttled", resetSeconds: reset)
    }
    if debug == "FAILED_NO_RESULT" || (ns.domain == MKErrorDomain && ns.code == Int(MKError.Code.directionsNotFound.rawValue)) {
        return PointResult(error: "notFound", detail: "no transit route")
    }
    if ns.domain == NSURLErrorDomain || underlying?.domain == NSURLErrorDomain {
        return PointResult(error: "network", detail: "\(ns.domain) \(ns.code): \(ns.localizedDescription)")
    }
    return PointResult(error: "other", detail: String(text.prefix(300)))
}

let input: Input
do {
    input = try JSONDecoder().decode(Input.self, from: FileHandle.standardInput.readDataToEndOfFile())
} catch {
    fail("bad input JSON: \(error)")
}
guard input.origin.count == 2, input.points.allSatisfy({ $0.count == 2 }) else {
    fail("origin and points must be [lat, lon]")
}

let departure = input.departure.flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date()
let start = Date()
let identifier = signingIdentifier()

@MainActor var results = [PointResult?](repeating: nil, count: input.points.count)
@MainActor var printed = false

/// Prints whatever has arrived (unanswered points become "timeout") and exits.
@MainActor func finish() -> Never {
    if !printed {
        printed = true
        let output = Output(
            identifier: identifier,
            elapsedMs: Int(Date().timeIntervalSince(start) * 1000),
            results: results.map { $0 ?? PointResult(error: "timeout", detail: "no answer before the deadline") }
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        FileHandle.standardOutput.write((try? encoder.encode(output)) ?? Data())
        FileHandle.standardOutput.write(Data("\n".utf8))
    }
    exit(0)
}

Task { @MainActor in
    let source = mapItem(input.origin)
    await withTaskGroup(of: (Int, PointResult).self) { group in
        for (index, point) in input.points.enumerated() {
            group.addTask { @MainActor in
                let request = MKDirections.Request()
                request.source = source
                request.destination = mapItem(point)
                request.transportType = .transit
                request.departureDate = departure
                do {
                    let eta = try await MKDirections(request: request).calculateETA()
                    return (index, PointResult(minutes: (eta.expectedTravelTime / 60 * 10).rounded() / 10))
                } catch {
                    return (index, classify(error))
                }
            }
        }
        for await (index, result) in group { results[index] = result }
    }
    finish()
}

// MapKit delivers its callbacks on the main run loop.
let deadline = Date().addingTimeInterval(input.timeout ?? 30)
while Date() < deadline {
    RunLoop.main.run(until: min(deadline, Date().addingTimeInterval(0.5)))
}
MainActor.assumeIsolated { finish() }
