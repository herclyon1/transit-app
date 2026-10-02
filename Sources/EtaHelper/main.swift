// eta-helper: asks Apple Maps (MKDirections.calculateETA, transit) how long
// public transport takes from one origin to many points.
//
// Apple rate-limits these requests per code-signing identifier (about 50 per
// minute), so the app ships this one executable as twenty copies, each ad-hoc
// signed with its own identifier (com.herclyon.chizu.eta1 ... eta20), and
// spreads a grid over them. See Scripts/embed-eta-helpers.sh.
//
// stdin:  {"origin":[lat,lon], "points":[[lat,lon],...],
//          "departure":"2026-10-03T05:00:00+09:00"?, "timeout":30?,
//          "batch":5?, "maxRequests":50?, "breakBatch":"skip"|"drop"?}
// stdout: {"identifier":"com.herclyon.chizu.eta1", "elapsedMs":1600,
//          "requests":10, "batched":40, "batchWorks":true,
//          "results":[{"minutes":23.5},
//                     {"minutes":null,"error":"throttled","detail":"...","resetSeconds":47}]}
// One result per input point, in input order. Error kinds:
//   throttled  Apple refused: this identifier's per-minute quota is used up
//   notFound   no transit route (sea, no service at this hour)
//   network    the Mac could not reach Apple
//   timeout    no answer before the deadline
//   retry      not asked: batching failed and this run's request budget
//              ran out; ask again elsewhere
//   other      anything else; detail has domain, code and message
//
// Batching ("batch" > 1, see EtaBatch below): one Apple request carries up
// to five destinations and counts once against the quota. It patches a
// private MapKit/GeoServices method, so it checks itself on every request:
// a point the batched answer does not cover is asked on its own, and
// "batchWorks" false tells the app to stop batching. "breakBatch" disables
// the patch ("skip") or lets it run without adding destinations ("drop"),
// to test that fallback.
import Foundation
import MapKit
import Security

struct Input: Decodable {
    var origin: [Double]
    var points: [[Double]]
    var departure: String?
    var timeout: Double?
    /// Destinations per Apple request (1 = no batching, at most 5).
    var batch: Int?
    /// Requests this run may make (Apple: 50 per identifier a minute).
    var maxRequests: Int?
    var breakBatch: String?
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
    /// Apple requests made (a batched request counts once).
    var requests: Int
    /// Points answered as extra destinations of a batched request.
    var batched: Int
    /// False when batching was asked for but did not work (patch missing,
    /// or no batched request came back with its extra destinations).
    var batchWorks: Bool
    var results: [PointResult]
}

/// Adds destinations to MapKit's transit ETA request on its way to geod.
///
/// MKDirections.calculateETA sends one GEOETARequest through
/// -[GEOETARequester startSimpleETARequest:auditToken:throttleToken:
/// callbackQueue:finished:networkActivity:error:]. The request holds a list
/// of destination waypoints; Apple's server answers each of them (in order,
/// in the response's etaResults) and counts the request once against the
/// per-identifier quota. More than five destinations and the server rejects
/// the whole request. Measured 10-03 (150 points, batched vs one by one):
/// 148 identical. This is private API, so every use is checked: points
/// whose answer is missing go back to one-by-one requests.
final class EtaBatch: @unchecked Sendable {
    static let maxDestinations = 5
    static let shared = EtaBatch()

    struct Extra { var minutes: Double?; var status: String }

    private let lock = NSLock()
    /// "lat,lon" of a request's first destination -> the extra points.
    private var groups: [String: [[Double]]] = [:]
    /// "lat,lon" of a request's first destination -> answers for all its
    /// destinations (first included), set when the response arrives.
    private var answers: [String: [Extra]] = [:]
    private(set) var installed = false
    /// "drop": the patch runs but adds nothing (tests the fallback).
    var dropExtras = false

    static func key(_ lat: Double, _ lon: Double) -> String { String(format: "%.6f,%.6f", lat, lon) }

    func register(first: [Double], extras: [[Double]]) {
        lock.withLock { groups[Self.key(first[0], first[1])] = extras }
    }

    func answers(first: [Double]) -> [Extra]? {
        lock.withLock { answers[Self.key(first[0], first[1])] }
    }

    private typealias StartFn = @convention(c) (AnyObject, Selector, AnyObject, AnyObject?, AnyObject?, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> Void
    private typealias AtIndexFn = @convention(c) (AnyObject, Selector, UInt) -> AnyObject?
    private typealias Finished = @convention(block) (AnyObject?) -> Void

    /// Patches the requester; false when the class or method is gone.
    func install() -> Bool {
        let sel = NSSelectorFromString("startSimpleETARequest:auditToken:throttleToken:callbackQueue:finished:networkActivity:error:")
        guard let cls = NSClassFromString("GEOETARequester"), let method = class_getInstanceMethod(cls, sel) else { return false }
        let original = unsafeBitCast(method_getImplementation(method), to: StartFn.self)
        let block: @convention(block) (AnyObject, AnyObject, AnyObject?, AnyObject?, AnyObject?, AnyObject?, AnyObject?, AnyObject?) -> Void = {
            [self] requester, request, audit, throttle, queue, finished, activity, failure in
            var wrapped = finished
            if let first = self.addExtras(to: request), let finished {
                let done = unsafeBitCast(finished, to: Finished.self)
                let mine: Finished = { response in
                    self.record(response, first: first)
                    done(response)
                }
                wrapped = unsafeBitCast(mine, to: AnyObject.self)
            }
            original(requester, sel, request, audit, throttle, queue, wrapped, activity, failure)
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
        installed = true
        return true
    }

    /// Appends the registered extras to `request`; returns the first
    /// destination's key, or nil when this request is not one of ours.
    private func addExtras(to request: AnyObject) -> String? {
        guard let object = request as? NSObject else { return nil }
        let atIndex = NSSelectorFromString("destinationWaypointTypedAtIndex:")
        let add = NSSelectorFromString("addDestinationWaypointTyped:")
        guard object.responds(to: atIndex), object.responds(to: add) else { return nil }
        let get = unsafeBitCast(object.method(for: atIndex), to: AtIndexFn.self)
        guard let waypoint = get(object, atIndex, 0) as? NSObject,
              let centre = waypoint.value(forKeyPath: "waypointPlace.center") as? NSObject,
              let lat = (centre.value(forKey: "lat") as? NSNumber)?.doubleValue,
              let lon = (centre.value(forKey: "lng") as? NSNumber)?.doubleValue else { return nil }
        let first = Self.key(lat, lon)
        guard let extras = lock.withLock({ groups[first] }) else { return nil }
        if dropExtras { return first }
        for p in extras {
            guard let copy = waypoint.copy() as? NSObject,
                  let c = copy.value(forKeyPath: "waypointPlace.center") as? NSObject else { return first }
            c.setValue(p[0], forKey: "lat")
            c.setValue(p[1], forKey: "lng")
            copy.setValue(nil, forKeyPath: "waypointPlace.mapRegion")
            if let uid = copy.value(forKey: "uniqueWaypointId") as? NSObject {
                uid.setValue(UInt64.random(in: 1 ... UInt64.max), forKey: "low")
            }
            object.perform(add, with: copy)
        }
        return first
    }

    /// Keeps the answers for every destination, the first one included:
    /// when the first has no route but an extra does, MapKit reports the
    /// first as a 0-minute success (seen 10-03), so its status comes from
    /// here.
    private func record(_ response: AnyObject?, first: String) {
        guard let response = response as? NSObject,
              let results = response.value(forKey: "etaResults") as? [NSObject], results.count > 1 else { return }
        let describe = NSSelectorFromString("dictionaryRepresentation")
        let extras: [Extra] = results.map { result in
            guard result.responds(to: describe),
                  let dict = result.perform(describe)?.takeUnretainedValue() as? [String: Any],
                  let eta = (dict["sortedETA"] as? [[String: Any]])?.first else { return Extra(minutes: nil, status: "missing") }
            let status = eta["status"] as? String ?? "missing"
            let seconds = (eta["travelTimeBestEstimate"] as? NSNumber)?.doubleValue
            return Extra(minutes: status == "STATUS_SUCCESS" ? seconds.map { $0 / 60 } : nil, status: status)
        }
        lock.withLock { answers[first] = extras }
    }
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
let maxRequests = input.maxRequests ?? 50
let wantBatch = min(max(input.batch ?? 1, 1), EtaBatch.maxDestinations)
let batching = wantBatch > 1 && input.breakBatch != "skip" && EtaBatch.shared.install()
EtaBatch.shared.dropExtras = input.breakBatch == "drop"

@MainActor var results = [PointResult?](repeating: nil, count: input.points.count)
@MainActor var requests = 0
@MainActor var batchedCount = 0
/// Batched requests that came back answered, and how many of those carried
/// the extra destinations.
@MainActor var batchAnswered = 0
@MainActor var batchCovered = 0
@MainActor var printed = false

/// Prints whatever has arrived (unanswered points become "timeout") and exits.
@MainActor func finish() -> Never {
    if !printed {
        printed = true
        let output = Output(
            identifier: identifier,
            elapsedMs: Int(Date().timeIntervalSince(start) * 1000),
            requests: requests,
            batched: batchedCount,
            batchWorks: wantBatch == 1 || (batching && (batchAnswered == 0 || batchCovered > 0)),
            results: results.map { $0 ?? PointResult(error: "timeout", detail: "no answer before the deadline") }
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        FileHandle.standardOutput.write((try? encoder.encode(output)) ?? Data())
        FileHandle.standardOutput.write(Data("\n".utf8))
    }
    exit(0)
}

let source = mapItem(input.origin)

/// One Apple request for `point`; batched extras ride along when registered.
@MainActor func ask(_ point: [Double]) async -> PointResult {
    requests += 1
    let request = MKDirections.Request()
    request.source = source
    request.destination = mapItem(point)
    request.transportType = .transit
    request.departureDate = departure
    do {
        let eta = try await MKDirections(request: request).calculateETA()
        return PointResult(minutes: (eta.expectedTravelTime / 60 * 10).rounded() / 10)
    } catch {
        return classify(error)
    }
}

/// Asks `indices` one request each, as far as the request budget goes.
@MainActor func askEach(_ indices: [Int]) async {
    let budget = max(0, maxRequests - requests)
    for i in indices.dropFirst(budget) {
        results[i] = PointResult(error: "retry", detail: "request budget used up after batching failed")
    }
    await withTaskGroup(of: (Int, PointResult).self) { group in
        for i in indices.prefix(budget) {
            group.addTask { @MainActor in (i, await ask(input.points[i])) }
        }
        for await (i, r) in group { results[i] = r }
    }
}

Task { @MainActor in
    guard batching else {
        await askEach(Array(input.points.indices))
        finish()
    }
    // Groups of up to five points: the first goes through MapKit, the
    // others are added to its request on the way out.
    let groups = stride(from: 0, to: input.points.count, by: wantBatch).map {
        Array($0 ..< min($0 + wantBatch, input.points.count))
    }
    for g in groups {
        EtaBatch.shared.register(first: input.points[g[0]], extras: g.dropFirst().map { input.points[$0] })
    }
    var missing: [Int] = []
    await withTaskGroup(of: [Int].self) { group in
        for g in groups.prefix(maxRequests) {
            group.addTask { @MainActor in
                let first = await ask(input.points[g[0]])
                results[g[0]] = first
                let extras = Array(g.dropFirst())
                guard !extras.isEmpty else { return [] }
                if first.error == "throttled" || first.error == "network" || first.error == "timeout" {
                    // The request itself failed: so did its extras.
                    for i in extras { results[i] = first }
                    return []
                }
                batchAnswered += 1
                guard let answers = EtaBatch.shared.answers(first: input.points[g[0]]), answers.count == g.count else {
                    return extras
                }
                batchCovered += 1
                if answers[0].status != "STATUS_SUCCESS", answers[0].status != "missing" {
                    results[g[0]] = PointResult(error: "notFound", detail: "batched: \(answers[0].status)")
                }
                var again: [Int] = []
                for (i, a) in zip(extras, answers.dropFirst()) {
                    if let m = a.minutes {
                        results[i] = PointResult(minutes: (m * 10).rounded() / 10)
                        batchedCount += 1
                    } else if a.status == "missing" {
                        again.append(i)
                    } else {
                        results[i] = PointResult(error: "notFound", detail: "batched: \(a.status)")
                    }
                }
                return again
            }
        }
        for await again in group { missing += again }
    }
    for g in groups.dropFirst(maxRequests) {
        for i in g { results[i] = PointResult(error: "retry", detail: "more points than the request budget") }
    }
    // Self-check: whatever the batched answers did not cover is asked on
    // its own.
    if !missing.isEmpty { await askEach(missing) }
    finish()
}

// MapKit delivers its callbacks on the main run loop.
let deadline = Date().addingTimeInterval(input.timeout ?? 30)
while Date() < deadline {
    RunLoop.main.run(until: min(deadline, Date().addingTimeInterval(0.5)))
}
MainActor.assumeIsolated { finish() }
