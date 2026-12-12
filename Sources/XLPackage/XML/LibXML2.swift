import CXML

enum LibXML2 {
    /// The only global state the package sets (ADR-0003, rule 4): parser initialisation and an
    /// external entity loader that always refuses. Runs once, before the first parse.
    static let ensureInitialized: Void = {
        xmlInitParser()
        xmlSetExternalEntityLoader { _, _, _ in nil }
    }()
}
