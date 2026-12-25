/// Findings of one module: code "<id>.<name>", message key "finding.<id>.<name>" (design 1.6 §1).
struct FindingFactory: Sendable {
    let module: ModuleID

    /// `Finding` sorts the subjects. `form` is the end of the key of a message that says the same code differently.
    func finding(
        _ name: String, _ severity: Severity, form: String = "", arguments: [TextArgument] = [],
        subjects: [ObjectRef] = []
    ) -> Finding {
        let code = FindingCode(module: module, name: name)
        return Finding(
            code: code, severity: severity,
            message: LocalizedText(key: "finding.\(code.rawValue)\(form)", arguments: arguments), subjects: subjects)
    }

    /// The part is there but could not be read; the analysis goes on without it.
    /// Arguments: the part and the `UnavailableReason`, the same one the report field gets.
    func partUnreadable(_ part: PartName, _ error: PartReadError) -> Finding {
        partUnreadable(part, reason: error.unavailableReason)
    }

    func partUnreadable(_ part: PartName, reason: UnavailableReason) -> Finding {
        partUnreadable(part, literal: reason.rawValue)
    }

    /// `literal` needs its words: `md.reason.<literal>`.
    func partUnreadable(_ part: PartName, literal: String) -> Finding {
        finding(
            "partUnreadable", .warning, arguments: [.part(part), .literal(literal)], subjects: [.part(part)])
    }
}
