import SwiftUI
import XLReport

/// The drop zone on the whole window, with the button for the open panel (design 1.7 §2).
struct IntakeEmptyView: View {
    let localizer: Localizer
    let notice: IntakeNotice?
    var isTargeted = false
    let choose: () -> Void
    /// The workbook that is open in Excel; nil without Excel on the Mac.
    var take: (() -> Void)?
    let dismiss: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            if let notice {
                Label(IntakeText(localizer: localizer).notice(notice), systemImage: "exclamationmark.triangle")
                    .multilineTextAlignment(.center)
            }
            Image(systemName: "tablecells")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(localizer.t(.intakeDropPrompt))
                .font(.title2)
            Text(localizer.t(.intakePromise))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 460)
            Button(localizer.t(.intakeChooseFile), action: choose)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            if let take {
                // the second way in, quieter than the first
                Button(localizer.t(.menuTakeOpenWorkbook), action: take)
                    .buttonStyle(.link)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(style: StrokeStyle(lineWidth: isTargeted ? 3 : 1, dash: [8, 6]))
                .foregroundStyle(isTargeted ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
        }
        .padding(24)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(localizer.t(.intakeZoneLabel))
        .onExitCommand(perform: dismiss)  // Esc closes a notice when the view has the focus
        .background {
            // and when nothing has it: the shortcut of the key window needs no focus
            if notice != nil {
                Button("", action: dismiss)
                    .keyboardShortcut(.cancelAction)
                    .opacity(0)
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// A running analysis: the file, the stage and Cancel (Esc). No percentage (design 1.5 §5).
struct IntakeProgressView: View {
    let localizer: Localizer
    let progress: AnalysisProgress
    let cancel: () -> Void

    var body: some View {
        let words = IntakeText(localizer: localizer)
        // the number and the name of the module: on demand only, for the pointer and VoiceOver
        let detail = words.stageDetail(progress.stage)
        VStack(spacing: 12) {
            Text(TextSafety.line(progress.fileName))
                .font(.headline)
                .lineLimit(2)
                .truncationMode(.middle)
                .multilineTextAlignment(.center)
            if let size = progress.fileSize {
                Text(localizer.byteCount(size))
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: IntakeText.fraction(of: progress.stage))
                .progressViewStyle(.linear)
                .frame(maxWidth: 280)
                .help(detail ?? "")
                .accessibilityValue(detail ?? "")
                .accessibilityHidden(detail == nil)
            Text(words.stage(progress.stage))
                .foregroundStyle(.secondary)
            Button(localizer.t(.analyzeCancel), role: .cancel, action: cancel)
                .keyboardShortcut(.cancelAction)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// What stands over the screen while the disk has not answered about a dropped file or a chosen place for the
/// copy (review small-0.3.1, В-2, М-2).
struct IntakeOpeningView: View {
    let text: String
    let cancelTitle: String
    let cancel: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text(text)
                .multilineTextAlignment(.center)
            Button(cancelTitle, role: .cancel, action: cancel)
                .keyboardShortcut(.cancelAction)
        }
        .padding(24)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.08))  // takes the clicks: the screen under it is not worked with meanwhile
        .accessibilityElement(children: .contain)
    }
}

/// A line above the content, such as "Opened the first of 3 files."
struct IntakeBanner: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "info.circle")
            .frame(maxWidth: .infinity)
            .padding(8)
            .background(.bar)
    }
}
