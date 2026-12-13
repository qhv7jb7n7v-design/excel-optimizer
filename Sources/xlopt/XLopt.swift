import Foundation

@main
enum XLopt {
    static func main() async {
        let work = Task {
            await CommandLineInterface.run(
                arguments: Array(CommandLine.arguments.dropFirst()),
                environment: ProcessInfo.processInfo.environment,
                diagnostics: { writeError($0) })
        }
        let interrupts = Interrupts.cancel(work)
        let outcome = await work.value
        for line in outcome.errors { writeError(line) }
        var code = outcome.exitCode
        do {
            try FileHandle.standardOutput.write(contentsOf: outcome.output)
        } catch {
            code = ExitCode.cannotCreate
        }
        // alive to the end: a second SIGINT must work while the report is stuck in a pipe
        withExtendedLifetime(interrupts) { exit(code) }
    }

    private static func writeError(_ line: String) {
        try? FileHandle.standardError.write(contentsOf: Data((line + "\n").utf8))
    }
}
