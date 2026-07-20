import Foundation

struct InputReplayLedger: Sendable {
    static let productionMaximumBytes = 8 * 1024 * 1024
    static let productionMaximumCommands = 8_192

    enum Command: Equatable, Sendable {
        case audio(TranslationInput)
        case endStream

        var byteCount: Int {
            if case let .audio(input) = self { return input.pcm.count }
            return 0
        }
    }

    struct Reservation: Equatable, Sendable {
        let sequence: UInt64
    }

    struct SequencedCommand: Equatable, Sendable {
        let sequence: UInt64
        let command: Command
    }

    private enum State: Equatable, Sendable {
        case pending
        case succeeded
        case failed
    }

    private struct Entry: Sendable {
        let command: Command
        var state: State
    }

    private let maximumBytes: Int
    private let maximumCommands: Int
    private var nextSequence: UInt64 = 0
    private var entries: [UInt64: Entry] = [:]
    private var retainedBytes = 0
    private(set) var checkpoint: UInt64 = 0

    init(
        maximumBytes: Int = Self.productionMaximumBytes,
        maximumCommands: Int = Self.productionMaximumCommands
    ) {
        self.maximumBytes = maximumBytes
        self.maximumCommands = maximumCommands
    }

    mutating func reserve(_ command: Command) -> Reservation? {
        guard canReserve(command) else { return nil }

        nextSequence &+= 1
        entries[nextSequence] = Entry(command: command, state: .pending)
        retainedBytes += command.byteCount
        return Reservation(sequence: nextSequence)
    }

    func canReserve(_ command: Command) -> Bool {
        entries.count < maximumCommands
            && retainedBytes + command.byteCount <= maximumBytes
    }

    @discardableResult
    mutating func finish(_ reservation: Reservation, succeeded: Bool) -> Bool {
        guard var entry = entries[reservation.sequence], case .pending = entry.state else {
            return false
        }

        let retainedCommandCount = entries.count
        entry.state = succeeded ? .succeeded : .failed
        entries[reservation.sequence] = entry
        while let entry = entries[checkpoint &+ 1], entry.state != .pending {
            checkpoint &+= 1
        }
        for key in entries.keys.filter({ $0 <= checkpoint }) {
            guard let entry = entries[key], case .failed = entry.state else { continue }
            retainedBytes -= entry.command.byteCount
            entries.removeValue(forKey: key)
        }
        return entries.count < retainedCommandCount
    }

    func successfulCommands(after sequence: UInt64) -> [SequencedCommand] {
        entries.compactMap { key, entry in
            guard key > sequence, case .succeeded = entry.state else { return nil }
            return SequencedCommand(sequence: key, command: entry.command)
        }
        .sorted { $0.sequence < $1.sequence }
    }

    @discardableResult
    mutating func prune(through sequence: UInt64) -> Bool {
        let retainedCommandCount = entries.count
        for key in entries.keys.filter({ $0 <= sequence }) {
            guard let entry = entries[key], entry.state != .pending else { continue }
            retainedBytes -= entry.command.byteCount
            entries.removeValue(forKey: key)
        }
        return entries.count < retainedCommandCount
    }

    mutating func removeAll() {
        entries.removeAll(keepingCapacity: false)
        retainedBytes = 0
        checkpoint = nextSequence
    }
}
