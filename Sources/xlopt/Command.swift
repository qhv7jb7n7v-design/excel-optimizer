/// Command line surface of `xlopt`. The commands themselves arrive with the following tasks.
enum Command: String, CaseIterable {
    case analyze, optimize, validate, anonymize
}

enum Language {
    case russian, english

    /// Follows the usual POSIX precedence: LC_ALL, LC_MESSAGES, LANG.
    init(environment: [String: String]) {
        let locale = ["LC_ALL", "LC_MESSAGES", "LANG"].compactMap { environment[$0] }.first { !$0.isEmpty }
        self = locale?.hasPrefix("ru") == true ? .russian : .english
    }
}

struct Outcome: Equatable {
    let exitCode: Int32
    let message: String
}

enum CommandLineInterface {
    static let usageError: Int32 = 64  // EX_USAGE
    static let notImplemented: Int32 = 69  // EX_UNAVAILABLE

    static func run(arguments: [String], language: Language) -> Outcome {
        let names = Command.allCases.map(\.rawValue).joined(separator: " | ")
        let usage =
            switch language {
            case .russian: "Использование: xlopt <команда>\nКоманды: \(names)"
            case .english: "Usage: xlopt <command>\nCommands: \(names)"
            }
        guard let first = arguments.first else {
            return Outcome(exitCode: usageError, message: usage)
        }
        if first == "--help" || first == "-h" {
            return Outcome(exitCode: 0, message: usage)
        }
        guard let command = Command(rawValue: first) else {
            return Outcome(exitCode: usageError, message: usage)
        }
        let message =
            switch language {
            case .russian: "xlopt \(command.rawValue): не реализовано"
            case .english: "xlopt \(command.rawValue): not implemented"
            }
        return Outcome(exitCode: notImplemented, message: message)
    }
}
