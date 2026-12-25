import XLReport

/// An error of the command line, as a key of `CLI.xcstrings` with its values.
struct UsageError: Error, Equatable {
    let key: String
    let values: [String]

    init(_ key: String, _ values: String...) {
        self.key = key
        self.values = values
    }
}

enum ReportFormat: String {
    case md, json
}

struct AnalyzeOptions: Equatable {
    var file: String
    var format = ReportFormat.md
    var out: String?
    var overwrite = false
    var keyFile: String?  // set = the corpus profile
    var verbose = false
}

enum GeneralInvocation: Equatable {
    case help, version
}

enum AnalyzeInvocation: Equatable {
    case help
    case run(AnalyzeOptions)
}

struct OptimizeOptions: Equatable {
    var file: String
    var out: String?
    /// `OpportunityID` or `ModuleID`, as typed; unknown ones are refused once the optimizers are known.
    var only: [String] = []
    var skip: [String] = []
    var confirm: [WriteConfirmation] = []
    var overwrite = false
    var dryRun = false
    var format = ReportFormat.md
    var report: String?
    var removedList: String?
    var verbose = false
}

enum OptimizeInvocation: Equatable {
    case help
    case run(OptimizeOptions)
}

struct AnonymizeArguments: Equatable {
    var file: String
    var out: String
    var keyFile: String?
    var scrubOpaque = false
    var confirm: [WriteConfirmation] = []
    var overwrite = false
    var format = ReportFormat.md
    var report: String?
    var verbose = false
}

enum AnonymizeInvocation: Equatable {
    case help
    case run(AnonymizeArguments)
}

struct ValidateOptions: Equatable {
    var source: String
    var copy: String
    var format = ReportFormat.md
    var report: String?
    var removedList: String?
    var overwrite = false
    var verbose = false
}

enum ValidateInvocation: Equatable {
    case help
    case run(ValidateOptions)
}

/// Our own parser: the errors of swift-argument-parser can't be translated (design 1.5 §4, НФТ-8).
/// `--name value`, `--name=value`, `--` ends the options, the only short option is `-h`.
enum ArgumentParser {
    /// `--lang`, looked up before parsing so that the errors of parsing are in that language.
    static func language(of arguments: [String]) -> ReportLanguage? {
        let options = arguments.prefix { $0 != "--" }
        for (index, argument) in zip(options.indices, options) {
            if argument.hasPrefix("--lang=") { return ReportLanguage(rawValue: String(argument.dropFirst(7))) }
            if argument == "--lang", options.indices.contains(index + 1) {
                return ReportLanguage(rawValue: options[index + 1])
            }
        }
        return nil
    }

    /// The words of the command line, sorted out by name. Which names exist is the command's business.
    struct Scanned {
        var values: [String: String] = [:]
        /// The values of the options that may be given more than once, in the order given.
        var repeated: [String: [String]] = [:]
        var seen: Set<String> = []
        var files: [String] = []
    }

    static func scan(
        _ arguments: [String], valued: Set<String>, flags: Set<String>, repeatable: Set<String> = []
    ) throws(UsageError) -> Scanned {
        var scanned = Scanned()
        var rest = arguments[...]
        var optionsEnded = false

        while let argument = rest.popFirst() {
            if optionsEnded || !argument.hasPrefix("-") {
                scanned.files.append(argument)
                continue
            }
            if argument == "--" {
                optionsEnded = true
                continue
            }
            let parts = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(parts.first ?? "")
            let attached = parts.count > 1 ? String(parts[1]) : nil
            guard valued.contains(name) || flags.contains(name) || repeatable.contains(name) else {
                throw UsageError("cli.error.unknownOption", name)
            }
            guard scanned.seen.insert(name == "-h" ? "--help" : name).inserted || repeatable.contains(name) else {
                throw UsageError("cli.error.repeatedOption", name)
            }
            if flags.contains(name) {
                guard attached == nil else { throw UsageError("cli.error.unexpectedValue", name) }
                continue
            }
            var value = attached
            // a following option is not a value: `--out --verbose` is a forgotten path
            if value == nil, let next = rest.first, !next.hasPrefix("-") {
                value = next
                rest = rest.dropFirst()
            }
            guard let value, !value.isEmpty else { throw UsageError("cli.error.missingValue", name) }
            if repeatable.contains(name) {
                scanned.repeated[name, default: []].append(value)
            } else {
                scanned.values[name] = value
            }
        }
        return scanned
    }

    static func reportFormat(_ scanned: Scanned) throws(UsageError) -> ReportFormat? {
        var format: ReportFormat?
        if let text = scanned.values["--format"] {
            guard let known = ReportFormat(rawValue: text) else { throw UsageError("cli.error.badFormat") }
            format = known
        }
        if let text = scanned.values["--lang"], ReportLanguage(rawValue: text) == nil {
            throw UsageError("cli.error.badLanguage")
        }
        return format
    }

    /// `--only a,b`: no empty item, no repeat of the option (the scan refuses that).
    static func list(_ name: String, in scanned: Scanned) throws(UsageError) -> [String] {
        let texts = scanned.repeated[name] ?? scanned.values[name].map { [$0] } ?? []
        let items = texts.flatMap { $0.split(separator: ",", omittingEmptySubsequences: false).map(String.init) }
        guard !items.contains(where: \.isEmpty) else { throw UsageError("cli.error.missingValue", name) }
        var seen: Set<String> = []
        return items.filter { seen.insert($0).inserted }
    }

    /// `--help` and `--version` without a command, in the language of `--lang`; nil: neither is asked for.
    static func general(_ arguments: [String]) throws(UsageError) -> GeneralInvocation? {
        let flags: Set<String> = ["--help", "-h", "--version"]
        guard arguments.first?.hasPrefix("-") == true, arguments.contains(where: flags.contains) else { return nil }
        let scanned = try scan(arguments, valued: ["--lang"], flags: flags)
        _ = try reportFormat(scanned)
        if let extra = scanned.files.first { throw UsageError("cli.error.extraArgument", extra) }
        guard scanned.seen.isDisjoint(with: ["--version"]) || !scanned.seen.contains("--help") else {
            throw UsageError("cli.error.extraArgument", "--version")
        }
        return scanned.seen.contains("--version") ? .version : .help
    }

    static func optimize(_ arguments: [String]) throws(UsageError) -> OptimizeInvocation {
        let scanned = try scan(
            arguments,
            valued: ["--out", "--only", "--skip", "--confirm", "--format", "--report", "--removed-list", "--lang"],
            flags: ["--overwrite", "--dry-run", "--verbose", "--help", "-h"])
        let format = try reportFormat(scanned)
        var confirmations: [WriteConfirmation] = []
        for name in try list("--confirm", in: scanned) {
            guard let known = WriteConfirmation(rawValue: name) else {
                let names = WriteConfirmation.allCases.map(\.rawValue).joined(separator: ", ")
                throw UsageError("cli.error.unknownConfirmation", name, names)
            }
            confirmations.append(known)
        }
        if scanned.seen.contains("--help") { return .help }

        guard let file = scanned.files.first, !file.isEmpty else { throw UsageError("cli.error.missingFile") }
        if scanned.files.count > 1 { throw UsageError("cli.error.extraArgument", scanned.files[1]) }
        let dryRun = scanned.seen.contains("--dry-run")
        let out = scanned.values["--out"]
        if dryRun {
            if out != nil { throw UsageError("cli.error.dryRunWithOut") }
            if scanned.seen.contains("--overwrite"), scanned.values["--report"] == nil {
                throw UsageError("cli.error.dryRunWithOverwrite")
            }
            if scanned.values["--removed-list"] != nil { throw UsageError("cli.error.dryRunWithRemovedList") }
        } else if out == nil {
            throw UsageError("cli.error.outRequired")
        }
        return .run(
            OptimizeOptions(
                file: file, out: out, only: try list("--only", in: scanned), skip: try list("--skip", in: scanned),
                confirm: confirmations, overwrite: scanned.seen.contains("--overwrite"), dryRun: dryRun,
                format: format ?? .md, report: scanned.values["--report"],
                removedList: scanned.values["--removed-list"], verbose: scanned.seen.contains("--verbose")))
    }

    static func anonymize(_ arguments: [String]) throws(UsageError) -> AnonymizeInvocation {
        let scanned = try scan(
            arguments, valued: ["--out", "--key-file", "--confirm", "--format", "--report", "--lang"],
            flags: ["--scrub-opaque", "--overwrite", "--verbose", "--help", "-h"])
        let format = try reportFormat(scanned)
        var confirmations: [WriteConfirmation] = []
        for name in try list("--confirm", in: scanned) {
            // the only confirmation the anonymizer asks for (design 2.6, П-4)
            guard let known = WriteConfirmation(rawValue: name), known == .signedPackage else {
                throw UsageError("cli.anonymize.error.unknownConfirmation", name)
            }
            confirmations.append(known)
        }
        if scanned.seen.contains("--help") { return .help }

        guard let file = scanned.files.first, !file.isEmpty else { throw UsageError("cli.error.missingFile") }
        if scanned.files.count > 1 { throw UsageError("cli.error.extraArgument", scanned.files[1]) }
        // no name by default: one made of the source's would carry it into the copy
        guard let out = scanned.values["--out"] else { throw UsageError("cli.anonymize.error.outRequired") }
        return .run(
            AnonymizeArguments(
                file: file, out: out, keyFile: scanned.values["--key-file"],
                scrubOpaque: scanned.seen.contains("--scrub-opaque"), confirm: confirmations,
                overwrite: scanned.seen.contains("--overwrite"), format: format ?? .md,
                report: scanned.values["--report"], verbose: scanned.seen.contains("--verbose")))
    }

    static func validate(_ arguments: [String]) throws(UsageError) -> ValidateInvocation {
        let scanned = try scan(
            arguments, valued: ["--format", "--report", "--removed-list", "--lang"],
            flags: ["--overwrite", "--verbose", "--help", "-h"])
        let format = try reportFormat(scanned)
        if scanned.seen.contains("--help") { return .help }

        let files = scanned.files
        guard let source = files.first, !source.isEmpty else { throw UsageError("cli.error.missingFile") }
        guard files.count > 1, !files[1].isEmpty else { throw UsageError("cli.validate.error.missingCopy") }
        if files.count > 2 { throw UsageError("cli.error.extraArgument", files[2]) }
        return .run(
            ValidateOptions(
                source: source, copy: files[1], format: format ?? .md, report: scanned.values["--report"],
                removedList: scanned.values["--removed-list"], overwrite: scanned.seen.contains("--overwrite"),
                verbose: scanned.seen.contains("--verbose")))
    }

    static func analyze(_ arguments: [String]) throws(UsageError) -> AnalyzeInvocation {
        let scanned = try scan(
            arguments, valued: ["--format", "--lang", "--out", "--key-file"],
            flags: ["--corpus", "--overwrite", "--verbose", "--help", "-h"])
        let values = scanned.values
        let seen = scanned.seen
        let files = scanned.files
        let format = try reportFormat(scanned)
        if seen.contains("--help") { return .help }

        guard let file = files.first, !file.isEmpty else { throw UsageError("cli.error.missingFile") }
        if files.count > 1 { throw UsageError("cli.error.extraArgument", files[1]) }
        let corpus = seen.contains("--corpus")
        let keyFile = values["--key-file"]
        if corpus {
            if keyFile == nil { throw UsageError("cli.error.corpusNeedsKey") }
            if format != .json { throw UsageError("cli.error.corpusNeedsJSON") }
        } else if keyFile != nil {
            throw UsageError("cli.error.keyWithoutCorpus")
        }
        return .run(
            AnalyzeOptions(
                file: file, format: format ?? .md, out: values["--out"], overwrite: seen.contains("--overwrite"),
                keyFile: keyFile,
                verbose: seen.contains("--verbose")))
    }
}
