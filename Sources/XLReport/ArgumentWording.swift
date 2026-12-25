import XLCore
import XLModules

// The core puts codes into the arguments of a finding, and the JSON report keeps them. Here they become words
// before they go into a text (НФТ-8).

extension Localizer {
    func worded(_ text: LocalizedText) -> [TextArgument] {
        var arguments = text.arguments
        /// Replaces a code at `index`; `words` gives nil for a code it doesn't know, which then stays.
        func word(_ index: Int, _ words: (String) -> String?) {
            guard arguments.indices.contains(index), case .literal(let code) = arguments[index],
                let replacement = words(code)
            else { return }
            arguments[index] = .literal(replacement)
        }
        func named(_ prefix: String) -> (String) -> String? {
            { code in hasText(for: prefix + code) ? string(prefix + code) : nil }
        }

        /// The names of functions stay, `other` gets a word.
        func functions(_ names: String) -> String {
            names.split(separator: ", ").map { $0 == "other" ? string("md.gsheet.function.other") : String($0) }
                .joined(separator: ", ")
        }

        func googleKinds(_ codes: String) -> String {
            codes.split(separator: ", ").map { string("md.gsheet.kind.\($0)") }.joined(separator: "; ")
        }

        switch text.key {
        case "finding.F-01.formatRejected":
            // a failure of the disk is not a property of the file
            if arguments.indices.contains(1), case .literal(let reason) = arguments[1], reason.hasPrefix("io.") {
                word(0) { _ in string("md.rejection.io") }
            } else {
                word(0, named("md.rejection."))
            }
        case "finding.F-01.extensionMismatch":
            word(0, named("md.kind."))
        case "finding.A-02.partUnreadable", "finding.A-03.partUnreadable", "finding.A-05.partUnreadable",
            "finding.A-08.partUnreadable":
            word(1, named("md.reason."))
        case "finding.RANGE-001.keptVisible", "finding.RANGE-001.keptProtected", "finding.RANGE-002.keptVisible",
            "finding.RANGE-002.keptProtected":
            word(0, named("md.kept."))
        case "finding.A-08.brokenPlaces", "finding.A-08.uncheckedPlaces":
            word(1, named("md.a08.place."))
        case "finding.A-08.savedErrors":
            word(2) { codes in
                let errors = codes.split(separator: ", ").map { CellError(rawValue: String($0)) ?? .other }
                return errors.map(ReportWording(self).cellError).joined(separator: ", ")
            }
        case "finding.GSHEET-001.origin", "finding.GSHEET-001.originClean":
            word(0, named("md.gsheet.origin."))
        case "finding.GSHEET-001.mayNotOpen":
            word(2, googleKinds)
        case "finding.GSHEET-001.mayNotOpenInPlaces":
            word(1, named("md.a08.place."))
            word(3, googleKinds)
        case "finding.GSHEET-001.unknownFunctions", "finding.GSHEET-001.googleFunctions",
            "finding.GSHEET-001.unknownSaved":
            word(2, functions)
        case "finding.GSHEET-001.unknownInPlaces":
            word(1, named("md.a08.place."))
            word(3, functions)
        case "finding.GSHEET-001.frozenFormulas":
            word(3, functions)
        case "finding.RANGE-003.limitExceeded":
            word(1, named("md.ruleLimit."))
        case "finding.PKG-001.partSkipped":
            word(1, named("md.optimize.skip."))
        case "finding.PKG-003.partUnreadable", "finding.META-001.partUnreadable", "finding.NAME-001.partUnreadable",
            "finding.LINK-001.partUnreadable":
            word(1, named("md.reason."))
        case "finding.META-001.printerSettingsPresent":
            word(1, named("md.optimize.printer."))
        case "finding.A-02.styleCountMismatch":
            word(0) { styleCollections($0.split(separator: ", ").map(String.init)) }
        case "finding.A-03.formatMismatch":
            for index in 1...2 {
                word(index) { code in ImageFormat(rawValue: code).map(ReportWording(self).imageFormat) }
            }
        case "finding.moduleFailed":
            word(0) { code in
                let title = [
                    "A-01": "ui.section.weightMap", "A-02": "ui.section.structure", "A-03": "ui.section.images",
                    "A-04": "ui.section.styles", "A-06": "ui.module.names", "A-07": "ui.module.links",
                    "A-08": "md.module.A-08", "GSHEET-001": "md.module.GSHEET-001",
                    "A-09": "md.module.A-09",
                ][code]
                return title.map { string($0) }
            }
        default:
            break
        }
        return arguments
    }

    func styleCollections(_ names: [String]) -> String {
        let words = names.map { name in
            hasText(for: "md.a02.style.\(name)") ? string("md.a02.style.\(name)") : name
        }
        return words.joined(separator: ", ")
    }
}
