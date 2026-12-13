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
    var keyFile: String?  // set = the corpus profile
    var verbose = false
}

enum AnalyzeInvocation: Equatable {
    case help
    case run(AnalyzeOptions)
}

/// Our own parser: the errors of swift-argument-parser can't be translated (design 1.5 §4, НФТ-8).
/// `--name value`, `--name=value`, `--` ends the options, the only short option is `-h`.
enum ArgumentParser {
    private static let valued: Set<String> = ["--format", "--lang", "--out", "--key-file"]
    private static let flags: Set<String> = ["--corpus", "--verbose", "--help", "-h"]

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

    static func analyze(_ arguments: [String]) throws(UsageError) -> AnalyzeInvocation {
        var values: [String: String] = [:]
        var seen: Set<String> = []
        var files: [String] = []
        var rest = arguments[...]
        var optionsEnded = false

        while let argument = rest.popFirst() {
            if optionsEnded || !argument.hasPrefix("-") {
                files.append(argument)
                continue
            }
            if argument == "--" {
                optionsEnded = true
                continue
            }
            let parts = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(parts.first ?? "")
            let attached = parts.count > 1 ? String(parts[1]) : nil
            guard valued.contains(name) || flags.contains(name) else {
                throw UsageError("cli.error.unknownOption", name)
            }
            guard seen.insert(name == "-h" ? "--help" : name).inserted else {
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
            values[name] = value
        }

        var format: ReportFormat?
        if let text = values["--format"] {
            guard let known = ReportFormat(rawValue: text) else { throw UsageError("cli.error.badFormat") }
            format = known
        }
        if let text = values["--lang"], ReportLanguage(rawValue: text) == nil {
            throw UsageError("cli.error.badLanguage")
        }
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
                file: file, format: format ?? .md, out: values["--out"], keyFile: keyFile,
                verbose: seen.contains("--verbose")))
    }
}
