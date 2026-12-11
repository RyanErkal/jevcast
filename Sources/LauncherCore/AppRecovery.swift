import Darwin
import Foundation

/// Only an actual fault can relaunch the app. In particular, signal 9 could be Force Quit.
public struct AppRecovery: Codable, Sendable {
    public struct Exit: Codable, Sendable {
        public let date: Date
        public let signal: Int32
        public let code: Int32
        public let requestedRestart: Bool
    }

    public private(set) var exits: [Exit] = []
    public init() {}

    /// The low bits of NOTE_EXITSTATUS are a wait(2) status, including a possible core flag.
    @discardableResult
    public mutating func record(status: Int32, at now: Date, enabled: Bool) -> Bool {
        let signal = status & 0x7f
        let code = (status >> 8) & 0xff
        guard signal != 0 || code != 0 else { return false }
        let crashed = [SIGABRT, SIGBUS, SIGFPE, SIGILL, SIGSEGV, SIGTRAP, SIGSYS].contains(signal)
        let recent = exits.filter { $0.requestedRestart && now.timeIntervalSince($0.date) < 600 }
        let restart = enabled && crashed && recent.count < 2
        exits.append(Exit(date: now, signal: signal, code: code, requestedRestart: restart))
        exits = Array(exits.suffix(32))
        return restart
    }

    private static func prepare(_ directory: URL) throws {
        try SecureFile.ensureParents(of: directory)
        try SecureFile.ensureDirectory(directory)
    }

    public static func timings(in directory: URL) throws -> Data? {
        try prepare(directory)
        return try SecureFile.read(directory.appendingPathComponent("timings.json"), maxBytes: 128 * 1024)
    }

    public static func saveTimings(_ data: Data, in directory: URL) throws {
        try SecureFile.write(data, to: directory.appendingPathComponent("timings.json"))
    }

    public static func load(from directory: URL) throws -> Self {
        try prepare(directory)
        let file = directory.appendingPathComponent("exits.json")
        guard let data = try SecureFile.read(file, maxBytes: 64 * 1024) else { return Self() }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    public func save(to directory: URL) throws {
        try SecureFile.write(JSONEncoder().encode(self), to: directory.appendingPathComponent("exits.json"))
    }
}
