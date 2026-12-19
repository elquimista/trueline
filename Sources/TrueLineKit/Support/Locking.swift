import Foundation
import os

/// A heap-allocated os_unfair_lock, safe to use from real-time audio threads for short critical sections.
final class UnfairLock: @unchecked Sendable {
    private let pointer: UnsafeMutablePointer<os_unfair_lock>

    init() {
        pointer = .allocate(capacity: 1)
        pointer.initialize(to: os_unfair_lock())
    }

    deinit {
        pointer.deinitialize(count: 1)
        pointer.deallocate()
    }

    @inline(__always)
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        os_unfair_lock_lock(pointer)
        defer { os_unfair_lock_unlock(pointer) }
        return try body()
    }
}

/// A fixed-capacity ring of Float samples. Writers never block; readers can optionally wait for a
/// "prime" level before playing so the jitter buffer has a cushion.
final class FloatRing: @unchecked Sendable {
    private let lock = UnfairLock()
    private let storage: UnsafeMutablePointer<Float>
    private let capacity: Int
    private var readIndex = 0
    private var available = 0
    private var primed = false

    /// Samples required before a primed read starts producing audio. 0 disables priming.
    var primeThreshold: Int {
        get { lock.withLock { _primeThreshold } }
        set { lock.withLock { _primeThreshold = newValue } }
    }
    private var _primeThreshold = 0

    private(set) var underruns = 0

    init(capacity: Int) {
        self.capacity = capacity
        storage = .allocate(capacity: capacity)
        storage.initialize(repeating: 0, count: capacity)
    }

    deinit { storage.deallocate() }

    var count: Int { lock.withLock { available } }

    func clear() {
        lock.withLock {
            readIndex = 0
            available = 0
            primed = false
        }
    }

    /// Appends samples; when full, the oldest samples are dropped.
    func write(_ source: UnsafePointer<Float>, count n: Int) {
        guard n > 0 else { return }
        lock.withLock {
            var n = n
            var src = source
            if n > capacity { src += n - capacity; n = capacity }
            let overflow = available + n - capacity
            if overflow > 0 {
                readIndex = (readIndex + overflow) % capacity
                available -= overflow
            }
            var writeIndex = (readIndex + available) % capacity
            var remaining = n
            while remaining > 0 {
                let chunk = min(remaining, capacity - writeIndex)
                (storage + writeIndex).update(from: src, count: chunk)
                src += chunk
                remaining -= chunk
                writeIndex = (writeIndex + chunk) % capacity
            }
            available += n
        }
    }

    func write(_ samples: [Float]) {
        samples.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress { write(base, count: buf.count) }
        }
    }

    /// Appends every `stride`-th sample (first channel of interleaved audio).
    func writeStrided(_ source: UnsafePointer<Float>, frames: Int, stride: Int) {
        guard frames > 0 else { return }
        var tmp = [Float](repeating: 0, count: frames)
        for i in 0..<frames { tmp[i] = source[i * stride] }
        write(tmp)
    }

    /// Reads up to `n` samples into `dest`, returning the number read.
    @discardableResult
    func read(into dest: UnsafeMutablePointer<Float>, count n: Int) -> Int {
        lock.withLock {
            let toRead = min(n, available)
            copyOut(into: dest, count: toRead, add: false)
            return toRead
        }
    }

    func readAll() -> [Float] {
        lock.withLock {
            guard available > 0 else { return [] }
            var out = [Float](repeating: 0, count: available)
            let n = available
            out.withUnsafeMutableBufferPointer { copyOut(into: $0.baseAddress!, count: n, add: false) }
            return out
        }
    }

    /// Mixes (adds) up to `n` samples into `dest`, honouring the prime threshold. Real-time safe.
    func mix(into dest: UnsafeMutablePointer<Float>, count n: Int) {
        lock.withLock {
            if _primeThreshold > 0 && !primed {
                guard available >= _primeThreshold else { return }
                primed = true
            }
            let toRead = min(n, available)
            copyOut(into: dest, count: toRead, add: true)
            if toRead < n && primed {
                primed = false
                underruns += 1
            }
        }
    }

    /// Drops the oldest `n` samples.
    func discard(_ n: Int) {
        lock.withLock {
            let d = min(n, available)
            readIndex = (readIndex + d) % capacity
            available -= d
        }
    }

    // Caller holds the lock.
    private func copyOut(into dest: UnsafeMutablePointer<Float>, count n: Int, add: Bool) {
        var remaining = n
        var out = dest
        while remaining > 0 {
            let chunk = min(remaining, capacity - readIndex)
            let src = storage + readIndex
            if add {
                for i in 0..<chunk { out[i] += src[i] }
            } else {
                out.update(from: src, count: chunk)
            }
            out += chunk
            remaining -= chunk
            readIndex = (readIndex + chunk) % capacity
        }
        available -= n
    }
}
