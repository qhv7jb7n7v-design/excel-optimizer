import Foundation

@main
enum XLopt {
    static func main() {
        let outcome = CommandLineInterface.run(
            arguments: Array(CommandLine.arguments.dropFirst()),
            language: Language(environment: ProcessInfo.processInfo.environment))
        let stream = outcome.exitCode == 0 ? FileHandle.standardOutput : FileHandle.standardError
        stream.write(Data((outcome.message + "\n").utf8))
        exit(outcome.exitCode)
    }
}
