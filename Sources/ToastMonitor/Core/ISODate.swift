import Foundation

/// ISO 8601 with or without fractional seconds. The formatters are expensive
/// to make and log parsing calls this once per line, so they are shared.
enum ISODate {
    private final class Formatters: @unchecked Sendable {
        private let lock = NSLock()
        private let fractional = ISO8601DateFormatter()
        private let plain = ISO8601DateFormatter()

        init() {
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            plain.formatOptions = [.withInternetDateTime]
        }

        func date(from text: String) -> Date? {
            lock.lock(); defer { lock.unlock() }
            return fractional.date(from: text) ?? plain.date(from: text)
        }
    }

    private static let formatters = Formatters()

    static func parse(_ raw: String) -> Date? {
        guard raw.utf8.count <= 64 else { return nil }
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Some services send microseconds; keep the milliseconds.
        if let dot = text.firstIndex(of: ".") {
            let digits = text[text.index(after: dot)...].prefix(while: \.isNumber)
            if digits.count > 3 {
                text.replaceSubrange(digits.startIndex..<digits.endIndex, with: digits.prefix(3))
            }
        }
        return formatters.date(from: text)
    }
}
