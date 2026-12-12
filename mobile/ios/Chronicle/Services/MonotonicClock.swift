import Darwin
import Foundation

/// Converts Apple Mach host ticks (`mach_absolute_time` / `AVAudioTime.hostTime`) to microseconds.
enum MonotonicClock {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    static func nowMicros() -> UInt64 {
        hostTimeToMicros(mach_absolute_time())
    }

    static func hostTimeToMicros(_ hostTime: UInt64) -> UInt64 {
        let numer = MachUInt128(timebase.numer)
        let denom = MachUInt128(max(1, timebase.denom))
        let nanos = (MachUInt128(hostTime) * numer) / denom
        return nanos.lo / 1_000
    }

    static func unixMillisNow() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1_000.0)
    }
}

/// Minimal 128-bit unsigned arithmetic helper for overflow-free Mach timebase conversion on iOS 17+.
private struct MachUInt128 {
    let hi: UInt64
    let lo: UInt64

    init(_ value: UInt64) {
        self.hi = 0
        self.lo = value
    }

    init(_ value: UInt32) {
        self.hi = 0
        self.lo = UInt64(value)
    }

    init(hi: UInt64, lo: UInt64) {
        self.hi = hi
        self.lo = lo
    }

    static func * (lhs: MachUInt128, rhs: MachUInt128) -> MachUInt128 {
        let (high, low) = lhs.lo.multipliedFullWidth(by: rhs.lo)
        return MachUInt128(hi: high &+ lhs.hi &* rhs.lo &+ lhs.lo &* rhs.hi, lo: low)
    }

    static func / (lhs: MachUInt128, rhs: MachUInt128) -> MachUInt128 {
        precondition(rhs.hi == 0 && rhs.lo > 0)
        let divisor = rhs.lo
        let (qHi, rHi) = lhs.hi.quotientAndRemainder(dividingBy: divisor)
        let (qLo, _) = divisor.dividingFullWidth((high: rHi, low: lhs.lo))
        return MachUInt128(hi: qHi, lo: qLo)
    }
}
