import Foundation

/// Mach timebase: nanoseconds = ticks * numer / denom.
public struct Timebase: Sendable, Equatable {
    public let numer: UInt32
    public let denom: UInt32

    public init(numer: UInt32, denom: UInt32) {
        precondition(numer > 0 && denom > 0, "timebase terms must be positive")
        self.numer = numer
        self.denom = denom
    }

    /// Exact 128-bit conversion, truncating toward zero. Nil when the result exceeds UInt64.
    public func nanoseconds(_ ticks: UInt64) -> UInt64? {
        let product = ticks.multipliedFullWidth(by: UInt64(numer))
        let divisor = UInt64(denom)
        guard product.high < divisor else { return nil }
        return divisor.dividingFullWidth(product).quotient
    }
}

/// A process is the same process across samples only when all of these match.
public struct ProcessIdentity: Sendable, Hashable {
    public let pid: Int32
    public let startSeconds: UInt64
    public let startMicroseconds: UInt64
    public let startAbsoluteTicks: UInt64

    public init(pid: Int32, startSeconds: UInt64, startMicroseconds: UInt64, startAbsoluteTicks: UInt64) {
        self.pid = pid
        self.startSeconds = startSeconds
        self.startMicroseconds = startMicroseconds
        self.startAbsoluteTicks = startAbsoluteTicks
    }
}

public struct ProcessSample: Sendable, Equatable {
    public let identity: ProcessIdentity
    public let ppid: Int32
    public let uid: UInt32
    public let name: String
    public let userTimeTicks: UInt64
    public let systemTimeTicks: UInt64
    public let footprintBytes: UInt64
    public let residentBytes: UInt64
    public let diskWrittenBytes: UInt64
    public let logicalWriteBytes: UInt64
    public let sampleAbsoluteTicks: UInt64

    public init(identity: ProcessIdentity, ppid: Int32, uid: UInt32, name: String,
                userTimeTicks: UInt64, systemTimeTicks: UInt64,
                footprintBytes: UInt64, residentBytes: UInt64,
                diskWrittenBytes: UInt64, logicalWriteBytes: UInt64,
                sampleAbsoluteTicks: UInt64) {
        self.identity = identity
        self.ppid = ppid
        self.uid = uid
        self.name = name
        self.userTimeTicks = userTimeTicks
        self.systemTimeTicks = systemTimeTicks
        self.footprintBytes = footprintBytes
        self.residentBytes = residentBytes
        self.diskWrittenBytes = diskWrittenBytes
        self.logicalWriteBytes = logicalWriteBytes
        self.sampleAbsoluteTicks = sampleAbsoluteTicks
    }
}

/// Why a system metric could not be read.
public struct MetricError: Sendable, Equatable, Encodable {
    public enum Kind: String, Sendable, Encodable {
        case kernReturn = "kern_return"
        case errno
        case noHostPort = "no_host_port"
        case overflow
    }
    public let api: String
    public let kind: Kind
    @ExplicitNull public var code: Int32?
    public let message: String

    public init(api: String, kind: Kind, code: Int32?, message: String) {
        self.api = api
        self.kind = kind
        self.code = code
        self.message = message
    }
}

/// A system reading that is either measured or explicitly unavailable.
public enum Metric<Value: Sendable & Equatable>: Sendable, Equatable {
    case available(Value)
    case unavailable(MetricError)

    public var value: Value? {
        if case .available(let value) = self { return value }
        return nil
    }
}

public struct CPUTicks: Sendable, Equatable, Encodable {
    public let user: UInt32
    public let system: UInt32
    public let idle: UInt32
    public let nice: UInt32

    public init(user: UInt32, system: UInt32, idle: UInt32, nice: UInt32) {
        self.user = user
        self.system = system
        self.idle = idle
        self.nice = nice
    }
}

public struct VMCounters: Sendable, Equatable, Encodable {
    public let swapinPages: UInt64
    public let swapoutPages: UInt64
    public let compressorPages: UInt64

    public init(swapinPages: UInt64, swapoutPages: UInt64, compressorPages: UInt64) {
        self.swapinPages = swapinPages
        self.swapoutPages = swapoutPages
        self.compressorPages = compressorPages
    }
}

public struct SystemSample: Sendable, Equatable {
    public let pageSizeBytes: Metric<UInt64>
    public let vm: Metric<VMCounters>
    public let cpuTicks: Metric<CPUTicks>
    public let swapUsedBytes: Metric<UInt64>
    public let rootAvailableBytes: Metric<UInt64>
    public let homeVolume: Metric<VolumeStats>

    public init(pageSizeBytes: Metric<UInt64>, vm: Metric<VMCounters>, cpuTicks: Metric<CPUTicks>,
                swapUsedBytes: Metric<UInt64>, rootAvailableBytes: Metric<UInt64>,
                homeVolume: Metric<VolumeStats> = .unavailable(MetricError(
                    api: "statfs(home)", kind: .errno, code: nil, message: "not sampled"))) {
        self.pageSizeBytes = pageSizeBytes
        self.vm = vm
        self.cpuTicks = cpuTicks
        self.swapUsedBytes = swapUsedBytes
        self.rootAvailableBytes = rootAvailableBytes
        self.homeVolume = homeVolume
    }
}

public struct ErrnoCount: Sendable, Equatable, Encodable {
    /// Nil when the errno was beyond the native table.
    @ExplicitNull public var errno: Int32?
    public let description: String
    public let count: UInt32
}

public struct StageErrors: Sendable, Equatable, Encodable {
    public let stage: String
    public let errnoCounts: [ErrnoCount]
    public let shortReads: UInt32
}

public struct Coverage: Sendable, Equatable, Encodable {
    public let enumerated: UInt32
    public let sampled: UInt32
    public let skippedOtherUser: UInt32
    public let inaccessible: UInt32
    public let vanished: UInt32
    public let identityRace: UInt32
    public let otherErrors: UInt32
    public let inventoryComplete: Bool
    @ExplicitNull public var inventoryIncompleteReason: String?
    public let pidCapacity: UInt32
    public let stageErrors: [StageErrors]

    public init(enumerated: UInt32, sampled: UInt32, skippedOtherUser: UInt32, inaccessible: UInt32,
                vanished: UInt32, identityRace: UInt32, otherErrors: UInt32,
                inventoryComplete: Bool, inventoryIncompleteReason: String?,
                pidCapacity: UInt32, stageErrors: [StageErrors]) {
        self.enumerated = enumerated
        self.sampled = sampled
        self.skippedOtherUser = skippedOtherUser
        self.inaccessible = inaccessible
        self.vanished = vanished
        self.identityRace = identityRace
        self.otherErrors = otherErrors
        self.inventoryComplete = inventoryComplete
        self.inventoryIncompleteReason = inventoryIncompleteReason
        self.pidCapacity = pidCapacity
        self.stageErrors = stageErrors
    }

    public static let empty = Coverage(enumerated: 0, sampled: 0, skippedOtherUser: 0, inaccessible: 0,
                                       vanished: 0, identityRace: 0, otherErrors: 0,
                                       inventoryComplete: true, inventoryIncompleteReason: nil,
                                       pidCapacity: 0, stageErrors: [])
}

/// One native collection, before any rate derivation.
public struct Snapshot: Sendable, Equatable {
    public let timestamp: Date
    public let timebase: Timebase
    public let boundaryAbsoluteTicks: UInt64
    public let boundaryContinuousTicks: UInt64
    public let collectionWallTicks: UInt64
    public let collectionThreadCPUNanoseconds: UInt64
    public let coverage: Coverage
    public let system: SystemSample
    public let processes: [ProcessSample]

    public init(timestamp: Date, timebase: Timebase, boundaryAbsoluteTicks: UInt64,
                boundaryContinuousTicks: UInt64, collectionWallTicks: UInt64,
                collectionThreadCPUNanoseconds: UInt64, coverage: Coverage,
                system: SystemSample, processes: [ProcessSample]) {
        self.timestamp = timestamp
        self.timebase = timebase
        self.boundaryAbsoluteTicks = boundaryAbsoluteTicks
        self.boundaryContinuousTicks = boundaryContinuousTicks
        self.collectionWallTicks = collectionWallTicks
        self.collectionThreadCPUNanoseconds = collectionThreadCPUNanoseconds
        self.coverage = coverage
        self.system = system
        self.processes = processes
    }
}

/// Encodes nil as an explicit JSON null, so a missing value is never an absent key.
@propertyWrapper
public struct ExplicitNull<Value: Encodable & Sendable & Equatable>: Encodable, Sendable, Equatable {
    public var wrappedValue: Value?

    public init(wrappedValue: Value?) {
        self.wrappedValue = wrappedValue
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        if let value = wrappedValue {
            try container.encode(value)
        } else {
            try container.encodeNil()
        }
    }
}

extension ExplicitNull: Decodable where Value: Decodable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        wrappedValue = container.decodeNil() ? nil : try container.decode(Value.self)
    }
}

extension KeyedDecodingContainer {
    /// A missing key decodes as nil, matching how the wrapper encodes nil.
    public func decode<Value: Decodable>(_ type: ExplicitNull<Value>.Type, forKey key: Key) throws -> ExplicitNull<Value> {
        try decodeIfPresent(type, forKey: key) ?? ExplicitNull(wrappedValue: nil)
    }
}
