import XLCore
import XLModules
import XLReport

/// Turns a result into what the screen shows. On the screen names and addresses are as they are (profile
/// `interface`, memory only); text from the file still can't break a line or reorder it.
public struct ReportPresenter: Sendable {
    static let heaviestCount = 3

    let localizer: Localizer
    let wording: ReportWording
    let redaction = Redaction(profile: .interface, key: nil)

    public init(language: ReportLanguage) {
        localizer = Localizer(language: language)
        wording = ReportWording(localizer)
    }

    public func screen(_ result: AnalysisResult) -> ReportScreen {
        let snapshot = result.snapshot
        let verdict = VerdictPresentation(policy: snapshot.policy, localizer: localizer)
        var nextID = 0
        let formatModule = localizer.string(UIKey.findingsFormatModule.rawValue)
        let preflight = rows(snapshot.preflightFindings, module: formatModule, &nextID)

        var all = preflight
        var shownFindings = snapshot.preflightFindings
        var modules: [FindingCode: String] = [:]
        for finding in snapshot.preflightFindings { modules[finding.code] = formatModule }
        let counted = FindingOverlap.hasStyleCounts(snapshot.modules.map(\.report))
        var weight: ReportModule<ReportWeightMap>?
        var structure: ReportModule<ReportStructure>?
        var images: ReportModule<ReportImages>?
        var styles: ReportModule<StylesDigest>?
        var heaviest: [ReportCategoryRow] = []
        for entry in snapshot.modules {
            let title = moduleTitle(entry.module)
            let shown = entry.findings.filter { !FindingOverlap.isCovered($0.code, byStyleCounts: counted) }
            let found = rows(shown, module: title, &nextID)
            all += found
            shownFindings += shown
            for finding in shown { modules[finding.code] = title }
            switch entry.module.rawValue {
            case "A-01":
                let content = (entry.report as? WeightMap).map { weightMap(WeightMapDigest($0)) }
                heaviest = Array(content?.categories.prefix(Self.heaviestCount) ?? [])
                weight = module(entry, title: title, findings: found, content: content)
            case "A-02":
                let content = (entry.report as? WorkbookStructure).map(structureScreen)
                structure = module(entry, title: title, findings: found, content: content)
            case "A-03":
                let content = (entry.report as? ImagesReport).map { imagesScreen(ImagesDigest($0)) }
                images = module(entry, title: title, findings: found, content: content)
            case "A-04":
                let content = (entry.report as? StyleReport).map(stylesScreen)
                styles = module(entry, title: title, findings: found, content: content)
            default:
                break  // a module of a later release: its findings are in the list
            }
        }

        var sections: [ReportScreen.Section] = []
        if !verdict.isRefusal {
            sections = [.overview, .findings]
            if weight != nil { sections.append(.weightMap) }
            if structure != nil { sections.append(.structure) }
            if images != nil { sections.append(.images) }
            if styles != nil { sections.append(.styles) }
        }

        // a problem is a matter of its code and severity, so the rows of the notes are found by the same two
        let noted = Set(
            shownFindings.filter { ProblemCatalog.topic(of: $0) == nil }.map { safe($0.code.rawValue) })
        let errors = all.count { $0.severity == .error }
        let warnings = all.count { $0.severity == .warning }
        let notes = all.count { $0.severity == .info }

        return ReportScreen(
            verdict: verdict, file: summary(result), sections: sections,
            errorCount: errors, warningCount: warnings, noteCount: notes,
            findingsSummary: localizer.string(
                "md.summary.findings", [.integer(Int64(errors)), .integer(Int64(warnings)), .integer(Int64(notes))]),
            findingGroups: groups(all),
            problems: problems(
                shownFindings,
                isRepairable: ProblemCatalog.isRepairable(
                    shownFindings, policy: result.snapshot.policy, format: result.snapshot.format),
                modules: modules),
            noteGroups: groups(all.filter { $0.severity == .info && noted.contains($0.code) }),
            heaviest: heaviest, weightMap: weight, structure: structure, images: images,
            styles: styles)
    }

    private func groups(_ rows: [ReportFindingRow]) -> [ReportFindingGroup] {
        [Severity.error, .warning, .info].compactMap { severity in
            let group = rows.filter { $0.severity == severity }
            if group.isEmpty { return nil }
            return ReportFindingGroup(
                severity: severity, title: localizer.string("md.severity.\(severity.rawValue)"), rows: group)
        }
    }

    private func summary(_ result: AnalysisResult) -> ReportFileSummary {
        let format = result.snapshot.format
        let unknown = localizer.string("md.unknown")
        let name = safe(result.file.name)
        var typeLine: String?
        if let type = wording.fileType(format) {
            typeLine = localizer.string("md.file.type", [.literal(type)])
        }
        let signed = result.snapshot.policy.writeConfirmations.contains(.signedPackage)
        return ReportFileSummary(
            name: name,
            nameLine: localizer.string("md.file.name", [.literal(name)]),
            sizeLine: localizer.string(
                "md.file.size", [.literal(result.file.size.map(localizer.byteCount) ?? unknown)]),
            sha256Line: localizer.string("md.file.sha256", [.literal(result.file.sha256 ?? unknown)]),
            typeLine: typeLine,
            strictNote: format.conformance == .strict ? localizer.string(UIKey.overviewStrict.rawValue) : nil,
            signedNote: signed ? localizer.string(UIKey.overviewSigned.rawValue) : nil)
    }

    private func moduleTitle(_ module: ModuleID) -> String {
        // these have one name for the report and the screen
        if ["A-08", "A-09", "GSHEET-001"].contains(module.rawValue) {
            return localizer.string("md.module.\(module.rawValue)")
        }
        let key: UIKey? =
            switch module.rawValue {
            case "A-01": .sectionWeightMap
            case "A-02": .sectionStructure
            case "A-03": .sectionImages
            case "A-04": .sectionStyles
            case "A-05": .moduleRanges
            case "A-06": .moduleNames
            case "A-07": .moduleLinks
            default: nil
            }
        return key.map { localizer.string($0.rawValue) } ?? safe(module.rawValue)
    }

    private func module<Content: Sendable>(
        _ result: ModuleResult, title: String, findings: [ReportFindingRow], content: Content?
    ) -> ReportModule<Content> {
        let outcome: ReportModule<Content>.Outcome =
            switch result.status {
            case .completed: .completed
            case .failed(let message): .failed(words(message))
            case .skipped(let message): .skipped(words(message))
            }
        return ReportModule(
            module: result.module, title: title, outcome: outcome, findings: findings, content: content)
    }

    private func rows(_ findings: [Finding], module: String, _ nextID: inout Int) -> [ReportFindingRow] {
        findings.inReportOrder.map { finding in
            nextID += 1
            return ReportFindingRow(
                id: nextID, severity: finding.severity, message: words(finding.message),
                code: safe(finding.code.rawValue), module: module, objects: finding.subjects.map(describe))
        }
    }

    func describe(_ subject: ObjectRef) -> String {
        switch subject {
        case .part(let part), .sheet(.part(let part)):
            safe(part.rawValue)
        case .sheet(.tabIndex(let index)):
            localizer.string("md.subject.tab", [.integer(Int64(index) + 1)])
        case .relationship(let source, let id):
            safe(localizer.string("md.subject.relationship", [.literal(id), .part(source)]))
        case .imageUsage(let source, let id):
            safe(localizer.string("md.subject.image", [.literal(id), .part(source)]))
        case .cellRange(let key, let ref):
            safe(localizer.cellRange(key, ref))
        }
    }

    private func words(_ text: LocalizedText) -> String {
        safe(localizer.text(text, redaction: redaction))
    }

    func safe(_ text: String) -> String {
        TextSafety.line(text)
    }

    func safe(_ text: SensitiveText) -> String {
        safe(text.value)
    }
}
