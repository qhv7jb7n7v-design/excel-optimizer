import XLCore
import XLReport

/// The words of the result check (L1), for the report "before / after" and for the error screen.
struct ResultWording: Sendable {
    let localizer: Localizer

    init(language: ReportLanguage) {
        localizer = Localizer(language: language)
    }

    func label(_ check: L1Check) -> String {
        localizer.string("ui.optimize.l1.\(check.rawValue)")
    }

    func reason(_ reason: L1Reason) -> String {
        let key = "ui.optimize.l1.reason.\(reason.rawValue)"
        return localizer.hasText(for: key) ? localizer.string(key) : TextSafety.line(reason.rawValue)
    }

    /// "Connections and content types: a part has no content type (xl/worksheets/sheet1.xml)".
    func line(_ failure: L1Failure) -> String {
        var text = reason(failure.reason)
        if !failure.subjects.isEmpty {
            text = localizer.string(
                "ui.optimize.failure.detail.subjects",
                [.literal(text), .literal(failure.subjects.map(describe).joined(separator: ", "))])
        }
        return localizer.string(
            "ui.optimize.failure.detail.check", [.literal(label(failure.check)), .literal(text)])
    }

    private func describe(_ subject: ObjectRef) -> String {
        switch subject {
        case .part(let part), .sheet(.part(let part)):
            TextSafety.line(part.rawValue)
        case .sheet(.tabIndex(let index)):
            localizer.string("md.subject.tab", [.integer(Int64(index) + 1)])
        case .relationship(let source, let id):
            TextSafety.line(localizer.string("md.subject.relationship", [.literal(id), .part(source)]))
        case .imageUsage(let source, let id):
            TextSafety.line(localizer.string("md.subject.image", [.literal(id), .part(source)]))
        case .cellRange(let key, let ref):
            TextSafety.line(localizer.cellRange(key, ref))
        }
    }
}
