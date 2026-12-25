import SwiftUI
import XLReport

/// File, verdict, the way to the optimization, the limits, counts of findings and the heaviest categories.
struct ReportOverview: View {
    let screen: ReportScreen
    let text: ReportText
    var optimize: OptimizeContext?
    var repair: RepairContext?
    var goTo: (ReportScreen.Section) -> Void = { _ in }

    /// A cause that cannot be fixed leaves the verdict of the file: then there really is no copy.
    var verdict: VerdictPresentation {
        guard let repair, let lifted = repair.verdict, !RepairOffer.isBlocked(repair.model.state) else {
            return screen.verdict
        }
        return lifted
    }

    var body: some View {
        ReportHeading(text(.sectionOverview))
        ReportVerdictHeader(verdict: verdict, text: text)
        if screen.mayNotOpen {
            OverviewOpeningBanner(text: text, showProblems: { goTo(.findings) })
        }
        if let optimize {
            OverviewOptimizeAction(context: optimize, text: text, open: { goTo(.optimize) })
        }
        ReportLimits(verdict: verdict)
        ReportFileFacts(file: screen.file, text: text)

        VStack(alignment: .leading, spacing: 6) {
            ReportSubheading(text(.sectionFindings))
            Text(screen.findingsSummary)
        }

        if !screen.heaviest.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ReportSubheading(text(.overviewHeaviest))
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 4) {
                    ForEach(screen.heaviest) { category in
                        GridRow {
                            Text(category.name)
                            Text(category.footprintText)
                                .monospacedDigit()
                                .gridColumnAlignment(.trailing)
                            Text(category.shareText)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .gridColumnAlignment(.trailing)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }
}

/// Symbol and words: the colour only repeats them.
struct ReportVerdictHeader: View {
    let verdict: VerdictPresentation
    let text: ReportText

    /// What VoiceOver reads: one heading, so the rotor finds the verdict.
    var spokenTitle: String {
        text.localizer.t(.a11yVerdict, [.literal(verdict.title)])
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: verdict.symbol)
                .foregroundStyle(verdict.tone.color)
                .accessibilityHidden(true)  // the title says the same
            Text(verdict.title)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.title2.weight(.semibold))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenTitle)
        .accessibilityAddTraits(.isHeader)
    }
}

/// The workbook may not open in Excel: said before the way to the optimization. One element for VoiceOver.
struct OverviewOpeningBanner: View {
    let text: ReportText
    let showProblems: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(text(.overviewMayNotOpen))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(text(.overviewShowProblems), action: showProblems)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text(.overviewMayNotOpen))
        .accessibilityHint(text(.overviewShowProblems))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { showProblems() }
    }
}

/// What the optimization gains and the button that leads to it. It only shows the section: the choice, the
/// consents and the saving are there. A view of its own, so that it follows the estimate of the model.
struct OverviewOptimizeAction: View {
    let context: OptimizeContext
    let text: ReportText
    let open: () -> Void

    var body: some View {
        if Self.isOffered(context.model) {
            VStack(alignment: .leading, spacing: 8) {
                if let gain = Self.gain(context, localizer: text.localizer) {
                    Text(gain)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button(text(.overviewOptimizeButton), action: open)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    /// No button for a book that has no plan: nothing to offer, analysis only, or nothing left to gain.
    static func isOffered(_ model: OptimizationModel) -> Bool {
        switch model.phase {
        case .unavailable, .nothingToOptimize: false
        default: true
        }
    }

    /// The line over the button; nil until the model has a total, or when the gain is not worth saying.
    static func gain(_ context: OptimizeContext, localizer: Localizer) -> String? {
        let plan = context.model.planScreen(source: context.source, language: localizer.language)
        guard let total = plan?.total, isWorthSaying(saved: total.savedBytes, of: total.sourceSize) else {
            return nil
        }
        return localizer.t(.overviewOptimizeGain, [.literal(localizer.byteCount(total.savedBytes))])
    }

    /// At least 1 % of the file: "about 2 bytes smaller" only makes the offer look like a joke.
    static func isWorthSaying(saved: Int64, of sourceSize: Int64) -> Bool {
        saved > 0 && Double(saved) >= Double(sourceSize) / 100
    }
}

/// Why writing is off; nothing for a file without limits. What has to be confirmed is asked before saving.
struct ReportLimits: View {
    let verdict: VerdictPresentation

    var body: some View {
        if let title = verdict.blockersTitle {
            banner(title, verdict.blockers)
        }
    }

    private func banner(_ title: String, _ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: "exclamationmark.circle")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            ForEach(lines, id: \.self) { line in
                Text(line)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Name, size and type; the SHA-256 on disclosure.
struct ReportFileFacts: View {
    let file: ReportFileSummary
    let text: ReportText

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(file.nameLine)
            Text(file.sizeLine)
            if let type = file.typeLine { Text(type) }
            if let strict = file.strictNote { Text(strict) }
            if let signed = file.signedNote { Label(signed, systemImage: "signature") }
            DisclosureGroup(text(.details)) {
                Text(file.sha256Line)
                    .font(.callout.monospaced())
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .textSelection(.enabled)
    }
}
