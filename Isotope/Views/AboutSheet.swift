import SwiftUI

/// About Isotope (redesign D6), reached from Settings and from the app menu.
/// The shared order across Sahil's apps: icon and name, version and build, one
/// plain description, the maker, privacy, feedback, licences, source.
struct AboutSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    static let privacyURL = URL(string: "https://sahilsaleem.com/apps/isotope/privacy")!
    static let makerURL = URL(string: "https://sahilsaleem.com")!
    static let feedbackURL = URL(string: "mailto:support@sahilsaleem.com?subject=Isotope%20feedback")!
    static let licenceURL = URL(string: "https://github.com/SahilUX/Isotope/blob/main/LICENSE")!
    static let sourceURL = URL(string: "https://github.com/SahilUX/Isotope")!
    static let supportURL = URL(string: "https://pay.ziina.com/sahil")!

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: Space.l) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .frame(width: 72, height: 72)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text("Isotope").font(.sheetTitle).foregroundStyle(Brand.ink)
                    Text(versionLine).font(.meta).foregroundStyle(Brand.muted)
                        .textSelection(.enabled)
                }
                Text("Keeps the ISOs on your USB drives current. It checks each source for new releases, downloads from the fastest mirror, verifies the SHA-256, and only writes to a drive after you confirm.")
                    .font(.body)
                    .foregroundStyle(Brand.ink)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: Space.m) {
                    link("Made by Sahil Saleem", url: Self.makerURL)
                    link("Privacy policy", url: Self.privacyURL)
                    link("Send feedback", url: Self.feedbackURL, external: false)
                    link("Open-source licences", url: Self.licenceURL)
                    link("Source on GitHub", url: Self.sourceURL)
                    link("Support my work", url: Self.supportURL)
                }
                .padding(.top, Space.xs)
            }
            .padding(Space.xl)
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.plainAction)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.l)
            .background(Brand.surface.opacity(0.5))
        }
        .frame(width: 400)
        .background(Brand.ground)
    }

    private var versionLine: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "Version \(version) (build \(build))"
    }

    private func link(_ title: String, url: URL, external: Bool = true) -> some View {
        Button {
            openURL(url)
        } label: {
            HStack(spacing: 4) {
                Text(title)
                Image(systemName: external ? "arrow.up.right" : "envelope")
                    .font(.system(size: 10, weight: .bold))
            }
        }
        .buttonStyle(.plainAction)
        .help(url.absoluteString.replacingOccurrences(of: "mailto:", with: ""))
    }
}
