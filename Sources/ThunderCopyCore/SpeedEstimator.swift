import Foundation

/// Speed over the last few seconds, smoothed so the number on screen doesn't flicker.
public struct SpeedEstimator: Sendable {
    private struct Sample: Sendable {
        let time: TimeInterval
        let bytes: UInt64
    }

    private var samples: [Sample] = []
    private let window: TimeInterval

    public init(window: TimeInterval = 4) {
        self.window = window
    }

    public mutating func record(bytesDone: UInt64, at time: TimeInterval = uptime()) {
        // Bytes going backwards means a new attempt; start the estimate over.
        if let last = samples.last, bytesDone < last.bytes { samples.removeAll() }
        samples.append(Sample(time: time, bytes: bytesDone))
        let cutoff = time - window
        while samples.count > 2, samples[1].time < cutoff { samples.removeFirst() }
    }

    public mutating func reset() { samples.removeAll() }

    /// nil until a quarter second of data has gone by, so the first reading isn't a spike.
    public var bytesPerSecond: Double? {
        guard samples.count >= 2, let first = samples.first, let last = samples.last else { return nil }
        let elapsed = last.time - first.time
        guard elapsed >= 0.25 else { return nil }
        return max(0, Double(last.bytes) - Double(first.bytes)) / elapsed
    }

    public func remaining(bytesDone: UInt64, total: UInt64) -> TimeInterval? {
        guard let speed = bytesPerSecond, speed > 0, total > bytesDone else { return nil }
        return Double(total - bytesDone) / speed
    }
}
