import Foundation

/// Tolerant decoding helpers for these APIs. Several columns (choice lists,
/// image paths) are stored as JSON strings in Postgres and arrive either as
/// real JSON arrays or as their stringified form depending on the endpoint;
/// the wire models accept both instead of guessing.
public enum Wire {
    /// Decodes a keyed value that may be [String], a JSON-encoded string, or
    /// absent. Missing keys yield nil; a present-but-unreadable value also
    /// degrades to nil instead of failing the whole row.
    public static func stringListIfPresent<K: CodingKey>(
        _ container: KeyedDecodingContainer<K>, forKey key: K
    ) throws -> [String]? {
        guard container.contains(key) else { return nil }
        if let list = try? container.decode([String].self, forKey: key) { return list }
        if let single = try? container.decode(String.self, forKey: key) {
            if single.isEmpty { return [] }
            if let data = single.data(using: .utf8),
               let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String] {
                return parsed
            }
            return [single]
        }
        return nil
    }

    /// Decodes a value that may be [String] or a JSON-encoded string.
    public static func stringList(from decoder: Decoder) throws -> [String] {
        let container = try decoder.singleValueContainer()
        if let list = try? container.decode([String].self) { return list }
        if let single = try? container.decode(String.self) {
            if single.isEmpty { return [] }
            if let data = single.data(using: .utf8),
               let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String] {
                return parsed
            }
            return [single]
        }
        if container.decodeNil() { return [] }
        throw DecodingError.typeMismatch(
            [String].self,
            .init(codingPath: decoder.codingPath, debugDescription: "Expected string list")
        )
    }

    /// Decodes an identifier that may arrive as a number (legacy rows) or a
    /// UUID string (current schema). The string form is kept so the value
    /// round-trips to the server unchanged.
    public static func identifier<K: CodingKey>(
        _ container: KeyedDecodingContainer<K>, forKey key: K
    ) throws -> String {
        if let value = try? container.decode(Int.self, forKey: key) { return String(value) }
        if let value = try? container.decode(String.self, forKey: key) { return value }
        throw DecodingError.typeMismatch(
            String.self,
            .init(codingPath: container.codingPath + [key], debugDescription: "Expected an id (number or string)")
        )
    }

    /// Like identifier() but tolerates absence and null.
    public static func optionalIdentifier<K: CodingKey>(
        _ container: KeyedDecodingContainer<K>, forKey key: K
    ) throws -> String? {
        guard container.contains(key) else { return nil }
        if try container.decodeNil(forKey: key) { return nil }
        return try identifier(container, forKey: key)
    }

    /// Decodes integers that may arrive as strings ("1200") or numbers.
    public static func flexibleInt(from decoder: Decoder) throws -> Int? {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Int.self) { return value }
        if let text = try? container.decode(String.self) {
            return Int(text.trimmingCharacters(in: .whitespaces))
        }
        if container.decodeNil() { return nil }
        return nil
    }
}

/// JSONDecoder shared by every service: tolerant dates, no key strategy games.
/// Immutable after init so every request reuses one instance instead of
/// allocating a new JSONDecoder per decode call.
public extension JSONDecoder {
    static let wire: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try? container.decode(String.self)
            if let raw {
                if let date = WireDate.isoFractional.date(from: raw) { return date }
                if let date = WireDate.iso.date(from: raw) { return date }
                if let date = WireDate.space.date(from: raw) { return date }
            }
            if let seconds = try? container.decode(Double.self) {
                return Date(timeIntervalSince1970: seconds)
            }
            throw DecodingError.typeMismatch(
                Date.self,
                .init(codingPath: decoder.codingPath, debugDescription: "Unreadable date")
            )
        }
        return decoder
    }()
}

public enum WireDate {
    // Immutable, shared formatters. Foundation date parsing is thread-safe on
    // these, and nothing mutates them after init.
    nonisolated(unsafe) public static let isoFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    nonisolated(unsafe) public static let iso: ISO8601DateFormatter = ISO8601DateFormatter()
    public static let space: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter
    }()
}
