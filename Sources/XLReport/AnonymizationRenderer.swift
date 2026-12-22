import Foundation

/// The Markdown of `AnonymizationReport` (design 2.6, section 7). Names of parts and of markup go through
/// `TextSafety.markdown`; there is nothing else from the book to show.
public struct AnonymizationRenderer: Sendable {
    private let localizer: Localizer

    public init(language: ReportLanguage) {
        localizer = Localizer(language: language)
    }

    public func render(_ report: AnonymizationReport) -> String {
        var lines = ["# " + text("md.anonymize.title"), ""]
        if report.stability == .experimental { lines += ["> " + text("md.anonymize.experimental"), ""] }
        lines += ["## " + text("md.anonymize.section.result"), ""]
        lines += ["**" + text("md.anonymize.outcome.\(report.outcome.rawValue)") + "**", ""]
        if let refusal = report.refusal {
            lines.append(
                text("md.anonymize.refusal.\(refusal.code)", fallback: refusal.code))
            lines.append("")
            lines += refusal.parts.map { "- `" + TextSafety.markdown($0) + "`" }
            if !refusal.parts.isEmpty { lines.append("") }
        }
        if !report.writeBlockers.isEmpty {
            lines += [text("md.blockers"), ""]
            lines += report.writeBlockers.map { "- " + text("md.blocker.\($0.rawValue)") }
            lines.append("")
        }
        if !report.confirmationsRequired.isEmpty {
            lines += ["### " + text("md.optimize.section.confirmations"), ""]
            for confirmation in report.confirmationsRequired {
                let given = report.confirmationsGranted.contains(confirmation)
                let status = text(given ? "md.optimize.confirmation.given" : "md.optimize.confirmation.missing")
                lines.append(
                    "- `\(confirmation.rawValue)` — " + text("md.confirmation.\(confirmation.rawValue)") + " — "
                        + status)
            }
            lines.append("")
        }
        lines += counts(report)
        lines += replaced(report)
        lines += sizes(report)
        lines += audit(report)
        return lines.joined(separator: "\n")
    }

    private func counts(_ report: AnonymizationReport) -> [String] {
        guard report.partsTotal > 0 else { return [] }
        var lines = ["## " + text("md.anonymize.section.parts"), ""]
        lines.append("- " + text("md.anonymize.parts.total", [.integer(Int64(report.partsTotal))]))
        for entry in report.rewrittenByKind {
            lines.append(
                "- " + text("md.anonymize.parts.kind.\(entry.name)", [.integer(Int64(entry.count))]))
        }
        for entry in report.xmlByFamily {
            lines.append(
                "- "
                    + text(
                        "md.anonymize.parts.family",
                        [.literal(TextSafety.markdown(entry.name)), .integer(Int64(entry.count))]))
        }
        if report.scrubOpaque { lines.append("- " + text("md.anonymize.parts.scrub")) }
        return lines + [""]
    }

    private func replaced(_ report: AnonymizationReport) -> [String] {
        guard let replaced = report.replaced else { return [] }
        var lines = ["## " + text("md.anonymize.section.values"), ""]
        let entries: [(String, Int)] = [
            ("texts", replaced.texts), ("numbers", replaced.numbers), ("formulas", replaced.formulas),
            ("sheetNames", replaced.sheetNames), ("locations", replaced.locations),
        ]
        for (name, count) in entries {
            lines.append("- " + text("md.anonymize.values.\(name)", [.integer(Int64(count))]))
        }
        return lines + [""]
    }

    private func sizes(_ report: AnonymizationReport) -> [String] {
        guard report.sizes != nil || report.sourceSHA256 != nil else { return [] }
        var lines = ["## " + text("md.optimize.section.sizes"), ""]
        if let sizes = report.sizes {
            lines.append("- " + text("md.optimize.size.before", [.literal(localizer.byteCount(sizes.before))]))
            if let after = sizes.after {
                lines.append("- " + text("md.optimize.size.after", [.literal(localizer.byteCount(after))]))
            }
        }
        if let sha = report.sourceSHA256 { lines.append("- " + text("md.optimize.sha256", [.literal(sha)])) }
        if let sha = report.resultSHA256 { lines.append("- " + text("md.anonymize.sha256", [.literal(sha)])) }
        return lines + [""]
    }

    private func audit(_ report: AnonymizationReport) -> [String] {
        var lines: [String] = []
        if let l1 = report.l1 {
            lines += ["## " + text("md.optimize.section.l1"), ""]
            if l1.passed {
                lines.append(text("md.optimize.l1.passed", [.integer(Int64(l1.partsChecked))]))
            } else {
                lines.append(text("md.optimize.l1.failed"))
                for failure in l1.failures {
                    lines.append(
                        "- "
                            + text(
                                "md.optimize.l1.failure",
                                [.literal(failure.check.rawValue), .literal(failure.reason.rawValue)]))
                }
            }
            lines.append("")
        }
        guard report.l1 != nil || !report.auditFailures.isEmpty || !report.keptTextLike.isEmpty else { return lines }
        lines += ["## " + text("md.anonymize.section.audit"), ""]
        if report.auditFailures.isEmpty {
            lines.append(text("md.anonymize.audit.passed"))
        } else {
            lines.append(text("md.anonymize.audit.failed"))
            for failure in report.auditFailures {
                lines.append(
                    "- "
                        + text(
                            "md.anonymize.audit.failure",
                            [
                                .literal(failure.code), .literal(TextSafety.markdown(failure.part ?? "—")),
                                .integer(Int64(failure.count)),
                            ]))
            }
        }
        if report.auditSampled { lines += ["", text("md.anonymize.audit.sampled")] }
        if !report.keptTextLike.isEmpty {
            lines += ["", text("md.anonymize.audit.kept")]
            for entry in report.keptTextLike {
                lines.append(
                    "- `\(TextSafety.markdown(entry.element))/@\(TextSafety.markdown(entry.attribute))` — "
                        + text("md.anonymize.audit.keptCount", [.integer(Int64(entry.count))]))
            }
        }
        return lines + [""]
    }

    private func text(_ key: String, _ arguments: [TextArgument] = [], fallback: String? = nil) -> String {
        if let fallback, !localizer.hasText(for: key) { return fallback }
        return TextSafety.markdown(localizer.string(key, arguments))
    }
}
