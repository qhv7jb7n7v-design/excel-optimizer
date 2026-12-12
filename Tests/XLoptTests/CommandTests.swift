import Testing

@testable import xlopt

@Suite struct CommandTests {
    @Test(arguments: ["analyze", "optimize", "validate", "anonymize"])
    func commandsAreNotImplementedYet(name: String) {
        let outcome = CommandLineInterface.run(arguments: [name], language: .english)
        #expect(outcome == Outcome(exitCode: 69, message: "xlopt \(name): not implemented"))
    }

    @Test func unknownCommandIsAUsageError() {
        #expect(CommandLineInterface.run(arguments: ["shrink"], language: .russian).exitCode == 64)
    }

    @Test func languageFollowsLocale() {
        #expect(Language(environment: ["LANG": "ru_RU.UTF-8"]) == .russian)
        #expect(Language(environment: ["LC_ALL": "en_US.UTF-8", "LANG": "ru_RU.UTF-8"]) == .english)
    }
}
