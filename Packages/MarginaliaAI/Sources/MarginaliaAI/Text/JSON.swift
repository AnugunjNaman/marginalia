import Foundation

/// Order-preserving JSON value; deterministic serialization keeps schema/prompt caches warm.
enum JSON: Sendable, Equatable {
    case null, bool(Bool), int(Int), double(Double), string(String)
    case array([JSON])
    case object([Member])

    struct Member: Sendable, Equatable {
        var key: String, value: JSON
    }

    subscript(key: String) -> JSON? {
        guard case .object(let members) = self else { return nil }
        return members.last { $0.key == key }?.value
    }
    subscript(index: Int) -> JSON? {
        guard case .array(let items) = self, items.indices.contains(index) else { return nil }
        return items[index]
    }

    var string: String? { if case .string(let value) = self { value } else { nil } }
    var array: [JSON]? { if case .array(let value) = self { value } else { nil } }
    var bool: Bool? { if case .bool(let value) = self { value } else { nil } }
    var isNull: Bool { self == .null }
    var int: Int? {
        switch self {
        case .int(let value): value
        case .double(let value): Int(exactly: value.rounded())
        default: nil
        }
    }
    var number: Double? {
        switch self {
        case .int(let value): Double(value)
        case .double(let value): value
        default: nil
        }
    }

    // MARK: - Writing

    var data: Data { Data(text.utf8) }

    var text: String {
        var out = ""
        write(to: &out)
        return out
    }

    private func write(to out: inout String) {
        switch self {
        case .null: out += "null"
        case .bool(let value): out += value ? "true" : "false"
        case .int(let value): out += String(value)
        case .double(let value): out += value.isFinite ? String(value) : "null"
        case .string(let value): Self.quote(value, into: &out)
        case .array(let items):
            out += "["
            for (index, item) in items.enumerated() {
                if index > 0 { out += "," }
                item.write(to: &out)
            }
            out += "]"
        case .object(let members):
            out += "{"
            for (index, member) in members.enumerated() {
                if index > 0 { out += "," }
                Self.quote(member.key, into: &out)
                out += ":"
                member.value.write(to: &out)
            }
            out += "}"
        }
    }

    private static func quote(_ value: String, into out: inout String) {
        out += "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20:
                out += "\\u" + String(repeating: "0", count: scalar.value < 0x10 ? 3 : 2) + String(scalar.value, radix: 16)
            default: out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
    }

    // MARK: - Reading

    /// Strict parser; returns `nil` on invalid or trailing input.
    init?(_ data: some Sequence<UInt8>) {
        var reader = JSONReader(Array(data))
        guard let value = reader.value(depth: 0), reader.isComplete, reader.atEnd else { return nil }
        self = value
    }

    /// Tolerant streaming parser starting at the first `{`. Retains partial strings, omits incomplete keys/numbers/literals, and ignores surrounding text.
    static func partial(_ text: String) -> (value: JSON, isComplete: Bool)? {
        let bytes = Array(text.utf8)
        guard let start = bytes.firstIndex(of: UInt8(ascii: "{")) else { return nil }
        var reader = JSONReader(Array(bytes[start...]))
        guard let value = reader.value(depth: 0) else { return nil }
        return (value, reader.isComplete)
    }
}

extension JSON: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral,
                ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    init(stringLiteral value: String) { self = .string(value) }
    init(integerLiteral value: Int) { self = .int(value) }
    init(booleanLiteral value: Bool) { self = .bool(value) }
    init(arrayLiteral elements: JSON...) { self = .array(elements) }
    init(dictionaryLiteral elements: (String, JSON)...) { self = .object(elements.map { Member(key: $0.0, value: $0.1) }) }
}

/// Shared parser for strict and streaming JSON; `isComplete` is false on truncation or syntax error.
private struct JSONReader {
    private let bytes: [UInt8]
    private var at = 0
    private(set) var isComplete = true

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    var atEnd: Bool {
        mutating get { skipSpace(); return at >= bytes.count }
    }

    private mutating func skipSpace() {
        while at < bytes.count, [0x20, 0x0A, 0x0D, 0x09].contains(bytes[at]) { at += 1 }
    }
    private mutating func peek() -> UInt8? {
        skipSpace()
        return at < bytes.count ? bytes[at] : nil
    }
    private mutating func stop() -> JSON? { isComplete = false; return nil }

    mutating func value(depth: Int) -> JSON? {
        guard depth < 64, let next = peek() else { return stop() }
        switch next {
        case UInt8(ascii: "{"): return object(depth)
        case UInt8(ascii: "["): return array(depth)
        case UInt8(ascii: "\""): return string().map(JSON.string)
        default: return scalar()
        }
    }

    private mutating func object(_ depth: Int) -> JSON? {
        at += 1
        var members: [JSON.Member] = []
        if peek() == UInt8(ascii: "}") { at += 1; return .object([]) }
        while true {
            guard peek() == UInt8(ascii: "\"") else { isComplete = false; break }
            guard let key = string(), isComplete, peek() == UInt8(ascii: ":") else { isComplete = false; break }
            at += 1
            if let value = value(depth: depth + 1) { members.append(.init(key: key, value: value)) }
            guard isComplete else { break }
            let mark = peek()
            if mark == UInt8(ascii: ",") { at += 1; continue }
            if mark == UInt8(ascii: "}") { at += 1 } else { isComplete = false }
            break
        }
        return .object(members)
    }

    private mutating func array(_ depth: Int) -> JSON? {
        at += 1
        var items: [JSON] = []
        if peek() == UInt8(ascii: "]") { at += 1; return .array([]) }
        while true {
            if let value = value(depth: depth + 1) { items.append(value) }
            guard isComplete else { break }
            let mark = peek()
            if mark == UInt8(ascii: ",") { at += 1; continue }
            if mark == UInt8(ascii: "]") { at += 1 } else { isComplete = false }
            break
        }
        return .array(items)
    }

    private mutating func string() -> String? {
        at += 1
        var out: [UInt8] = []
        while at < bytes.count {
            let byte = bytes[at]
            if byte == UInt8(ascii: "\"") { at += 1; return String(decoding: out, as: UTF8.self) }
            guard byte == UInt8(ascii: "\\") else { out.append(byte); at += 1; continue }
            guard at + 1 < bytes.count else { break }
            switch bytes[at + 1] {
            case UInt8(ascii: "n"): out.append(0x0A)
            case UInt8(ascii: "t"): out.append(0x09)
            case UInt8(ascii: "r"): out.append(0x0D)
            case UInt8(ascii: "b"): out.append(0x08)
            case UInt8(ascii: "f"): out.append(0x0C)
            case UInt8(ascii: "u"):
                guard let first = hex(at + 2) else { return unfinished(out) }
                var scalar = Unicode.Scalar(first)
                if (0xD800..<0xDC00).contains(first) {
                    // Combine UTF-16 surrogate pair.
                    guard at + 12 <= bytes.count, let second = hex(at + 8) else { return unfinished(out) }
                    if bytes[at + 6] == UInt8(ascii: "\\"), (0xDC00..<0xE000).contains(second) {
                        scalar = Unicode.Scalar(0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00))
                        at += 6
                    }
                }
                out.append(contentsOf: String(Character(scalar ?? "\u{FFFD}")).utf8)
                at += 4
            case let other: out.append(other)      // \" \\ \/
            }
            at += 2
        }
        return unfinished(out)
    }

    private mutating func unfinished(_ bytes: [UInt8]) -> String {
        isComplete = false
        at = self.bytes.count
        // Trim incomplete trailing UTF-8 sequence.
        var kept = bytes
        for _ in 0..<4 where String(validating: kept, as: UTF8.self) == nil && !kept.isEmpty { kept.removeLast() }
        return String(decoding: kept, as: UTF8.self)
    }

    private func hex(_ start: Int) -> UInt32? {
        guard start + 4 <= bytes.count else { return nil }
        return UInt32(String(decoding: bytes[start..<start + 4], as: UTF8.self), radix: 16)
    }

    private mutating func scalar() -> JSON? {
        let start = at
        while at < bytes.count, !Array(",]}: \n\r\t\"".utf8).contains(bytes[at]) { at += 1 }
        let word = String(decoding: bytes[start..<at], as: UTF8.self)
        switch word {
        case "true": return .bool(true)
        case "false": return .bool(false)
        case "null": return .null
        default:
            // Defer numbers at EOF since more digits may still arrive.
            guard at < bytes.count || start == 0, word.first?.isNumber == true || word.first == "-" else { return stop() }
            if let int = Int(word) { return .int(int) }
            if let double = Double(word) { return .double(double) }
            return stop()
        }
    }
}
