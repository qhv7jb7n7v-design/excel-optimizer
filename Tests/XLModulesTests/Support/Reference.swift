import Crypto
import Foundation
import XLModules

// Comparison with the Python references (design 1.6 §2): their expectations are read as they are and
// compared with the models in memory. A key a test has no mapping for must fail that test.

/// A value of `expected.json`.
enum JSONValue: Decodable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Int)
    case decimal(Double)  // only a number with a fraction: `ppi`, `dpi`
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .number(value)
        } else if let value = try? container.decode(Double.self) {
            self = .decimal(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: JSONValue].self))
        }
    }

    subscript(key: String) -> JSONValue? { object?[key] }

    var bool: Bool? { if case .bool(let value) = self { value } else { nil } }
    var int: Int? { if case .number(let value) = self { value } else { nil } }
    var double: Double? {
        switch self {
        case .number(let value): Double(value)
        case .decimal(let value): value
        default: nil
        }
    }
    var string: String? { if case .string(let value) = self { value } else { nil } }
    var array: [JSONValue]? { if case .array(let value) = self { value } else { nil } }
    var object: [String: JSONValue]? { if case .object(let value) = self { value } else { nil } }
    var strings: [String]? { array?.compactMap(\.string) }

    /// `{"value": x}`, `{"absent": true}` or `{"unavailable": reason}`, the references' `Observed<T>`.
    static func observed<Value>(_ observed: Observed<Value>, _ value: (Value) -> JSONValue) -> JSONValue {
        switch observed {
        case .value(let wrapped): .object(["value": value(wrapped)])
        case .absent: .object(["absent": .bool(true)])
        case .unavailable(let reason): .object(["unavailable": .string(reason.rawValue)])
        }
    }
}

/// The rows of `Tests/Fixtures/<folder>/expected.json`. A key is a path relative to the folder.
func expectations(_ folder: String) throws -> [String: JSONValue] {
    let data = try Data(contentsOf: Fixtures.url("\(folder)/expected.json"))
    return try JSONDecoder().decode([String: JSONValue].self, from: data)
}

private struct QuietLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// One file through the real Preflight and one analyzer.
struct Analyzed<Report: AnalyzerReport> {
    let gate: PreflightResult
    let output: AnalyzerOutput<Report>?  // nil when Preflight rejects the file
}

func analyze<A: Analyzer>(
    _ url: URL, with analyzer: A, limits: ReadLimits = ReadLimits()
) async throws -> Analyzed<A.Report> {
    let gate = await preflight(url, limits: limits, log: QuietLog())
    guard let context = gate.context, let package = gate.package else { return Analyzed(gate: gate, output: nil) }
    return Analyzed(gate: gate, output: try await analyzer.analyze(package, context: context))
}

/// The names a module gave, without its id, sorted, repeats kept (design 1.6 §2.1).
func findingNames(_ findings: [Finding], of module: String) -> [String] {
    let prefix = "\(module)."
    return findings.map(\.code.rawValue).filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
        .sorted()
}

/// The references write an external address as "sha256:<16 hex>".
func addressDigest(_ text: SensitiveText) -> String {
    let digest = SHA256.hash(data: Data(text.value.utf8))
    return "sha256:" + digest.prefix(8).map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
}

func sheetName(_ entry: SheetEntry) -> String? {
    if case .value(let text) = entry.name { text.value } else { nil }
}
