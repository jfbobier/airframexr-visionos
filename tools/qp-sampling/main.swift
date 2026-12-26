// CPU reference for the full-frame video filter. No Apple SDK or headset required.
import Foundation

typealias Pair = SIMD2<Double>
let zero = Pair.zero
let one = Pair(repeating: 1)

func smooth(_ low: Double, _ high: Double, _ value: Double) -> Double {
    let t = min(1, max(0, (value - low) / (high - low)))
    return t * t * (3 - 2 * t)
}

// dx and dy are the changes in source texels across adjacent output samples.
func strength(_ dx: Pair, _ dy: Pair, chroma: Bool = false) -> Pair {
    let p = dx * dx + dy * dy
    let fade = 1 - smooth(1, 1.125 * 1.125, max(p.x, p.y))
    let low = chroma ? 0.55 : 0.85, high = chroma ? 0.70 : 0.95
    func axis(_ s: Double) -> Double { fade * (1 - smooth(low * low, high * high, s)) }
    return Pair(axis(p.x), axis(p.y))
}

func limiter(_ dx: Pair, _ dy: Pair) -> Double {
    let p = dx * dx + dy * dy
    return smooth(0.85 * 0.85, 0.90 * 0.90, max(p.x, p.y))
}

func baseline(_ dx: Pair, _ dy: Pair) -> Pair {
    max(abs(dx.x) + abs(dy.x), abs(dx.y) + abs(dy.y)) < 0.9 ? one : zero
}

func fetches(_ w: Pair) -> Int {
    1 + (w.x > 0 ? 2 : 0) + (w.y > 0 ? 2 : 0)
}

// Bilinear tap locations in texel-center coordinates (the first center is 0).
// The outer products omit the four corner taps, just like the Metal shader.
func kernel(_ p: Pair, _ w: Pair, amount: Double, read: (Pair) -> Double) -> Double {
    if w == zero { return read(p) }
    let base = Pair(floor(p.x), floor(p.y))
    let f = p - base
    let a = 0.5 * w * f * (one - f)
    let middle = one + a
    let center = base + (f + a * (3 * f - one)) / middle
    let value = read(center)
    var delta = 0.0
    for i in 0...1 where w[i] > 0 {
        var t = center
        t[i] = base[i] - 1
        let lo = read(t)
        t[i] = base[i] + 2
        let hi = read(t)
        let gain = a[i] * middle[1 - i]
        let correction = gain * (value - ((1 - f[i]) * lo + f[i] * hi))
        let limit = 0.5 * min(abs(value - lo), abs(value - hi))
        delta += correction + amount * (min(limit, max(-limit, correction)) - correction)
    }
    return value + delta / (1 - a.x * a.y)
}

func bilinear(_ p: Pair, _ texel: (Int, Int) -> Double) -> Double {
    let i = Int(floor(p.x)), j = Int(floor(p.y))
    let fx = p.x - Double(i), fy = p.y - Double(j)
    func line(_ y: Int) -> Double { (1 - fx) * texel(i,y) + fx * texel(i+1,y) }
    return (1 - fy) * line(j) + fy * line(j+1)
}

func sample(_ p: Pair, _ w: Pair, amount: Double, _ texel: (Int, Int) -> Double) -> Double {
    kernel(p, w, amount: amount) { bilinear($0, texel) }
}

// Independent polynomial form of the original five-tap approximation.
func reference(_ f: Pair, _ w: Pair, _ texel: (Int, Int) -> Double) -> Double {
    func weights(_ x: Double, _ strength: Double) -> [Double] {
        let old = [0.0, 1 - x, x, 0.0]
        let cubic = [-0.5*x + x*x - 0.5*x*x*x, 1 - 2.5*x*x + 1.5*x*x*x,
                     0.5*x + 2*x*x - 1.5*x*x*x, -0.5*x*x + 0.5*x*x*x]
        return (0..<4).map { old[$0] + strength * (cubic[$0] - old[$0]) }
    }
    let x = weights(f.x, w.x), y = weights(f.y, w.y)
    var sum = 0.0, result = 0.0
    for i in 0..<4 {
        for j in 0..<4 where (1...2).contains(i) || (1...2).contains(j) {
            sum += x[i] * y[j]
            result += texel(i-1, j-1) * x[i] * y[j]
        }
    }
    return result / sum
}

func overshoot(_ w: Pair, amount: Double, diagonal: Bool = false) -> Double {
    var worst = 0.0
    for phase in 0..<16 {
        for i in -192...192 {
            let p = Pair(Double(phase) / 16, Double(i) / 64)
            let value = sample(p, w, amount: amount) { x, y in
                (diagonal ? x + y : y) >= 0 ? 1 : 0
            }
            worst = max(worst, value - 1, -value)
        }
    }
    return worst
}

func checkFilter() {
    let pattern: (Int, Int) -> Double = { x, y in sin(Double(x + y * 7)) }
    var maxError = 0.0
    for w in [zero, one, Pair(0,1), Pair(1,0), Pair(0.2,0.85)] {
        for i in 0..<32 {
            for j in 0..<32 {
                let p = Pair(Double(i), Double(j)) / 32
                let a = sample(p, w, amount: 0, pattern), b = reference(p, w, pattern)
                precondition(a.isFinite && abs(sample(p, w, amount: 1) { _,_ in 1 } - 1) < 1e-12)
                maxError = max(maxError, abs(a - b))
                var n = 0
                let filtered = kernel(p, w, amount: 1) { point in
                    n += 1
                    return bilinear(point, pattern)
                }
                precondition(filtered.isFinite)
                let halfway = sample(p, w, amount: 0.5, pattern)
                precondition(abs(halfway - (a + filtered) / 2) < 1e-12)
                if w == zero { precondition(filtered == bilinear(p, pattern)) }
                if p == zero { precondition(filtered == pattern(0, 0)) }
                precondition(n == fetches(w))
            }
        }
        // Two adjacent eyes, value 0 on the left and 1 on the right. Test the
        // exact shared boundary (border ring) and fractional phases nearby.
        for width in [960, 1920, 3424, 4096] {
            for eye in 0...1 {
                let start = Double(eye * width), end = start + Double(width) - 1
                for i in -32...32 {
                    let x = Double(width) - 0.5 + Double(i) / 16
                    let p = Pair(min(end, max(start, x)), 4.25)
                    let result = kernel(p, w, amount: 1) { t in
                        let q = Pair(min(end, max(start, t.x)), t.y)
                        return bilinear(q) { u,_ in u < width ? 0 : 1 }
                    }
                    precondition(abs(result - Double(eye)) < 1e-12)
                }
            }
        }
    }
    precondition(maxError < 1e-12)
    precondition(strength(Pair(1,0), Pair(0,1)) == zero)
    precondition(strength(Pair(0.5,0), Pair(0,0.5), chroma: true) == one)
    precondition(strength(Pair(0.7,0), Pair(0,0.7), chroma: true) == zero)
    for i in 0...125 {
        let d = Double(i) / 100
        let dx = Pair(d,0), dy = Pair(0,0.5)
        let uv = strength(dx, dy, chroma: true)
        precondition(fetches(uv) <= fetches(strength(dx, dy)))
        if d <= 0.55 { precondition(uv == one) }
        if d >= 0.70 { precondition(uv.x == 0) }
    }
    precondition(strength(Pair(0.6,0), Pair(0,0.8)) == one)
    precondition(strength(Pair(1.2,0), Pair(0,0.5)) == zero)
    precondition(limiter(Pair(0.8, 0), Pair(0, 0.85)) == 0)
    precondition(limiter(Pair(0.6, 0), Pair(0, 0.90)) == 1)
    precondition(overshoot(one, amount: 1) < 1e-12)
    let mixed = strength(Pair(1, 0), Pair(0, 0.8))
    precondition(overshoot(mixed, amount: 1, diagonal: true) < overshoot(mixed, amount: 0, diagonal: true))
    print(String(format: "Filter checks passed. Max error before limiting vs polynomial %.3g", maxError))
}

struct Profile: Decodable {
    struct Map: Decodable {
        let frustum_tan, logical_px: [Double]
        let x, y: [[Double]]

        func scale(_ axis: Int, _ tangent: Double) -> Double {
            let degrees = atan(tangent) * 180 / Double.pi
            let table = axis == 0 ? x : y
            var a = table[0]
            for b in table.dropFirst() {
                if degrees <= b[0] {
                    let t = max(0, (degrees - a[0]) / (b[0] - a[0]))
                    return a[1] + t * (b[1] - a[1])
                }
                a = b
            }
            return a[1]
        }

        func density(_ axis: Int, _ tangent: Double) -> Double {
            logical_px[axis] * scale(axis, tangent) / (frustum_tan[2*axis] + frustum_tan[2*axis+1])
        }
    }
    let ratemap: Map
}

// Integrate over a tangent-space rectangle, weighting each cell by destination
// sample density. Aligned stationary eyes, no mask, 4:2:0, full-frame QP map.
func estimate(_ map: Profile.Map, _ box: [Double], _ eye: Pair, chroma: Bool = false) -> SIMD3<Double> {
    let n = 256
    let span = Pair(box[0]+box[1], box[2]+box[3])
    let source = eye / span
    let x = (0..<n).map { map.density(0, span.x * (Double($0)+0.5) / Double(n) - box[0]) }
    let y = (0..<n).map { map.density(1, box[2] - span.y * (Double($0)+0.5) / Double(n)) }
    var counts = SIMD3<Double>.zero, total = 0.0
    for u in x {
        for v in y {
            let dx = Pair(source.x / u, 0), dy = Pair(0, source.y / v)
            let a = 5 + fetches(baseline(dx, dy))
            let b = fetches(strength(dx, dy)) + fetches(strength(dx/2, dy/2, chroma: chroma))
            let c = b + (casAmount(dx, dy) > 0 ? 4 : 0)
            counts += SIMD3(Double(a), Double(b), Double(c)) * (u * v)
            total += u*v
        }
    }
    return counts / total
}

// Horizontal bars varying in Y. Use fractional phases, no codec and no noise.
func error(_ weight: Pair, cycles: Double, amount: Double) -> Double {
    let omega = 2 * Double.pi * cycles
    var squared = 0.0
    for xPhase in 0..<16 {
        for i in 0..<512 {
            let p = Pair(Double(xPhase) / 16, Double(i) / 64)
            let value = sample(p, weight, amount: amount) { _,j in sin(omega * Double(j)) }
            let delta = value - sin(omega * p.y)
            squared += delta * delta
        }
    }
    return sqrt(squared / (16 * 512))
}

// Luma-only AMD FidelityFX CAS adaptation, MIT notice in LICENSE.
// Square Y' as a low-cost approximation to
// linear light. Keep the corrected value inside the local cross range.
let casBlend = 0.25

func cas(_ c: Double, _ n: Double, _ s: Double, _ w: Double, _ e: Double) -> Double {
    let lo = min(c, n, s, w, e), hi = max(c, n, s, w, e)
    if lo <= 0 || hi >= 1 || hi == lo { return c }
    let amplitude = sqrt(min(lo * lo, 1 - hi * hi) / max(hi * hi, 1e-6))
    let weight = -amplitude / (8 - 3 * 0.5)
    let linear = (c*c + weight * (n*n + s*s + w*w + e*e)) / (1 + 4 * weight)
    return min(hi, max(lo, sqrt(max(0, linear))))
}

func casAmount(_ dx: Pair, _ dy: Pair) -> Double {
    let p = dx * dx + dy * dy
    return 1 - smooth(1, 1.125 * 1.125, max(p.x, p.y))
}

func checkCAS() {
    for i in 0...1023 {
        let c = Double(i) / 1023
        precondition(cas(c, c, c, c, c) == c)
        precondition(cas(c, 0, 1, c, c) == c)
        let values = [c, 0.28, 0.36, 0.42, 0.71]
        let result = cas(c, 0.28, 0.36, 0.42, 0.71)
        precondition(result >= values.min()! && result <= values.max()!)
    }
    precondition(cas(0.5, 0.45, 0.45, 0.45, 0.53) > 0.5)
    precondition(casAmount(Pair(1, 0), Pair(0, 0.875)) == 1)
    precondition(casAmount(Pair(1.125, 0), Pair(0, 0.875)) == 0)
    print("CAS checks passed")
}

// A patch with the Sharp center scale held constant. Both inputs are luma
// planes in little-endian 10-bit values in 16-bit words. Ignore outer taps
// that would need texture clamping. Peak value cancels in the PSNR change.
func compareLuma(referencePath: String, decodedPath: String) throws {
    let width = 2560, targetHeight = 1280, sourceHeight = 1120
    func load(_ path: String, height: Int) throws -> [Double] {
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        precondition(bytes.count == 2 * width * height)
        return bytes.withUnsafeBytes { buffer in
            buffer.bindMemory(to: UInt16.self).map { Double(UInt16(littleEndian: $0)) }
        }
    }
    let target = try load(referencePath, height: targetHeight)
    let video = try load(decodedPath, height: sourceHeight)
    let scale = Double(sourceHeight) / Double(targetHeight)
    let dx = Pair(1, 0), dy = Pair(0, scale)
    let old = baseline(dx, dy), new = strength(dx, dy), amount = limiter(dx, dy)
    precondition(old == zero && new.x == 0)
    var mse = Pair.zero
    var errorTerms = Pair.zero
    var totalGradient = SIMD3<Double>.zero
    var previous = [SIMD3<Double>](repeating: .zero, count: width)
    for j in 4..<(targetHeight - 4) {
        let y = (Double(j) + 0.5) * scale - 0.5
        for i in 2..<(width - 2) {
            let p = Pair(Double(i), y)
            let targetY = target[j * width + i]
            func texel(_ x: Int, _ y: Int) -> Double { video[y * width + x] }
            let a = sample(p, old, amount: 0, texel)
            let b = sample(p, new, amount: amount, texel)
            func side(_ x: Double, _ y: Double) -> Double {
                bilinear(p + Pair(x, y), texel) / 1023
            }
            let sharp = 1023 * cas(b / 1023, side(0,-1), side(0,1), side(-1,0), side(1,0))
            let delta = sharp - b
            errorTerms += Pair(2 * (b - targetY) * delta, delta * delta)
            let line = SIMD3(targetY, b, b + casBlend * delta)
            if j > 4 {
                let g = line - previous[i]
                totalGradient += SIMD3(abs(g.x), abs(g.y), abs(g.z))
            }
            previous[i] = line
            let e = Pair(a - targetY, b - targetY)
            mse += e * e
        }
    }
    let count = Double((targetHeight - 8) * (width - 4))
    mse /= count
    errorTerms /= count
    print(String(format: "Luma RMS %.4f -> %.4f, PSNR %+.3f dB",
                 sqrt(mse.x), sqrt(mse.y), 10 * log10(mse.x / mse.y)))
    for mix in [casBlend, 0.50, 1.0] {
        let result = mse.y + mix * (errorTerms.x + mix * errorTerms.y)
        print(String(format: " CAS at %.2f vs off %+.4f dB", mix, 10 * log10(mse.y / result)))
    }
    let gradient = totalGradient / Double((targetHeight - 9) * (width - 4))
    print(String(format: " mean vertical difference ref %.4f off %.4f on %.4f", gradient.x, gradient.y, gradient.z))
}

if CommandLine.arguments.count == 4 && CommandLine.arguments[1] == "--luma" {
    try compareLuma(referencePath: CommandLine.arguments[2], decodedPath: CommandLine.arguments[3])
    exit(0)
}
checkFilter()
checkCAS()
if CommandLine.arguments.count == 1 {
    print("Pass profiles/apple-vision-pro.profile.json for the rate-map estimates.")
    exit(0)
}
guard CommandLine.arguments.count == 2 else {
    fatalError("Pass the path to the PC's profiles/apple-vision-pro.profile.json")
}
let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let map = try JSONDecoder().decode(Profile.self, from: data).ratemap
let trade = [0.9215, 0.5775, 0.9, 0.77]
let quality = [1.22, 0.81, 0.9, 0.77]
let performance = [0.97, 0.71, 0.69, 0.63]
let cases = [(trade, Pair(1920,2368)), (trade, Pair(3424,3200)), (trade, Pair(3136,3488)),
             (quality, Pair(2624,2368)), (quality, Pair(3648,3200)),
             (performance, Pair(2176,1856)), (performance, Pair(3648,3008))]
print("Modeled Y + UV bilinear fetches per output sample, baseline -> adaptive -> adaptive with CAS")
for (box, eye) in cases {
    let pair = estimate(map, box, eye)
    let reduced = estimate(map, box, eye, chroma: true)
    precondition(reduced.y <= pair.y && reduced.z <= pair.z)
    print(String(format: "Unkeyed 4:2:0 CAS off / on %.3f / %.3f", reduced.y, reduced.z))
    print(String(format: "%.0fx%.0f  %.3f -> %.3f -> %.3f", eye.x, eye.y, pair.x, pair.y, pair.z))
}
print("Reconstruction only, CAS off")
for (name, eye) in [("Balanced", Pair(1920, 2368)), ("Sharp", Pair(3424, 3200))] {
    let sx = eye.x / ((trade[0] + trade[1]) * map.density(0, 0))
    let sy = eye.y / ((trade[2] + trade[3]) * map.density(1, 0))
    let dx = Pair(sx, 0), dy = Pair(0, sy)
    let a = baseline(dx, dy), b = strength(dx, dy)
    let before = fetches(a) + 5, after = fetches(b) + fetches(strength(dx / 2, dy / 2))
    precondition(strength(dx / 2, dy / 2, chroma: true) == strength(dx / 2, dy / 2))
    print(String(format: "Trade-off \(name) center footprint %.4f x %.4f. Cubic weights %.3f x %.3f -> %.3f x %.3f",
                 sx, sy, a.x, a.y, b.x, b.y))
    print("Center Y + UV fetches \(before) -> \(after)")
    for angle in 0...90 {
        let r = Double(angle) * Double.pi / 180
        let rotated = strength(Pair(sx*cos(r), sy*sin(r)), Pair(-sx*sin(r), sy*cos(r)))
        precondition(abs(rotated.x - b.x) < 1e-12 && abs(rotated.y - b.y) < 1e-12)
    }
    let amount = limiter(dx, dy)
    for diagonal in [false, true] {
        let edge = diagonal ? "45-degree" : "Horizontal"
        print(String(format: "\(edge) step overshoot, baseline / raw candidate / final %.2f%% / %.2f%% / %.2f%%",
                     100 * overshoot(a, amount: 0, diagonal: diagonal),
                     100 * overshoot(b, amount: 0, diagonal: diagonal),
                     100 * overshoot(b, amount: amount, diagonal: diagonal)))
    }
    for cycles in [0.125, 0.25, 0.375] {
        let old = error(a, cycles: cycles, amount: 0), new = error(b, cycles: cycles, amount: amount)
        print(String(format: "Horizontal bars %.3f cycles/texel, RMS error %.5f -> %.5f (%+.1f%%)",
                     cycles, old, new, 100*(new/old-1)))
    }
}
