import Darwin
import Foundation

/// Capacity and space available to this user on the volume holding the home folder.
public struct VolumeStats: Sendable, Equatable, Codable {
    public let volume: String
    public let totalBytes: UInt64
    public let availableBytes: UInt64
    public let usedBytes: UInt64

    /// Like df: allocated blocks divided by allocated plus user-available blocks.
    public var usedPercent: Double { 100 * Double(usedBytes) / (Double(usedBytes) + Double(availableBytes)) }

    public init?(volume: String, totalBytes: UInt64, availableBytes: UInt64, usedBytes: UInt64? = nil) {
        guard totalBytes > 0, availableBytes <= totalBytes else { return nil }
        let used = usedBytes ?? (totalBytes - availableBytes)
        guard used <= totalBytes, used > 0 || availableBytes > 0 else { return nil }
        self.volume = volume
        self.totalBytes = totalBytes
        self.availableBytes = availableBytes
        self.usedBytes = used
    }

    private enum CodingKeys: String, CodingKey { case volume, totalBytes, availableBytes, usedBytes, usedPercent }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(volume, forKey: .volume)
        try c.encode(totalBytes, forKey: .totalBytes)
        try c.encode(availableBytes, forKey: .availableBytes)
        try c.encode(usedBytes, forKey: .usedBytes)
        try c.encode(usedPercent, forKey: .usedPercent)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let value = VolumeStats(volume: try c.decode(String.self, forKey: .volume),
                                      totalBytes: try c.decode(UInt64.self, forKey: .totalBytes),
                                      availableBytes: try c.decode(UInt64.self, forKey: .availableBytes),
                                      usedBytes: try c.decode(UInt64.self, forKey: .usedBytes)) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "invalid volume capacity"))
        }
        self = value
    }
}

/// statfs follows the home path to its mount, including macOS's Data-volume firmlink.
public func collectHomeVolumeStats(home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> Metric<VolumeStats> {
    var fs = statfs()
    guard statfs(home, &fs) == 0 else {
        let code = errno
        return .unavailable(MetricError(api: "statfs(home)", kind: .errno, code: code, message: errnoDescription(code)))
    }
    guard fs.f_bfree <= fs.f_blocks else {
        return .unavailable(MetricError(api: "statfs(home)", kind: .overflow, code: nil, message: "free blocks exceed total"))
    }
    let (used, usedOverflow) = (fs.f_blocks - fs.f_bfree).multipliedReportingOverflow(by: UInt64(fs.f_bsize))
    let (total, totalOverflow) = fs.f_blocks.multipliedReportingOverflow(by: UInt64(fs.f_bsize))
    let (available, availableOverflow) = fs.f_bavail.multipliedReportingOverflow(by: UInt64(fs.f_bsize))
    let volume = withUnsafeBytes(of: fs.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    guard !totalOverflow, !availableOverflow, !usedOverflow,
          let stats = VolumeStats(volume: volume, totalBytes: total, availableBytes: available, usedBytes: used) else {
        return .unavailable(MetricError(api: "statfs(home)", kind: .overflow, code: nil, message: "invalid or overflowing volume capacity"))
    }
    return .available(stats)
}
