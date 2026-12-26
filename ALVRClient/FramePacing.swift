import Foundation

/// One instance per stream. Render-thread reads and Metal completions share only
/// this lock. All timestamps are monotonic seconds. No per-frame logging.
final class FramePacing {
    static let maximumWait = 0.008
    private let lock = NSLock()
    private var reserve = 0.002
    private var lastPresentation = 0.0
    private var qualityStep = 0
    private var frames = 0
    private var expensiveMisses = 0
    private var cleanWindows = 0
    private var window: Window?

    init(telemetry: Bool) {
        window = telemetry ? Window() : nil
    }

    /// Keep the measured 8 ms ceiling. The deadline can already be past when
    /// the thread wakes late. A zero budget still attempts one immediate pick.
    func budget(until deadline: Double, now: Double) -> Double {
        guard deadline.isFinite, deadline > 0 else { return Self.maximumWait }
        lock.lock()
        defer { lock.unlock() }
        return min(Self.maximumWait, max(0, deadline - now - reserve))
    }

    func record(picked: Double, start: Double, end: Double, deadline: Double, presentation: Double) {
        guard picked.isFinite, picked > 0, start >= picked, end.isFinite, end > start,
              deadline.isFinite, deadline > 0, presentation.isFinite, presentation >= deadline else { return }
        let gpu = end - start
        lock.lock()
        defer { lock.unlock() }
        window?.sample(gpu: gpu, missed: end > deadline, late: end > presentation)

        // Includes CPU encoding and GPU queue time. Follow pressure quickly and
        // relax slowly. Bound the influence of an isolated stall or interruption.
        let cost = min(0.008, max(0.001, end - picked + 0.0004))
        reserve += (cost - reserve) * (cost > reserve ? 0.25 : 0.025)

        let period = presentation - lastPresentation
        lastPresentation = presentation
        guard period >= 0.006, period <= 0.016 else { return }
        frames += 1
        // A late packet or a slow CPU alone must not lower image quality.
        if end > deadline && gpu >= 0.5 * period { expensiveMisses += 1 }
        guard frames >= 120 else { return }
        if expensiveMisses >= 6 {
            qualityStep = min(3, qualityStep + 1)
            cleanWindows = 0
        } else if expensiveMisses == 0 {
            cleanWindows += 1
            if cleanWindows == 4 {
                qualityStep = max(0, qualityStep - 1)
                cleanWindows = 0
            }
        } else {
            cleanWindows = 0
        }
        frames = 0
        expensiveMisses = 0
    }

    var requestedQuality: Float {
        lock.lock()
        defer { lock.unlock() }
        return 1 - Float(qualityStep) * 0.05
    }

    // Only the render thread changes the pick counters. Keep them off the
    // frame queue lock and skip this method entirely when telemetry is off.
    private var picks = 0, full = 0, drained = 0, reused = 0
    private var totalWait = 0.0
    func picked(wait: Double, wasFull: Bool, caughtUp: Bool) {
        picks += 1
        totalWait += wait
        if wasFull { full += 1 }
        if caughtUp { drained += 1 }
    }

    func reusedTexture() { reused += 1 }

    /// Appended to the existing va_ticks object. Integer microseconds avoid
    /// locale-dependent numbers. q is the requested percentage, 0 if unavailable.
    func takeTelemetry(quality: Float?) -> String {
        lock.lock()
        guard let sample = window else { lock.unlock(); return "" }
        window = Window()
        lock.unlock()
        let wait = Int(1_000_000 * totalWait / Double(max(1, picks)))
        let q = Int(((quality ?? 0) * 100).rounded())
        let fields = #","perf":{"wait_us":\#(wait),"gpu95_us":\#(sample.p95),"samples":\#(sample.count),"miss":\#(sample.missed),"late":\#(sample.late),"full":\#(full),"catchup":\#(drained),"reuse":\#(reused),"q":\#(q)}"#
        picks = 0
        full = 0
        drained = 0
        reused = 0
        totalWait = 0
        return fields
    }

    private struct Window {
        var count = 0, missed = 0, late = 0
        // Upper bounds in 0.1 ms steps, last bucket includes all longer stalls.
        var buckets = [Int](repeating: 0, count: 201)
        mutating func sample(gpu: Double, missed: Bool, late: Bool) {
            count += 1
            if missed { self.missed += 1 }
            if late { self.late += 1 }
            buckets[Int(ceil(min(200, gpu * 10_000)))] += 1
        }
        var p95: Int {
            var remaining = (count * 95 + 99) / 100
            for (i, n) in buckets.enumerated() {
                remaining -= n
                if remaining <= 0 { return i * 100 }
            }
            return 0
        }
    }
}

/// Accessed only under frameQueueLock. Give the host phase lock time to
/// correct jitter. Drop one old picture only for a persistently full queue.
struct QueueCatchUp {
    private var consecutive = 0
    private var nextAllowed = 0.0

    mutating func shouldDrop(_ queue: [QueuedFrame], now: Double) -> Bool {
        guard queue.count == 2, now >= nextAllowed else {
            consecutive = 0
            return false
        }
        consecutive = min(30, consecutive + 1)
        guard consecutive == 30, queue[1].pictureKind == .real,
              queue[0].pictureKind != .unknown else { return false }
        consecutive = 0
        nextAllowed = now + 1
        return true
    }
}
