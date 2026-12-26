import Darwin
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
        Interrupts.cleanUp()
        for line in outcome.errors { writeError(line) }
        var code = Interrupts.exitCode(of: outcome)
        // a closed pipe must not end the process before it says that there is a copy
        if !outcome.outputErrors.isEmpty { signal(SIGPIPE, SIG_IGN) }
        do {
            try FileHandle.standardOutput.write(contentsOf: outcome.output)
        } catch {
            code = outcome.outputErrors.isEmpty ? ExitCode.cannotCreate : ExitCode.reportLost
            for line in outcome.outputErrors { writeError(line) }
        }
        // alive to the end: a second signal must work while the report is stuck in a pipe
        withExtendedLifetime(interrupts) { exit(code) }
    }

    private static func writeError(_ line: String) {
        try? FileHandle.standardError.write(contentsOf: Data((line + "\n").utf8))
    }
}
