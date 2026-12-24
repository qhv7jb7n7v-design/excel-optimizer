import Crypto
import Foundation
import Testing
import XLModules

// The three analyzers over the local corpora (design 1.6 §5), never in the repository and absent in CI.
// Only file names, codes and numbers are printed: the private corpus is confidential.
//
// XLOPT_CORPUS_PRIVATE, XLOPT_CORPUS_PUBLIC: the corpus folders.
// XLOPT_ANALYZER_REFERENCE: the output of Tools/fixtures/corpus_metrics.py over the same folders.

private let environment = ProcessInfo.processInfo.environment
private let corpora = ["XLOPT_CORPUS_PRIVATE", "XLOPT_CORPUS_PUBLIC"].compactMap { environment[$0] }

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// Differences from the references that are expected: SHA-256 of the file → metric → reason. A new difference
/// is looked into, not added here without a reason. Never a file name: the names of the private corpus are
/// confidential, and this file is public.
private let allowed: [String: [String: String]] = [
    // public corpus: forcepoint107.xlsx
    "d8d18753dead72c625d6369fb10d15aa820a7d69f453d811da9e3afb43f43708": [
        "analyzed": "Preflight rejects a data-descriptor bit without a descriptor (D-3)"
    ]
]

/// Orphans of the public corpus no rule of the category table covers (journal of 1.6, T0).
private let knownUnknownParts: Set<String> = [
    "/xl/charts/style1.xml", "/xl/charts/colors1.xml", "/xl/theme/theme.xml",
]

private let sheetRelationships: Set<String> = [
    "worksheet", "chartsheet", "dialogsheet", "ms:xlMacrosheet", "ms:xlIntlMacrosheet",
]

private func files(in root: String) -> [URL] {
    let skipped: Set = ["json", "md", "png", "mpl", ""]
    let enumerator = FileManager.default.enumerator(at: URL(filePath: root), includingPropertiesForKeys: nil)
    return (enumerator?.allObjects as? [URL] ?? [])
        .filter { !skipped.contains($0.pathExtension.lowercased()) && !$0.lastPathComponent.hasPrefix(".") }
        .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
        .sorted { $0.path < $1.path }
}

private func contentDigest(_ url: URL) throws -> String {
    SHA256.hash(data: try Data(contentsOf: url)).map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
}

private func reference() throws -> [String: JSONValue] {
    guard let path = environment["XLOPT_ANALYZER_REFERENCE"] else { return [:] }
    var rows: [String: JSONValue] = [:]
    for line in String(decoding: try Data(contentsOf: URL(filePath: path)), as: UTF8.self).split(separator: "\n") {
        let row = try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))
        if let file = row["file"]?.string { rows[file] = row }
    }
    return rows
}

private struct Modules {
    var weight: WeightMap?
    var structure: WorkbookStructure?
    var images: ImagesReport?
    var structureFindings: [Finding] = []
    var imageFindings: [Finding] = []
}

private func modules(of snapshot: WorkbookSnapshot) -> Modules {
    var result = Modules()
    for module in snapshot.modules {
        if let report = module.report as? WeightMap { result.weight = report }
        if let report = module.report as? WorkbookStructure {
            result.structure = report
            result.structureFindings = module.findings
        }
        if let report = module.report as? ImagesReport {
            result.images = report
            result.imageFindings = module.findings
        }
    }
    return result
}

/// The run of `xlopt analyze` and the bytes of its JSON report.
private func run(_ url: URL) async throws -> (snapshot: WorkbookSnapshot, json: Data) {
    let runner = AnalysisRunner(analyzers: ModuleCatalog.release01, limits: ReadLimits(), log: SilentLog())
    let result = try await runner.run(url)
    let report = AnalysisReport(
        snapshot: result.snapshot, file: result.file, profile: .userJSON, corpusKeyID: nil,
        xloptVersion: "0.0.0-test")
    let redaction = Redaction(profile: .userJSON, key: SymmetricKey(data: Data(repeating: 7, count: 32)))
    return (result.snapshot, try ReportExport.encode(report, redaction: redaction))
}

// MARK: invariants

private func violations(_ found: Modules, partsInIndex: Int) -> [String] {
    var result: [String] = []
    guard let weight = found.weight else { return result }
    if weight.categories.reduce(0, { $0 + $1.footprint }) != weight.fileSize { result.append("A-01 balance") }
    if weight.parts.count != partsInIndex { result.append("A-01 part count") }
    let unknown = weight.parts.filter { $0.category == .unknown && !knownUnknownParts.contains($0.name.rawValue) }
    if !unknown.isEmpty { result.append("A-01 unknown parts: \(unknown.count)") }

    var reached: [String: Int] = [:]
    for part in weight.parts where !part.isOrphan {
        if let kind = part.relationship?.rawValue { reached[kind, default: 0] += 1 }
    }
    func parts(_ kinds: String...) -> Int { kinds.reduce(0) { $0 + (reached[$1] ?? 0) } }

    if let structure = found.structure {
        let unlisted = found.structureFindings.filter { $0.code.rawValue == "A-02.sheetRelationshipUnlisted" }.count
        let sheets = structure.sheets
        func elements(_ count: (SheetInfo) -> Observed<Int>) -> Int? {
            var total = 0
            for sheet in sheets {
                guard case .value(let value) = count(sheet) else { return nil }
                total += value
            }
            return total
        }
        let pairs = [
            (
                "sheets", sheets.filter { $0.part != nil }.count + unlisted,
                sheetRelationships.reduce(0) { $0 + (reached[$1] ?? 0) }
            ),
            ("tables", sheets.reduce(0) { $0 + $1.tables.count }, parts("table")),
            ("pivotTables", sheets.reduce(0) { $0 + $1.pivotTables.count }, parts("pivotTable")),
            ("pivotCaches", structure.pivotCaches.count, parts("pivotCacheDefinition")),
            ("slicerCaches", structure.slicerCacheCount, parts("ms:slicerCache")),
            ("timelineCaches", structure.timelineCacheCount, parts("ms:timelineCache", "ms:TimelineCache")),
            ("externalLinks", structure.externalLinks.count, parts("externalLink")),
        ]
        result += pairs.filter { $0.1 != $0.2 }.map { "A-02 \($0.0): \($0.1) != \($0.2) parts" }
        let items = [
            ("slicers", elements(\.slicerCount), parts("ms:slicer")),
            ("timelines", elements(\.timelineCount), parts("ms:timeline", "ms:Timeline")),
        ]
        for (name, count, partCount) in items {
            if let count, count < partCount || (count == 0) != (partCount == 0) {
                result.append("A-02 \(name): \(count) elements in \(partCount) parts")
            }
        }
    }

    if let images = found.images {
        let shown = images.images.filter { image in !image.usages.contains { $0.kind == .thumbnail } }
        let media = weight.categories.first { $0.category == .media }?.footprint ?? 0
        if shown.filter({ !$0.isOrphan }).reduce(0, { $0 + $1.footprint }) > media { result.append("A-03 media") }
        let byPart = Dictionary(images.images.map { ($0.part, $0) }, uniquingKeysWith: { first, _ in first })
        for group in images.duplicateGroups {
            let members = group.parts.compactMap { byPart[$0] }
            let sound =
                group.parts.count >= 2 && members.count == group.parts.count
                && members.allSatisfy { member in
                    !member.isOrphan && !member.usages.contains { $0.kind == .thumbnail }
                        && member.sha256 == .value(group.sha256)
                }
            if !sound { result.append("A-03 duplicate group") }
        }
    }
    return result
}

// MARK: the metrics of the references

private func number(_ observed: Observed<Int>) -> Int? {
    if case .value(let value) = observed { value } else { nil }
}

private func total(_ values: [Int?]) -> JSONValue {
    let known = values.compactMap { $0 }
    return known.count == values.count ? .number(known.reduce(0, +)) : .null
}

private func counts(_ keys: [String]) -> JSONValue {
    .object(keys.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }.mapValues { .number($0) })
}

private func weightMetrics(_ map: WeightMap) -> JSONValue {
    var footprint: [String: JSONValue] = [:]
    var parts: [String: JSONValue] = [:]
    for category in map.categories {
        footprint[category.category.rawValue] = .number(Int(category.footprint))
        if category.partCount > 0 { parts[category.category.rawValue] = .number(category.partCount) }
    }
    return .object(["footprint": .object(footprint), "parts": .object(parts)])
}

private func structureMetrics(_ structure: WorkbookStructure) -> JSONValue {
    let sheets = structure.sheets
    let comments = sheets.compactMap(\.comments)
    var names = JSONValue.null
    if case .value(let value) = structure.definedNames {
        names = .object([
            "total": .number(value.total), "local": .number(value.local), "hidden": .number(value.hidden),
            "textContainsRefError": .number(value.textContainsRefError),
        ])
    }
    var styles = JSONValue.null
    if case .value(let value) = structure.styles {
        styles = .object(
            [
                "numFmts": value.numFmts, "fonts": value.fonts, "fills": value.fills, "borders": value.borders,
                "cellStyleXfs": value.cellStyleXfs, "cellXfs": value.cellXfs, "dxfs": value.dxfs,
                "cellStylesBuiltIn": value.cellStylesBuiltIn, "cellStylesCustom": value.cellStylesCustom,
                "tableStylesCustom": value.tableStylesCustom,
            ].mapValues { .number($0) })
    }
    return .object([
        "sheets": .number(sheets.count),
        "hidden": .number(sheets.filter { $0.state == .value(.hidden) }.count),
        "veryHidden": .number(sheets.filter { $0.state == .value(.veryHidden) }.count),
        "tables": .number(sheets.reduce(0) { $0 + $1.tables.count }),
        "pivotTables": .number(sheets.reduce(0) { $0 + $1.pivotTables.count }),
        "pivotCaches": .number(structure.pivotCaches.count),
        "externalLinks": .number(structure.externalLinks.count),
        "connections": number(structure.connectionCount).map { .number($0) } ?? .null,
        "slicers": total(sheets.map { number($0.slicerCount) }),
        "timelines": total(sheets.map { number($0.timelineCount) }),
        "notes": total(comments.map { number($0.notes) }),
        "threads": total(comments.map { number($0.threads) }),
        "names": names, "styles": styles,
    ])
}

private func imageMetrics(_ images: ImagesReport, _ findings: [Finding]) -> JSONValue {
    let groups = images.duplicateGroups.map { $0.parts.map(\.rawValue).sorted() }
        .sorted { $0.lexicographicallyPrecedes($1) }
    return .object([
        "formats": counts(images.images.map(\.formatBySignature.rawValue)),
        "usages": counts(images.images.flatMap(\.usages).map(\.kind.rawValue)),
        "duplicates": .array(groups.map { .array($0.map { .string($0) }) }),
        "oversized": .number(findings.filter { $0.code.rawValue == "A-03.oversizedResolution" }.count),
    ])
}

/// The keys that differ, as "a02.styles.cellXfs: 3 != 4" (Swift first).
private func differences(_ mine: JSONValue, _ theirs: JSONValue, at path: String) -> [(String, String)] {
    if let mine = mine.object, let theirs = theirs.object {
        return Set(mine.keys).union(theirs.keys).sorted().flatMap { key in
            differences(mine[key] ?? .null, theirs[key] ?? .null, at: path.isEmpty ? key : "\(path).\(key)")
        }
    }
    return mine == theirs ? [] : [(path, "\(describe(mine)) != \(describe(theirs))")]
}

private func describe(_ value: JSONValue) -> String {
    switch value {
    case .null: "none"
    case .bool(let value): "\(value)"
    case .number(let value): "\(value)"
    case .decimal(let value): "\(value)"
    case .string(let value): value
    case .array(let values): "[" + values.map(describe).joined(separator: ",") + "]"
    case .object(let values): "{" + values.keys.sorted().joined(separator: ",") + "}"
    }
}

/// The longest one book may take. A debug build runs the same analysis many times slower than a release one, and the
/// name and link checks of 0.4 doubled the work on some books: the slowest one needs about 59 s in debug with other
/// processes running, 3-4 s in release (6.5-8.5 s of CPU against 2.6-4.9 s in 0.3.0). At 60 s the debug limit
/// measured the load of the machine, so only that one is higher.
#if DEBUG
    private let secondsLimit = 120.0
#else
    private let secondsLimit = 60.0
#endif

@Suite struct AnalyzerCorpusTests {
    @Test(.enabled(if: !corpora.isEmpty))
    func analyzersOverTheCorpora() async throws {
        let rows = try reference()
        var failures: [String] = []
        var accepted: [String] = []
        var analyzed = 0
        var rejected = 0
        var compared = 0
        var slowest = (seconds: 0.0, name: "")
        var seconds = 0.0
        for root in corpora {
            let base = URL(filePath: root).standardizedFileURL.path + "/"
            for url in files(in: root) {
                let name = url.lastPathComponent
                let key = String(url.standardizedFileURL.path.dropFirst(base.count))
                let clock = ContinuousClock()
                let start = clock.now
                let first = try await run(url)
                let components = (clock.now - start).components
                let elapsed = Double(components.seconds) + Double(components.attoseconds) / 1e18
                seconds += elapsed
                if elapsed > slowest.seconds { slowest = (elapsed, name) }
                if elapsed > secondsLimit { failures.append("\(name): \(elapsed) s") }
                for module in first.snapshot.modules where module.status != .completed {
                    failures.append("\(name): \(module.module.rawValue) not completed")
                }
                let found = modules(of: first.snapshot)
                let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
                if let context = gate.context {
                    analyzed += 1
                    failures += violations(found, partsInIndex: context.index.entries.filter { $0.part != nil }.count)
                        .map { "\(name): \($0)" }
                    if try await run(url).json != first.json { failures.append("\(name): not deterministic") }
                } else {
                    rejected += 1
                }

                guard let row = rows[key] else {
                    if !rows.isEmpty { failures.append("\(name): no reference row") }
                    continue
                }
                compared += 1
                let mine: [(String, JSONValue)] = [
                    ("a01", found.weight.map(weightMetrics) ?? .null),
                    ("a02", found.structure.map(structureMetrics) ?? .null),
                    ("a03", found.images.map { imageMetrics($0, found.imageFindings) } ?? .null),
                ]
                for (module, value) in mine {
                    let theirs = row[module] ?? .null
                    let different =
                        (value == .null) != (theirs == .null)
                        ? [("analyzed", "\(module): \(describe(value)) != \(describe(theirs))")]
                        : differences(value, theirs, at: module)
                    let digest = different.isEmpty ? "" : try contentDigest(url)
                    for (metric, text) in different {
                        if let reason = allowed[digest]?[metric] {
                            accepted.append("\(name): \(metric) — \(reason)")
                        } else {
                            failures.append("\(name): \(metric) \(text)")
                        }
                    }
                }
            }
        }
        print("analyzer corpus: \(analyzed) analyzed, \(rejected) rejected, \(compared) compared")
        print("analyzer corpus: \(seconds) s in all, the slowest \(slowest.name) \(slowest.seconds) s")
        for line in accepted { print("allowed: \(line)") }
        #expect(failures.isEmpty, "\(failures.joined(separator: "\n"))")
    }
}
