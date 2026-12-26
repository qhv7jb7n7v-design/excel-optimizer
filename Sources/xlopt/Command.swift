import Foundation
import XLReport

enum Command: String, CaseIterable {
    case analyze, optimize, repair, adapt, anonymize, validate
}

extension ReportLanguage {
    /// Follows the usual POSIX precedence: LC_ALL, LC_MESSAGES, LANG.
    init(environment: [String: String]) {
        let locale = ["LC_ALL", "LC_MESSAGES", "LANG"].compactMap { environment[$0] }.first { !$0.isEmpty }
        self = locale?.hasPrefix("ru") == true ? .ru : .en
    }
}

/// What the process prints and how it ends.
struct Outcome: Equatable {
    var exitCode: Int32
    var output = Data()  // standard output: the report or the help
    var errors: [String] = []  // standard error
    /// For standard error when standard output does not take `output`: the report is lost, but there is a copy.
    var outputErrors: [String] = []
}

enum ExitCode {
    static let success: Int32 = 0
    static let rejected: Int32 = 2
    static let moduleFailed: Int32 = 3
    static let blocked: Int32 = 4  // `optimize`, `repair`, `adapt`: the book may not be written
    static let confirmationRequired: Int32 = 5  // the same: a confirmation is missing
    /// `optimize`, `repair`, `adapt`: a check refused the result, nothing is written; `validate`: there are differences.
    static let validationFailed: Int32 = 6
    static let usage: Int32 = 64  // EX_USAGE
    static let software: Int32 = 70  // EX_SOFTWARE
    static let cannotCreate: Int32 = 73  // EX_CANTCREAT: `optimize`, `anonymize`: there is no copy
    /// EX_IOERR; `optimize`, `anonymize`: the copy is written, the report or the list is not.
    static let reportLost: Int32 = 74
    static let interrupted: Int32 = 130  // by SIGINT; `Interrupts` puts in the number of another signal
}

/// The words of the CLI in one language, and the errors made of them.
struct Messages: Sendable {
    let localizer: Localizer

    init(_ language: ReportLanguage) {
        localizer = Localizer(language: language)
    }

    /// Values go in as one line without control characters: an argument must not drive the terminal.
    func text(_ key: String, _ values: [String] = []) -> String {
        localizer.string(key, values.map { .literal(TextSafety.line($0)) })
    }

    func error(_ key: String, _ values: [String] = []) -> String {
        "xlopt: " + text(key, values)
    }

    func usageError(_ error: UsageError, help: String = "cli.usage") -> Outcome {
        Outcome(exitCode: ExitCode.usage, errors: [self.error(error.key, error.values), text(help)])
    }

    func help(_ key: String) -> Outcome {
        Outcome(exitCode: ExitCode.success, output: Data((text(key) + "\n").utf8))
    }
}

enum CommandLineInterface {
    /// Runs one invocation. `diagnostics` receives the lines of `--verbose` and warnings as they happen;
    /// cancelling the task gives exit code 130 and no report.
    static func run(
        arguments: [String], environment: [String: String],
        diagnostics: @escaping @Sendable (String) -> Void = { _ in }
    ) async -> Outcome {
        let language = ArgumentParser.language(of: arguments) ?? ReportLanguage(environment: environment)
        let messages = Messages(language)
        guard let first = arguments.first else {
            return messages.usageError(UsageError("cli.error.noCommand"))
        }
        do throws(UsageError) {
            switch try ArgumentParser.general(arguments) {
            case .help: return messages.help("cli.usage")
            case .version: return Outcome(exitCode: ExitCode.success, output: Data("xlopt \(xloptVersion)\n".utf8))
            case nil: break
            }
        } catch {
            return messages.usageError(error)
        }
        guard let command = Command(rawValue: first) else {
            let key = first.hasPrefix("-") ? "cli.error.unknownOption" : "cli.error.unknownCommand"
            return messages.usageError(UsageError(key, first))
        }
        switch command {
        case .analyze:
            do throws(UsageError) {
                switch try ArgumentParser.analyze(Array(arguments.dropFirst())) {
                case .help: return messages.help("cli.usage.analyze")
                case .run(let options):
                    return await AnalyzeCommand(options: options, messages: messages, diagnostics: diagnostics).run()
                }
            } catch {
                return messages.usageError(error, help: "cli.usage.analyze")
            }
        case .optimize:
            do throws(UsageError) {
                switch try ArgumentParser.optimize(Array(arguments.dropFirst())) {
                case .help: return messages.help("cli.usage.optimize")
                case .run(let options):
                    return await OptimizeCommand(options: options, messages: messages, diagnostics: diagnostics).run()
                }
            } catch {
                return messages.usageError(error, help: "cli.usage.optimize")
            }
        case .repair, .adapt:
            let help = "cli.usage.\(command.rawValue)"
            do throws(UsageError) {
                let mode: ContentMode = command == .adapt ? .adapt : .repair
                switch try ArgumentParser.repair(Array(arguments.dropFirst()), mode: mode) {
                case .help: return messages.help(help)
                case .run(let options):
                    return await RepairCommand(options: options, messages: messages, diagnostics: diagnostics).run()
                }
            } catch {
                return messages.usageError(error, help: help)
            }
        case .anonymize:
            do throws(UsageError) {
                switch try ArgumentParser.anonymize(Array(arguments.dropFirst())) {
                case .help: return messages.help("cli.usage.anonymize")
                case .run(let options):
                    return await AnonymizeCommand(options: options, messages: messages, diagnostics: diagnostics).run()
                }
            } catch {
                return messages.usageError(error, help: "cli.usage.anonymize")
            }
        case .validate:
            do throws(UsageError) {
                switch try ArgumentParser.validate(Array(arguments.dropFirst())) {
                case .help: return messages.help("cli.usage.validate")
                case .run(let options):
                    return await ValidateCommand(options: options, messages: messages, diagnostics: diagnostics).run()
                }
            } catch {
                return messages.usageError(error, help: "cli.usage.validate")
            }
        }
    }
}
