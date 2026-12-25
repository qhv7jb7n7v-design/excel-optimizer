import Foundation
import XLCore
import XLReport

extension Localizer {
    /// The text of an interface key (design 1.7 §4).
    func t(_ key: UIKey, _ arguments: [TextArgument] = []) -> String {
        string(key.rawValue, arguments)
    }

    /// The language of the app, from what the bundle offers and the system prefers.
    static var app: Localizer {
        Localizer(language: ReportLanguage(preferred: Bundle.main.preferredLocalizations))
    }
}

/// The words of the intake and analysis screens.
struct IntakeText {
    let localizer: Localizer

    func notice(_ notice: IntakeNotice) -> String {
        switch notice {
        case .folder: localizer.t(.intakeFolder)
        case .notAFile: localizer.t(.intakeNotAFile)
        case .analysisFailed: localizer.t(.intakeAnalysisFailed)
        }
    }

    func openedFirst(of count: Int) -> String {
        localizer.t(.intakeOpenedFirst, [.integer(Int64(count))])
    }

    func stage(_ stage: AnalysisProgress.Stage) -> String {
        switch stage {
        case .checkingFormat: localizer.t(.analyzePreflight)
        case .module: localizer.t(.analyzeLooking)
        case .finishing: localizer.t(.analyzeFinished)
        }
    }

    /// "Module 2 of 3: Structure": the technical detail of the stage; nil outside the modules.
    func stageDetail(_ stage: AnalysisProgress.Stage) -> String? {
        guard case .module(let id, let number, let total) = stage else { return nil }
        return localizer.t(
            .analyzeModule, [.integer(Int64(number)), .integer(Int64(total)), .literal(name(of: id))])
    }

    /// How full the bar is: the finished modules, and the whole bar once only the result is awaited.
    static func fraction(of stage: AnalysisProgress.Stage) -> Double {
        switch stage {
        case .checkingFormat: 0
        case .module(_, let number, let total): total > 0 ? Double(number - 1) / Double(total) : 0
        case .finishing: 1
        }
    }

    private func name(of module: ModuleID) -> String {
        switch module.rawValue {
        case "A-01": localizer.t(.moduleWeightMap)
        case "A-02": localizer.t(.moduleStructure)
        case "A-03": localizer.t(.moduleImages)
        case "A-04": localizer.t(.sectionStyles)
        case "A-05": localizer.t(.moduleRanges)
        case "A-06": localizer.t(.moduleNames)
        case "A-07": localizer.t(.moduleLinks)
        case "A-08", "A-09", "GSHEET-001": localizer.string("md.module.\(module.rawValue)")
        default: module.rawValue
        }
    }
}
