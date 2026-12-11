import IsotopeCore
import SwiftUI

/// DESIGN §5 CustomSourceSheet / PRD F10: name, mechanism picker with a one-line
/// explanation each, mechanism-specific fields, and a **Test** button that runs
/// the provider live and shows the parsed result before Save.
///
/// Only the four user-facing mechanisms of PRD §5 are offered; `jsonFeed` and
/// `windowsManual` exist for built-in entries and are not user-authorable.
struct CustomSourceSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    static let userMechanisms: [ProviderConfig.Mechanism] =
        [.checksumFile, .gitHubReleases, .staticURL, .pageScrape]

    let existing: CatalogEntry?

    @State private var name = ""
    @State private var homepage = ""
    @State private var mechanism: ProviderConfig.Mechanism = .checksumFile
    @State private var url = ""
    @State private var pattern = ""
    @State private var repo = ""
    @State private var checksumURL = ""
    @State private var checksumSuffix = ""
    @State private var downloadBase = ""

    @State private var testState: TestState = .idle

    private enum TestState {
        case idle
        case running
        case success(Release)
        case failure(String)
    }

    var body: some View {
        BrandSheet(existing == nil ? "New Custom Source" : "Edit Custom Source", width: 560) {
            VStack(alignment: .leading, spacing: Space.m) {
                field("Name", text: $name, prompt: "e.g. SystemRescue")
                field("Project page", text: $homepage, prompt: "https:// (optional)")
            }

            VStack(alignment: .leading, spacing: Space.s) {
                Text("How should Isotope find the latest version?")
                    .font(.bodyStrong)
                    .foregroundStyle(Brand.ink)
                SheetSegmentedChoice(selection: $mechanism,
                                     options: Self.userMechanisms.map { (label: MechanismCopy.title($0), value: $0) },
                                     accessibilityTitle: "Mechanism")
                HelpText(MechanismCopy.explanation(mechanism))
            }
            .padding(.top, Space.s)

            VStack(alignment: .leading, spacing: Space.m) { mechanismFields }

            VStack(alignment: .leading, spacing: Space.s) {
                HStack(spacing: Space.s) {
                    Button("Test") { runTest() }
                        .buttonStyle(.plainAction)
                        .disabled(!canTest || isTesting)
                    if isTesting { ProgressView().controlSize(.small) }
                }
                testResult
            }
            .padding(.top, Space.s)
        } footer: {
            Button("Cancel", role: .cancel) { dismiss() }
                .buttonStyle(.plainAction)
                .keyboardShortcut(.cancelAction)
            Spacer()
            Button("Save") { save() }
                .buttonStyle(.primary)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
        }
        .onChange(of: mechanism) { testState = .idle }
        .onAppear(perform: loadExisting)
    }

    // MARK: - Fields

    @ViewBuilder
    private var mechanismFields: some View {
        switch mechanism {
        case .checksumFile:
            field("Checksum file URL", text: $url, prompt: "https://example.org/current/SHA256SUMS")
            patternField("Filename pattern", hint: #"foo-(\d+\.\d+)-amd64\.iso"#)
            field("Download base URL", text: $downloadBase,
                  prompt: "optional, only if the ISO isn’t next to the checksum file")
        case .gitHubReleases:
            field("Repository", text: $repo, prompt: "owner/name")
            patternField("Asset name pattern", hint: #"\.iso$"#)
        case .staticURL:
            field("ISO URL", text: $url, prompt: "https://example.org/latest/foo.iso")
            field("Checksum URL", text: $checksumURL,
                  prompt: "optional; without it downloads are marked unverified")
        case .pageScrape:
            field("Page URL", text: $url, prompt: "https://example.org/download/")
            patternField("Link pattern", hint: #"foo-(\d+\.\d+)\.iso$"#)
            field("Checksum suffix", text: $checksumSuffix,
                  prompt: "optional, e.g. .sha256, appended to the ISO URL")
        case .jsonFeed, .windowsManual:
            Text("This mechanism is only used by built-in catalog entries.")
                .font(.body)
                .foregroundStyle(Brand.muted)
        }
    }

    /// A labelled brand field: the label above, a filled field below.
    private func field(_ title: String, text: Binding<String>, prompt: String,
                       monospaced: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            SheetFieldLabel(title)
            if monospaced {
                TextField(title, text: text, prompt: Text(prompt))
                    .textFieldStyle(.brandMono)
                    .labelsHidden()
            } else {
                TextField(title, text: text, prompt: Text(prompt))
                    .textFieldStyle(.brand)
                    .labelsHidden()
            }
        }
    }

    private func patternField(_ title: String, hint: String) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            field(title, text: $pattern, prompt: hint, monospaced: true)
            HelpText("A regular expression. The first capture group is the version.")
        }
    }

    // MARK: - Test result (PRD F10, DESIGN §6 "regex matches nothing")

    @ViewBuilder
    private var testResult: some View {
        switch testState {
        case .idle:
            HelpText("Run Test to see what this source resolves to before saving.")
        case .running:
            StatusLabel(.checking, "Checking the source…")
        case .success(let release):
            VStack(alignment: .leading, spacing: Space.s) {
                StatusLabel(.good, "Resolved")
                DetailLine(label: "Version", value: release.version.raw)
                DetailLine(label: "File", value: release.fileName.isEmpty ? "None" : release.fileName)
                DetailLine(label: "URL", value: release.isoURL?.absoluteString ?? "None", monospaced: true)
                DetailLine(label: "Checksum",
                           value: release.isVerifiable
                               ? "found (SHA-256)"
                               : "none, so downloads will be marked unverified")
                if let size = release.sizeBytes {
                    DetailLine(label: "Size",
                               value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                }
            }
        case .failure(let message):
            // The fields above stay editable: fix and Test again.
            Callout(kind: .failure, title: "Check failed", message: message)
        }
    }

    // MARK: - State

    private var isTesting: Bool { if case .running = testState { return true }; return false }

    private var canTest: Bool { buildConfig() != nil }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty && buildConfig() != nil
    }

    private func loadExisting() {
        guard let existing, let channel = existing.channels.first else { return }
        name = existing.name
        homepage = existing.homepage?.absoluteString ?? ""
        mechanism = channel.provider.mechanism
        switch channel.provider {
        case .checksumFile(let u, let p, _, let base):
            url = u.absoluteString; pattern = p; downloadBase = base?.absoluteString ?? ""
        case .gitHubReleases(let r, let p):
            repo = r; pattern = p
        case .staticURL(let u, let c, _):
            url = u.absoluteString; checksumURL = c?.absoluteString ?? ""
        case .pageScrape(let u, let p, _, let suffix):
            url = u.absoluteString; pattern = p; checksumSuffix = suffix ?? ""
        case .jsonFeed, .windowsManual:
            break
        }
    }

    private func buildConfig() -> ProviderConfig? {
        func link(_ text: String) -> URL? {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let url = URL(string: trimmed), url.scheme != nil else { return nil }
            return url
        }
        let trimmedPattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        // A malformed regex must not reach the provider as a runtime surprise.
        guard mechanism == .staticURL || (!trimmedPattern.isEmpty
                                          && (try? PatternMatcher(trimmedPattern)) != nil) else { return nil }

        switch mechanism {
        case .checksumFile:
            guard let target = link(url) else { return nil }
            return .checksumFile(url: target, filePattern: trimmedPattern,
                                 downloadBase: link(downloadBase))
        case .gitHubReleases:
            let path = repo.trimmingCharacters(in: .whitespaces)
            guard path.split(separator: "/").count == 2 else { return nil }
            return .gitHubReleases(repo: path, assetPattern: trimmedPattern)
        case .staticURL:
            guard let target = link(url) else { return nil }
            return .staticURL(url: target, checksumURL: link(checksumURL))
        case .pageScrape:
            guard let target = link(url) else { return nil }
            let suffix = checksumSuffix.trimmingCharacters(in: .whitespaces)
            return .pageScrape(url: target, linkPattern: trimmedPattern,
                               checksumSuffix: suffix.isEmpty ? nil : suffix)
        case .jsonFeed, .windowsManual:
            return nil
        }
    }

    private func runTest() {
        guard let config = buildConfig() else { return }
        testState = .running
        Task {
            switch await store.testProvider(config) {
            case .success(let release): testState = .success(release)
            case .failure(let message): testState = .failure(message)
            }
        }
    }

    private func save() {
        guard let config = buildConfig() else { return }
        let id = existing?.id ?? "custom-\(UUID().uuidString)"
        let entry = CatalogEntry(
            id: id,
            name: name.trimmingCharacters(in: .whitespaces),
            kind: .custom,
            homepage: URL(string: homepage.trimmingCharacters(in: .whitespaces)),
            channels: [Channel(id: "default", name: "Default", provider: config)],
            isBuiltIn: false
        )
        store.addCustomEntry(entry)
        dismiss()
    }
}
