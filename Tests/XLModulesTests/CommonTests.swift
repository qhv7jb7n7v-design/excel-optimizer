import Synchronization
import Testing

@testable import XLModules

private struct Broken: Error {}

/// Counts how many bodies run at once.
private final class Gauge: Sendable {
    private let state = Mutex((running: 0, peak: 0, started: 0))

    var peak: Int { state.withLock { $0.peak } }
    var started: Int { state.withLock { $0.started } }

    func enter() {
        state.withLock {
            $0.running += 1
            $0.started += 1
            $0.peak = max($0.peak, $0.running)
        }
    }

    func leave() {
        state.withLock { $0.running -= 1 }
    }
}

@Suite struct PartReadsTests {
    @Test(arguments: [-1, 0, 1, 4, 100])
    func theResultsKeepTheOrderOfTheItems(width: Int) async throws {
        let items = Array(0..<12)
        // the first items finish last
        let results = try await forEachPart(items, width: width) { item in
            try await Task.sleep(for: .milliseconds((12 - item) * 2))
            return item * 10
        }
        #expect(results == items.map { $0 * 10 })
    }

    @Test(arguments: [1, 4])
    func noMoreThanTheWidthRunAtOnce(width: Int) async throws {
        let gauge = Gauge()
        _ = try await forEachPart(Array(0..<20), width: width) { item in
            gauge.enter()
            defer { gauge.leave() }
            try await Task.sleep(for: .milliseconds(5))
            return item
        }
        #expect(gauge.started == 20)
        #expect(gauge.peak <= width)
    }

    @Test func nothingStartsOnceCancelled() async {
        let gauge = Gauge()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await forEachPart([1, 2, 3], width: 4) { item in
                gauge.enter()
                return item
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(gauge.started == 0)
    }

    @Test func aCancelledRunGivesNoPartialResult() async {
        let gauge = Gauge()
        let (started, announce) = AsyncStream<Void>.makeStream()
        let task = Task {
            try await forEachPart(Array(0..<8), width: 2) { item in
                gauge.enter()
                announce.yield()
                try? await Task.sleep(for: .milliseconds(200))  // a body that ignores cancellation
                return item
            }
        }
        for await _ in started { break }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(gauge.started <= 2)
    }

    @Test func theErrorOfABodyComesOut() async {
        await #expect(throws: Broken.self) {
            try await forEachPart([1, 2, 3], width: 2) { item in
                if item == 2 { throw Broken() }
                return item
            }
        }
    }

    @Test func noItemsNoResults() async throws {
        let results = try await forEachPart([Int](), width: 4) { $0 }
        #expect(results.isEmpty)
    }
}

@Suite struct FindingFactoryTests {
    private let factory = FindingFactory(module: ModuleID(rawValue: "A-02"))
    private let part = PartName(rawValue: "/xl/styles.xml")

    @Test func codeAndKeyCarryTheModule() {
        let finding = factory.finding("hiddenSheets", .info, subjects: [.sheet(.tabIndex(2)), .part(part)])
        #expect(finding.code.rawValue == "A-02.hiddenSheets")
        #expect(finding.message.key == "finding.A-02.hiddenSheets")
        #expect(finding.severity == .info)
        #expect(finding.subjects == [.part(part), .sheet(.tabIndex(2))])
    }

    @Test func anUnreadablePartNamesItsReason() {
        let finding = factory.partUnreadable(part, .dtdForbidden)
        #expect(finding.code.rawValue == "A-02.partUnreadable")
        #expect(finding.severity == .warning)
        #expect(finding.message.arguments == [.part(part), .literal("malformed")])
        #expect(finding.subjects == [.part(part)])
    }
}

private final class RootOnly: XMLEventHandler {
    func start(_ element: borrowing XMLStartElement) -> XMLDirective { .proceed }
}

private final class Bytes: ByteSource {
    let text: [UInt8]
    private let offset = Mutex(0)

    init(_ text: String) {
        self.text = Array(text.utf8)
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        offset.withLock { position in
            let count = min(buffer.count, text.count - position)
            buffer.copyBytes(from: text[position..<position + count])
            position += count
            return count
        }
    }
}

@Suite struct XMLValuesTests {
    @Test func booleans() {
        #expect(["1", "true", "0", "false"].map(XMLValues.boolean) == [true, true, false, false])
        #expect(["", "TRUE", "on", " 1"].map(XMLValues.boolean) == [nil, nil, nil, nil])
    }

    @Test func numbers() {
        #expect(XMLValues.uint32("4294967295") == .max)
        #expect(["", "4294967296", "-1", "+1", " 1", "1.0", "١"].allSatisfy { XMLValues.uint32($0) == nil })
        #expect(XMLValues.int("-7") == -7)
        #expect(["", "-", "+7", "--7", "7 "].allSatisfy { XMLValues.int($0) == nil })
    }

    @Test func aPartIsReadOrRefused() throws {
        let summary = try readXML(
            Bytes("<a><b/></a>"), vocabulary: XMLVocabulary([]), limits: ReadLimits(), handler: RootOnly())
        #expect(summary.rootName?.localName == "a")
        #expect(throws: PartReadError.self) {
            try readXML(Bytes("<a>"), vocabulary: XMLVocabulary([]), limits: ReadLimits(), handler: RootOnly())
        }
    }

    @Test func aCancelledReadIsNotAResult() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            var limits = ReadLimits()
            limits.xmlChunkBytes = 4
            _ = try readXML(
                Bytes("<a>" + String(repeating: "<b/>", count: 100) + "</a>"), vocabulary: XMLVocabulary([]),
                limits: limits, handler: RootOnly())
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
