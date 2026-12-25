// Linux stand-ins for the ARKit anchor and the subset of the app's cached extent used for distance tests.
import Foundation

typealias Point = SIMD3<Float>
typealias simd_float3 = Point
typealias simd_float4 = SIMD4<Float>
func dot(_ a: Point, _ b: Point) -> Float { (a * b).sum() }
func simd_length_squared(_ p: Point) -> Float { dot(p, p) }

struct PlaneAnchor {
    enum Classification { case wall, floor, ceiling, seat, table }
    let id = UUID()
}
enum WorldTracker {
    struct CachedPlaneData {
        let id: UUID
        let classification: PlaneAnchor.Classification
        let position, normal, right, forward: Point
        let halfWidth, halfHeight, boundingRadius: Float
    }
}

typealias Plane = (PlaneAnchor, WorldTracker.CachedPlaneData)
func plane(_ kind: PlaneAnchor.Classification, at position: Point, halfSize: Float = 1) -> Plane {
    let anchor = PlaneAnchor()
    let vertical = kind == .wall
    return (anchor, .init(id: anchor.id, classification: kind, position: position,
                          normal: vertical ? Point(1, 0, 0) : Point(0, 1, 0),
                          right: Point(0, 0, 1), forward: vertical ? Point(0, 1, 0) : Point(1, 0, 0),
                          halfWidth: halfSize, halfHeight: halfSize, boundingRadius: halfSize * sqrt(2)))
}

let systemUnderTest = ChaperoneSystem()
let wall = plane(.wall, at: Point(0, 0.85, 0))
let farHead = Point(3, 1.70, 0)
let nearHead = Point(0.15, 1.70, 0)
var pulses: [Bool] = []

@discardableResult
func tick(_ now: Double, _ planes: [Plane], head: Point = farHead, left: Point? = nil,
          right: Point? = nil, cm: Int = 30) -> [(PlaneAnchor, simd_float4)] {
    systemUnderTest.update(planes: planes, headPosition: head, leftController: left, rightController: right,
                           chaperoneDistanceCm: cm, now: now) { isLeft, amplitude, duration in
        precondition(amplitude > 0 && amplitude <= 0.6 && duration == 0.045)
        pulses.append(isLeft)
    }.renderables
}

// An absent controller must never be treated as a hand at the room origin.
for i in 0...30 { precondition(tick(1 + Double(i) / 90, [wall]).isEmpty) }
precondition(pulses.isEmpty)
systemUnderTest.reset()
precondition(tick(2, [wall], head: Point(0.31, 1.70, 0)).isEmpty)
systemUnderTest.reset()
let body = tick(3, [wall], head: nearHead)
precondition(body.count == 1 && abs(body[0].1.w - 0.28) < 0.0001 && pulses.isEmpty)
precondition(tick(3.1, [], head: nearHead).isEmpty)
systemUnderTest.reset()
precondition(tick(4, [wall], left: Point(0.21, 1, 0)).isEmpty)
systemUnderTest.reset()
let grip = Point(0.05, 1, 0)
precondition(tick(5, [wall], left: grip).count == 1 && pulses == [true])
tick(5.02, [wall], left: grip, right: grip)
precondition(pulses == [true, false])
tick(5.07, [wall], left: grip)
precondition(pulses == [true, false, true])
for i in 1...40 { tick(5.07 + Double(i) / 90, [wall]) }
precondition(tick(6, [wall]).isEmpty && pulses.count == 3)
precondition(tick(7, [wall], head: nearHead, right: grip, cm: 0).isEmpty)
precondition(!systemUnderTest.isEnabled && pulses.count == 3)
precondition(tick(7.01, [wall], right: grip).count == 1 && pulses.last == false)

// Test finite extents and excluded surfaces even with a controller directly on the plane.
systemUnderTest.reset()
precondition(tick(8, [wall], right: Point(0, 1, 1.21)).isEmpty)
for kind in [PlaneAnchor.Classification.floor, .ceiling] {
    systemUnderTest.reset()
    precondition(tick(9, [plane(kind, at: grip)], right: grip).isEmpty)
}
systemUnderTest.reset()
let seat = plane(.seat, at: Point(0, 0.5, 0))
let table = plane(.table, at: Point(0, 0.7, 0))
let seatedHead = Point(0, 1.35, 0)
for i in 0...1100 { tick(10 + Double(i) / 100, [seat, table], head: seatedHead) }
let seated = tick(21.01, [seat, table], head: seatedHead)
precondition(seated.count == 1 && seated[0].0.id == table.0.id)
tick(22, [seat], head: seatedHead, cm: 0)
precondition(tick(22.01, [seat], head: seatedHead).count == 1)
print("Chaperone checks passed (body, finite planes, controllers, pulses, tracking loss, seated mode, toggle reset)")
