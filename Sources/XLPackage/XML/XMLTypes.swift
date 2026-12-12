public struct XMLName: Hashable, Sendable {
    public let namespace: XMLNamespace?  // nil = no namespace (plain attributes)
    public let localName: String

    public init(_ namespace: XMLNamespace?, _ localName: String) {
        self.namespace = namespace
        self.localName = localName
    }
}

public struct XMLNameID: Hashable, Sendable {
    public let rawValue: Int32
}

/// Names a handler cares about; interned once per parse with `xmlDictLookup` (ADR-0003, rule 8).
/// Names in an `.other` namespace never match.
public struct XMLVocabulary: Sendable {
    let names: [XMLName]
    private let ids: [XMLName: XMLNameID]

    public init(_ names: [XMLName]) {
        self.names = names
        var ids: [XMLName: XMLNameID] = [:]
        for (index, name) in names.enumerated() where ids[name] == nil {
            ids[name] = XMLNameID(rawValue: Int32(index))
        }
        self.ids = ids
    }

    public func id(of name: XMLName) -> XMLNameID? {
        ids[name]
    }
}

public enum XMLDirective: Sendable { case proceed, collectText, skipChildren, stop }

public protocol XMLEventHandler: AnyObject {
    func start(_ element: borrowing XMLStartElement) -> XMLDirective
    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective
    /// The whole text content of an element started with `.collectText`, delivered at its end;
    /// at most `maxTextAccumulationBytes` long. A nested `.collectText` inside it has no effect.
    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective
}

extension XMLEventHandler {
    public func end(_ name: XMLNameID?, depth: Int) -> XMLDirective { .proceed }
    public func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective { .proceed }
}

public struct XMLParseSummary: Sendable, Equatable {
    public let rootName: XMLName?
    public let rootConformance: Conformance?  // the part's variant (F-01, Strict requirement 3)
    public let stoppedEarly: Bool  // a handler returned .stop
    public let cancelled: Bool  // Task.isCancelled between chunks; the caller calls checkCancellation()
    public let bytesConsumed: Int64  // pulled from the source
}
