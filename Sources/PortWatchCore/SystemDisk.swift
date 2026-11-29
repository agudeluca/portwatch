import Foundation

public struct DiskUsage: Equatable {
    public let total: UInt64
    public let available: UInt64

    public init(total: UInt64, available: UInt64) {
        self.total = total
        self.available = available
    }

    /// Share of the disk still free; 0 for a zero-size volume, so callers never divide by zero.
    public var freeFraction: Double {
        total == 0 ? 0 : Double(available) / Double(total)
    }

    /// Below 10 % free macOS starts purging caches and builds start failing.
    public var isLow: Bool { freeFraction < 0.1 }
}

public enum SystemDisk {
    /// The startup volume, measured the way Finder measures it: "available" counts purgeable
    /// space (caches, local snapshots) that macOS frees on demand, so the number matches Finder.
    public static func usage(of path: String = "/") -> DiskUsage? {
        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]
        guard let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: keys),
              let total = values.volumeTotalCapacity,
              let available = values.volumeAvailableCapacityForImportantUsage
        else { return nil }
        return DiskUsage(total: UInt64(total), available: UInt64(max(0, available)))
    }
}
