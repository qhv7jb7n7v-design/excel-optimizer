import XLPackage

/// The names and links of a workbook as L2 compares them (design 4.2, 7.2, item 1): its own reading of
/// `xl/workbook.xml`, in digests. Of the plan only the positions that go are used.
struct BookForm: Sendable, Equatable {
    struct Name: Sendable, Equatable {
        /// Tag and body, byte for byte, with the numbers of the source.
        let digest: L2ItemDigest
        /// `RemovedNames.hash` of the name.
        let text: UInt64
    }

    var names: [Name] = []
    /// `externalReference` elements.
    var references: [L2ItemDigest] = []
    /// `definedNames` (0) and `externalReferences` (1), as far as the part has them.
    var lists: Set<Int> = []
    /// What the two lists hold besides their entries.
    var frames: [[UInt8]] = [[], []]
    /// Every other byte of the part.
    var outside: [UInt8] = []

    static func read(
        _ source: any ByteSource, targets: LinkTargets?, limits: ReadLimits
    ) throws(SheetFormError) -> BookForm {
        let handler = L2PartHandler(targets: targets, tap: L2SourceTap(source), readsLists: true)
        try handler.run(limits: limits)
        return handler.form
    }

    /// What `copy` has other than this workbook without the names and links at these positions.
    func differences(in copy: BookForm, names removedNames: Set<Int>, links removedLinks: Set<Int>) -> [L2Check] {
        var found: [L2Check] = []
        if outside != copy.outside { found.append(.otherElements) }
        if !Self.isRest(copy.names, of: names, without: removedNames) || !keepsList(0, in: copy, copy.names.isEmpty) {
            found.append(.definedNames)
        }
        if !Self.isRest(copy.references, of: references, without: removedLinks)
            || !keepsList(1, in: copy, copy.references.isEmpty)
        {
            found.append(.externalLinks)
        }
        return found
    }

    private static func isRest<Item: Equatable>(_ copy: [Item], of source: [Item], without removed: Set<Int>) -> Bool {
        guard removed.allSatisfy(source.indices.contains), source.count - removed.count == copy.count else {
            return false
        }
        var next = 0
        for index in source.indices where !removed.contains(index) {
            guard source[index] == copy[next] else { return false }
            next += 1
        }
        return true
    }

    /// A list goes only when nothing is left in it.
    private func keepsList(_ list: Int, in copy: BookForm, _ isEmpty: Bool) -> Bool {
        if copy.lists.contains(list) { return lists.contains(list) && frames[list] == copy.frames[list] }
        return !lists.contains(list) || isEmpty
    }
}

/// The parts of the external links in their order, from the workbook and its `.rels`.
enum BookLinks {
    /// - Returns: nil for a reference that leads to no part.
    static func read(
        _ workbook: PartName, in package: ZipPackage, limits: ReadLimits
    ) throws(SheetFormError) -> [PartName?] {
        let handler = Handler()
        do throws(PartReadError) {
            let summary = try XMLReader(vocabulary: Handler.vocabulary, limits: limits)
                .parse(try package.stream(workbook), handler: handler)
            guard !summary.cancelled else { throw .missing }
            guard !handler.ids.isEmpty else { return [] }
            guard let rels = package.index.entry(for: workbook.relationshipsPart)?.part else { throw .missing }
            var parts: [String: PartName] = [:]
            for relationship in try PackageGraphBuilder.readRelationships(package, part: rels, limits: limits)
            where relationship.kind.rawValue == "externalLink" {
                if case .part(let part) = relationship.target { parts[relationship.id] = part }
            }
            return handler.ids.map { $0.flatMap { parts[$0] } }
        } catch {
            if Task.isCancelled { throw .cancelled }
            throw .unreadable(row: nil)
        }
    }

    private final class Handler: XMLEventHandler {
        private static let reference = XMLName(.spreadsheetML, "externalReference")
        private static let id = XMLName(.officeRelationships, "id")
        static let vocabulary = XMLVocabulary([reference, id])
        private let referenceID = vocabulary.id(of: reference)
        private let relationshipID = vocabulary.id(of: id)
        private(set) var ids: [String?] = []

        func start(_ element: borrowing XMLStartElement) -> XMLDirective {
            if let name = element.name, name == referenceID {
                ids.append(relationshipID.flatMap { element.attribute($0) })
            }
            return .proceed
        }
    }
}

/// The names of the workbook at some positions, in lower case: for the forms of a macro project, which have no words.
enum BookNameTexts {
    /// Whether code that cannot be read may call one of the names at `positions` and work. Not if each of them holds
    /// `#REF!` or refers to another book. What a name is, is read here: the plan may be wrong about it.
    static func anyMayBeCalled(
        _ positions: Set<Int>, _ source: any ByteSource, limits: ReadLimits
    ) throws(SheetFormError) -> Bool {
        let handler = KindHandler(positions)
        do throws(PartReadError) {
            _ = try XMLReader(vocabulary: KindHandler.vocabulary, limits: limits).parse(source, handler: handler)
        } catch {
            if Task.isCancelled { throw .cancelled }
            throw .unreadable(row: nil)
        }
        if Task.isCancelled { throw .cancelled }
        return handler.isFound
    }

    static func isDead(_ body: String) -> Bool {
        var body = body
        return body.withUTF8 { bytes in
            let error = Array("#REF!".utf8)
            if bytes.indices.contains(where: { bytes[$0] == error[0] && bytes[$0...].starts(with: error) }) {
                return true
            }
            var isOfAnotherBook = false
            L2Formula.scan(bytes, word: { _ in }, number: { number, _ in if number > 0 { isOfAnotherBook = true } })
            return isOfAnotherBook
        }
    }

    private final class KindHandler: XMLEventHandler {
        private static let item = XMLName(.spreadsheetML, "definedName")
        private static let macro = ["function", "vbProcedure", "xlm"].map { XMLName(nil, $0) }
        static let vocabulary = XMLVocabulary([item] + macro)
        private let itemID = vocabulary.id(of: item)
        private let macroIDs = macro.compactMap(vocabulary.id(of:))
        private let positions: Set<Int>
        private var next = 0
        private var isOpen = false
        private(set) var isFound = false

        init(_ positions: Set<Int>) {
            self.positions = positions
        }

        func start(_ element: borrowing XMLStartElement) -> XMLDirective {
            guard let name = element.name, name == itemID else { return .proceed }
            defer { next += 1 }
            guard positions.contains(next) else { return .proceed }
            for flag in macroIDs {
                if let value = element.attribute(flag), value != "0", value != "false" { isFound = true }
            }
            isOpen = true
            return isFound ? .stop : .collectText
        }

        func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
            isOpen = false
            if !BookNameTexts.isDead(value) { isFound = true }
            return isFound ? .stop : .proceed
        }

        func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
            // no text at all
            if isOpen, name == itemID { isFound = true }
            return isFound ? .stop : .proceed
        }
    }

    static func read(
        _ positions: Set<Int>, _ source: any ByteSource, limits: ReadLimits
    ) throws(SheetFormError) -> [String] {
        let handler = Handler(positions)
        do throws(PartReadError) {
            let summary = try XMLReader(vocabulary: Handler.vocabulary, limits: limits).parse(source, handler: handler)
            guard !summary.cancelled else { throw .missing }
        } catch {
            if Task.isCancelled { throw .cancelled }
            throw .unreadable(row: nil)
        }
        return handler.names
    }

    private final class Handler: XMLEventHandler {
        private static let item = XMLName(.spreadsheetML, "definedName")
        private static let name = XMLName(nil, "name")
        static let vocabulary = XMLVocabulary([item, name])
        private let itemID = vocabulary.id(of: item)
        private let nameID = vocabulary.id(of: name)
        private let positions: Set<Int>
        private var next = 0
        private(set) var names: [String] = []

        init(_ positions: Set<Int>) {
            self.positions = positions
        }

        func start(_ element: borrowing XMLStartElement) -> XMLDirective {
            guard let name = element.name, name == itemID else { return .proceed }
            if positions.contains(next), let text = nameID.flatMap({ element.attribute($0) }) {
                names.append(text.lowercased())
            }
            next += 1
            return .proceed
        }
    }
}
