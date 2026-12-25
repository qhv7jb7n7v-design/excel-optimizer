import Foundation
import XLModules

/// The Markdown of `OptimizationReport` (design 2.2, section 7). Every value from the file goes through
/// `TextSafety.markdown`, every sensitive one through the redaction first (as `MarkdownRenderer` does).
/// `ContentRepairRenderer` shows some of its sections too.
public struct OptimizationRenderer: Sendable {
    private let localizer: Localizer

    public init(language: ReportLanguage) {
        localizer = Localizer(language: language)
    }

    public func render(_ report: OptimizationReport, redaction: Redaction) -> String {
        let redaction = redaction.profile == .interface ? Redaction.random(profile: .userJSON) : redaction
        var lines = ["# " + text("md.optimize.title"), ""]
        lines += ["## " + text("md.optimize.section.result"), ""]
        lines += ["**" + text("md.optimize.outcome.\(report.outcome.rawValue)") + "**", ""]
        lines += policy(report)
        lines += sizes(report)
        lines += operations(report)
        lines += book(report)
        lines += notOffered(report.findings, redaction)
        lines += checks(report)
        lines += ["## " + text("md.optimize.section.findings"), ""]
        lines += findings(report.findings.filter { !Self.isReason($0) }, redaction)
        return lines.joined(separator: "\n")
    }

    // MARK: Parts of the report

    private func policy(_ report: OptimizationReport) -> [String] {
        let policy = report.policy
        var lines: [String] = []
        if !policy.writeBlockers.isEmpty {
            lines += [text("md.blockers"), ""]
            lines += policy.writeBlockers.map { "- " + text("md.blocker.\($0.rawValue)") }
            lines.append("")
        }
        if !policy.confirmationsRequired.isEmpty {
            lines += ["### " + text("md.optimize.section.confirmations"), ""]
            for confirmation in policy.confirmationsRequired {
                let given = policy.confirmationsGranted.contains(confirmation)
                let status = localizer.string(
                    given ? "md.optimize.confirmation.given" : "md.optimize.confirmation.missing")
                lines.append(
                    "- `\(confirmation.rawValue)` — " + text("md.confirmation.\(confirmation.rawValue)") + " — "
                        + TextSafety.markdown(status))
            }
            lines.append("")
        }
        return lines
    }

    private func sizes(_ report: OptimizationReport) -> [String] {
        guard let sizes = report.sizes else { return [] }
        var lines = ["## " + text("md.optimize.section.sizes"), ""]
        lines.append("- " + text("md.optimize.size.before", [.literal(localizer.byteCount(sizes.before))]))
        if let after = sizes.after {
            let key = report.outcome == .written ? "md.optimize.size.after" : "md.optimize.size.afterEstimated"
            lines.append("- " + text(key, [.literal(localizer.byteCount(after))]))
            let saved = sizes.before - after
            var savedKey = "md.optimize.size.saved"
            if saved < 0 {
                savedKey = report.outcome == .written ? "md.optimize.size.grownDone" : "md.optimize.size.grown"
            }
            let magnitude = Int64(saved.magnitude)
            lines.append(
                "- "
                    + text(
                        savedKey,
                        [.literal(localizer.byteCount(magnitude)), .literal(percent(magnitude, of: sizes.before))]))
            if let overhead = sizes.overhead {
                lines.append("- " + text("md.optimize.size.overhead", [.literal(localizer.byteCount(overhead))]))
            }
        }
        if let figures = report.figures {
            lines.append(
                "- " + text("md.optimize.size.selected", [.literal(localizer.byteCount(figures.selected))]))
            lines.append("- " + text("md.optimize.size.gross", [.literal(localizer.byteCount(figures.gross))]))
        }
        if let sha = report.sourceSHA256 { lines.append("- " + text("md.optimize.sha256", [.literal(sha)])) }
        if let codecs = report.codecs { lines.append("- " + text("md.optimize.codecs", [.literal(codecs)])) }
        return lines + [""]
    }

    func operations(_ report: OptimizationReport) -> [String] {
        var lines = ["## " + text("md.optimize.section.operations"), ""]
        if report.opportunities.isEmpty { return lines + [text("md.optimize.operations.none"), ""] }
        for entry in report.opportunities {
            let key = "md.optimize.opname.\(entry.id.rawValue)"
            let name = localizer.hasText(for: key) ? localizer.string(key) : entry.id.rawValue
            let status = localizer.string(
                entry.selected ? "md.optimize.op.status.selected" : "md.optimize.op.status.notSelected")
            let id = TextSafety.line(entry.id.rawValue).replacing("`", with: "'")
            var line =
                "`\(id)` — "
                + text(
                    "md.optimize.op.line",
                    [
                        .literal(name), .literal(status),
                        .literal(localizer.string("md.optimize.risk.\(entry.risk.rawValue)")),
                        .literal(figure(entry)),
                    ])
            if !entry.confirmations.isEmpty {
                line += "; " + text("md.optimize.op.needs", [.literal(names(entry.confirmations))])
            }
            lines.append("- " + line)
            let done = entry.selected && report.outcome == .written ? "done" : "planned"
            for count in entry.counts ?? [] {
                lines.append(
                    "  - "
                        + text(
                            "md.optimize.count.\(count.what.rawValue).\(done)",
                            OptimizationCounts.arguments(count, localizer)))
            }
        }
        return lines + [""]
    }

    /// How many names and links go, and the links that wait for names (design 4.2, 6).
    func book(_ report: OptimizationReport) -> [String] {
        guard let book = report.book else { return [] }
        let done = report.outcome == .written ? "done" : "planned"
        func number(_ value: Int) -> TextArgument { .literal(localizer.integer(Int64(value))) }
        var lines: [String] = []
        let removed = book.names.filter { $0.removed > 0 }
        if !removed.isEmpty {
            let groups = removed.map {
                localizer.string("removed.count.\($0.group.rawName)", [number($0.removed)])
            }.joined(separator: ", ")
            let total = removed.reduce(0) { $0 + $1.removed }
            lines.append("- " + text("md.optimize.book.names.\(done)", [number(total), .literal(groups)]))
        }
        let held = book.names.reduce(0) { $0 + $1.held }
        if held > 0 { lines.append("- " + text("md.optimize.book.held", [number(held)])) }
        if book.links > 0 { lines.append("- " + text("md.optimize.book.links.\(done)", [number(book.links)])) }
        if book.linkRefusal != nil { lines.append("- " + text("md.optimize.book.refused")) }
        if let waiting = book.waiting {
            lines.append(
                "- "
                    + text(
                        "md.optimize.book.waiting",
                        [number(waiting.count), .literal(localizer.byteCount(waiting.bytes))]))
        }
        guard !lines.isEmpty else { return [] }
        if !removed.isEmpty { lines += ["", text("md.validate.removed.outside")] }
        return ["## " + text("md.optimize.section.book"), ""] + lines + [""]
    }

    static func isReason(_ finding: Finding) -> Bool {
        OptimizationCounts.reasonCodes.contains(finding.code.rawValue)
    }

    /// "Not offered, and why" (design 3.2, section 7): a line for each reason.
    func notOffered(_ findings: [Finding], _ redaction: Redaction) -> [String] {
        let reasons = findings.filter(Self.isReason)
        guard !reasons.isEmpty else { return [] }
        var lines = ["## " + text("md.optimize.section.notOffered"), ""]
        for finding in reasons {
            let message = TextSafety.markdown(localizer.text(finding.message, redaction: redaction))
            let code = TextSafety.line(finding.code.rawValue).replacing("`", with: "'")
            lines.append("- `\(code)` — \(message)")
        }
        return lines + [""]
    }

    private func figure(_ entry: OptimizationEntry) -> String {
        if entry.verdict == .nothingToGain { return localizer.string("md.optimize.op.nothingToGain") }
        if entry.verdict == .waits { return localizer.string("md.optimize.op.waits") }
        if entry.verdict == .applies {
            let bytes = entry.actual ?? entry.estimate ?? 0
            if bytes >= 0 { return localizer.string("md.optimize.op.applies") }
            return localizer.string(
                "md.optimize.op.appliesGrows", [.literal(localizer.byteCount(Int64(bytes.magnitude)))])
        }
        if let actual = entry.actual {
            return localizer.string("md.optimize.op.estimateActual", [.literal(localizer.byteCount(actual))])
        }
        if let estimate = entry.estimate {
            return localizer.string("md.optimize.op.estimate", [.literal(localizer.byteCount(estimate))])
        }
        if let heuristic = entry.heuristic {
            return localizer.string("md.optimize.op.heuristic", [.literal(localizer.byteCount(heuristic.bytes))])
        }
        return localizer.string("md.optimize.op.noFigure")
    }

    private func checks(_ report: OptimizationReport) -> [String] {
        guard report.l1 != nil || report.l2 != nil else { return [] }
        var lines = ["## " + text("md.optimize.section.l1"), ""]
        if let l1 = report.l1 { lines += l1Lines(l1) }
        if let l2 = report.l2 {
            lines += l2Lines(l2, report)
        } else if report.outcome == .written {
            lines.append(text("md.optimize.l2.notNeeded"))
        }
        return lines + [""]
    }

    private func l2Lines(_ l2: OptimizationL2, _ report: OptimizationReport) -> [String] {
        let styles = report.selected.contains {
            $0 == NamedStyleOptimizer.opportunityID || $0 == NamedStyleMergeOptimizer.opportunityID
        }
        if l2.passed {
            var lines: [String] = []
            // names and links alone change no sheet: "0 sheets" would say that nothing was checked
            if l2.sheetsChecked > 0 || l2.partsChecked == 0 {
                lines.append(text("md.optimize.l2.passed", [.integer(Int64(l2.sheetsChecked))]))
            }
            // the part of the styles is counted too, and says nothing about names and links
            if l2.partsChecked > (styles ? 1 : 0) {
                if !lines.isEmpty { lines.append("") }
                lines.append(text("md.optimize.l2.book", [.integer(Int64(l2.partsChecked))]))
            }
            if styles {
                if !lines.isEmpty { lines.append("") }
                lines.append(text("md.optimize.l2.styles"))
            }
            return lines
        }
        let changesBook = report.book.map { $0.links > 0 || $0.names.contains { $0.removed > 0 } } ?? false
        let failed =
            l2.sheetsChecked > 0
            ? "md.optimize.l2.failed"
            : styles && !changesBook ? "md.optimize.l2.failedStyles" : "md.optimize.l2.failedBook"
        var lines = [text(failed, [.integer(Int64(l2.differenceCount))])]
        for difference in l2.differences.prefix(Self.differencesShown) {
            var arguments: [TextArgument] = [
                .part(difference.part), .literal(localizer.string("ui.optimize.l2.\(difference.check.rawValue)")),
            ]
            if let row = difference.row { arguments.append(.integer(Int64(row))) }
            let key = difference.row == nil ? "md.optimize.l2.difference" : "md.optimize.l2.differenceRow"
            lines.append("- " + text(key, arguments))
        }
        if l2.differenceCount > Self.differencesShown { lines.append("- …") }
        return lines
    }

    /// The JSON report holds all the differences L2 lists.
    private static let differencesShown = 20

    func l1Lines(_ l1: OptimizationL1) -> [String] {
        var lines: [String] = []
        if l1.passed {
            lines.append(text("md.optimize.l1.passed", [.integer(Int64(l1.partsChecked))]))
        } else {
            lines.append(text("md.optimize.l1.failed"))
            for failure in l1.failures {
                let subjects = failure.subjects.map(describe).joined(separator: ", ")
                let reason = failure.reason.rawValue + (subjects.isEmpty ? "" : " (" + subjects + ")")
                lines.append(
                    "- "
                        + text(
                            "md.optimize.l1.failure",
                            [.literal("L1 " + failure.check.rawValue), .literal(reason)]))
            }
        }
        return lines
    }

    /// Grouped by severity, the worst first.
    func findings(_ findings: [Finding], _ redaction: Redaction) -> [String] {
        if findings.isEmpty { return [text("md.optimize.findings.none"), ""] }
        var lines: [String] = []
        for severity in [Severity.error, .warning, .info] {
            let group = findings.filter { $0.severity == severity }
            if group.isEmpty { continue }
            lines += ["### " + text("md.severity.\(severity.rawValue)"), ""]
            for finding in group {
                let message = TextSafety.markdown(localizer.text(finding.message, redaction: redaction))
                let code = TextSafety.line(finding.code.rawValue).replacing("`", with: "'")
                lines.append("- `\(code)` — \(message)")
            }
            lines.append("")
        }
        return lines
    }

    // MARK: Words

    private func describe(_ subject: ObjectRef) -> String {
        switch subject {
        case .part(let part), .sheet(.part(let part)): part.rawValue
        case .sheet(.tabIndex(let index)): localizer.string("md.subject.tab", [.integer(Int64(index) + 1)])
        case .relationship(let source, let id):
            localizer.string("md.subject.relationship", [.literal(id), .part(source)])
        case .imageUsage(let source, let id): localizer.string("md.subject.image", [.literal(id), .part(source)])
        case .cellRange(let key, let ref):
            localizer.cellRange(key, ref)
        }
    }

    private func names(_ confirmations: [WriteConfirmation]) -> String {
        confirmations.map(\.rawValue).joined(separator: ", ")
    }

    /// Tenths of a percent, rounded half up; "12.3 %" or "12,3 %".
    func percent(_ part: Int64, of whole: Int64) -> String {
        guard whole > 0 else { return localizer.language == .ru ? "0,0\u{A0}%" : "0.0%" }
        let tenths = (Int64(Double(part) * 1000 / Double(whole) + (part < 0 ? -0.5 : 0.5)))
        let sign = tenths < 0 ? "-" : ""
        let magnitude = tenths.magnitude
        let point = localizer.language == .ru ? "," : "."
        let space = localizer.language == .ru ? "\u{A0}" : ""
        return "\(sign)\(magnitude / 10)\(point)\(magnitude % 10)\(space)%"
    }

    private func text(_ key: String, _ arguments: [TextArgument] = []) -> String {
        TextSafety.markdown(localizer.string(key, arguments))
    }
}
