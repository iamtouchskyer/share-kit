import Foundation

/// Incremental server-sent events parser, generic over the app's event type.
///
/// Consumes raw body chunks so fragmentation is handled at byte level: a UTF-8
/// sequence split across chunks can never produce a partial character, because
/// the newline terminators that delimit lines cannot occur inside a multi-byte
/// sequence. Comments (server heartbeats) and CRLF framing are ignored.
///
/// The parser owns the framing mechanics; the app owns the semantics. The
/// `decodeFrame` closure turns one SSE payload into zero or more events, and
/// `isDone` tells the parser which event means the stream finished - apps
/// signal done differently, so the parser must not guess.
public struct SSEParser<Event: Sendable>: Sendable {
    public let maxBufferBytes: Int
    public private(set) var sawDone = false

    private let decodeFrame: @Sendable (String) throws -> [Event]
    private let isDone: @Sendable (Event) -> Bool

    private var buffer: [UInt8] = []
    private var scannedOffset = 0
    private var dataLines: [String] = []
    private var pendingDataBytes = 0

    public init(
        maxBufferBytes: Int = 2 * 1024 * 1024,
        decodeFrame: @escaping @Sendable (String) throws -> [Event],
        isDone: @escaping @Sendable (Event) -> Bool = { _ in false }
    ) {
        self.maxBufferBytes = maxBufferBytes
        self.decodeFrame = decodeFrame
        self.isDone = isDone
    }

    /// Feeds one body chunk and returns every event it completed.
    public mutating func feed(_ chunk: Data) throws -> [Event] {
        buffer.append(contentsOf: chunk)
        var events: [Event] = []
        while let line = nextLine() {
            try process(line: line, into: &events)
        }
        compactIfNeeded()
        guard buffer.count - scannedOffset <= maxBufferBytes,
              pendingDataBytes <= maxBufferBytes else {
            throw ClientFailure.invalidInput("SSE frame exceeded buffer limit")
        }
        return events
    }

    /// Flushes any event terminated by EOF.
    public mutating func finish() throws -> [Event] {
        var events: [Event] = []
        if !dataLines.isEmpty {
            try dispatch(into: &events)
        }
        buffer.removeAll(keepingCapacity: false)
        scannedOffset = 0
        dataLines.removeAll(keepingCapacity: false)
        pendingDataBytes = 0
        return events
    }

    private mutating func nextLine() -> String? {
        let startIndex = buffer.index(buffer.startIndex, offsetBy: scannedOffset)
        var index = startIndex
        while index < buffer.endIndex {
            let byte = buffer[index]
            if byte == 0x0D {
                // A CR sitting at the very end of the buffered bytes may be
                // the first half of a CRLF pair whose LF is still in flight.
                // Treating it as a terminator here would end the current line
                // early and dispatch a partial event, so wait for more bytes.
                guard buffer.index(after: index) < buffer.endIndex else { return nil }
                let line = String(decoding: buffer[startIndex..<index], as: UTF8.self)
                let consumesTwo = buffer[buffer.index(after: index)] == 0x0A
                scannedOffset = buffer.distance(
                    from: buffer.startIndex,
                    to: consumesTwo ? buffer.index(index, offsetBy: 2) : buffer.index(after: index)
                )
                return line
            }
            if byte == 0x0A {
                let line = String(decoding: buffer[startIndex..<index], as: UTF8.self)
                scannedOffset = buffer.distance(
                    from: buffer.startIndex, to: buffer.index(after: index)
                )
                return line
            }
            index = buffer.index(after: index)
        }
        return nil
    }

    private mutating func process(line: String, into events: inout [Event]) throws {
        if line.isEmpty {
            try dispatch(into: &events)
            return
        }
        if line.hasPrefix(":") { return }
        guard let colon = line.firstIndex(of: ":") else { return }
        let field = line[..<colon]
        var value = line[line.index(after: colon)...]
        if value.hasPrefix(" ") { value.removeFirst() }
        if field == "data" {
            pendingDataBytes += value.utf8.count
            guard pendingDataBytes <= maxBufferBytes else {
                throw ClientFailure.invalidInput("SSE frame exceeded buffer limit")
            }
            dataLines.append(String(value))
        }
    }

    private mutating func dispatch(into events: inout [Event]) throws {
        defer {
            dataLines.removeAll(keepingCapacity: false)
            pendingDataBytes = 0
        }
        guard !dataLines.isEmpty else { return }
        let payload = dataLines.joined(separator: "\n")
        // The closure owns the failure policy: it returns an empty array to
        // skip a frame it considers noise, or throws to fail the stream. The
        // parser never decides for it.
        for event in try decodeFrame(payload) {
            if isDone(event) { sawDone = true }
            events.append(event)
        }
    }

    private mutating func compactIfNeeded() {
        guard scannedOffset > 64 * 1024 else { return }
        buffer.removeFirst(scannedOffset)
        scannedOffset = 0
    }
}
