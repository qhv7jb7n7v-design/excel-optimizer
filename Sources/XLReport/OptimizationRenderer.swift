import Foundation

/// The Markdown of `OptimizationReport` (design 2.2, section 7). Every value from the file goes through
/// `TextSafety.markdown`, every sensitive one through the redaction first (as `MarkdownRenderer` does).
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
        lines += l1(report)
        lines += ["## " + text("md.optimize.section.findings"), ""]
        lines += findings(report.findings, redaction)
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
            lines.append(
                "- "
                    + text(
                        "md.optimize.size.saved",
                        [.literal(localizer.byteCount(saved)), .literal(percent(saved, of: sizes.before))]))
            if let overhead = sizes.overhead {
                lines.append("- " + text("md.optimize.size.overhead", [.literal(localizer.byteCount(overhead))]))
            }
        }
        if let sha = report.sourceSHA256 { lines.append("- " + text("md.optimize.sha256", [.literal(sha)])) }
        if let codecs = report.codecs { lines.append("- " + text("md.optimize.codecs", [.literal(codecs)])) }
        return lines + [""]
    }

    private func operations(_ report: OptimizationReport) -> [String] {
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
        }
        return lines + [""]
    }

    private func figure(_ entry: OptimizationEntry) -> String {
        if entry.verdict == .nothingToGain { return localizer.string("md.optimize.op.nothingToGain") }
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

    private func l1(_ report: OptimizationReport) -> [String] {
        guard let l1 = report.l1 else { return [] }
        var lines = ["## " + text("md.optimize.section.l1"), ""]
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
        return lines + [""]
    }

    /// Grouped by severity, the worst first.
    private func findings(_ findings: [Finding], _ redaction: Redaction) -> [String] {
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
        }
    }

    private func names(_ confirmations: [WriteConfirmation]) -> String {
        confirmations.map(\.rawValue).joined(separator: ", ")
    }

    /// Tenths of a percent, rounded half up; "12.3 %" or "12,3 %".
    private func percent(_ part: Int64, of whole: Int64) -> String {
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
