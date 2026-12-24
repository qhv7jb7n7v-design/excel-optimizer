import AppKit
import SwiftUI
import XLReport

extension ReleasesPage {
    /// Launch Services passes the address to the default browser; the sandbox needs no entitlement for it.
    @MainActor static func open() {
        guard let url = URL(string: address) else { return }
        NSWorkspace.shared.open(url)
    }
}

/// «Excel Optimizer → New Versions…», below «About»: the page of the releases in the browser.
public struct VersionCommands: Commands {
    public init() {}

    public var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button(Localizer.app.t(.menuNewVersions)) { ReleasesPage.open() }
        }
    }
}

/// The quiet line at the bottom of the start screen: this version is old, the page of the releases, Hide.
struct VersionBanner: View {
    let localizer: Localizer
    let open: () -> Void
    let hide: () -> Void

    static func text(_ localizer: Localizer) -> String {
        localizer.t(.versionOld, [.integer(Int64(VersionAge.limitInDays))])
    }

    var body: some View {
        HStack(spacing: 12) {
            Label(Self.text(localizer), systemImage: "info.circle")
            Button(localizer.t(.versionOpenReleases), action: open)
                .buttonStyle(.link)
                .accessibilityRemoveTraits(.isButton)
                .accessibilityAddTraits(.isLink)
                .help(ReleasesPage.address)
            Button(localizer.t(.versionHide), action: hide)
                .controlSize(.small)
                .help(localizer.t(.versionHideHelp))
        }
        .frame(maxWidth: .infinity)
        .padding(8)
        .background(.bar)
        .accessibilityElement(children: .contain)
    }
}
