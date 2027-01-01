import IsotopeCore
import SwiftUI

/// DESIGN §5, PRD F9/F14/F38: organization groups and readable check status.
struct CatalogView: View {
    @Environment(AppStore.self) private var store
    @State private var isAddingSource = false
    @State private var selectedEntry: CatalogEntry?

    var body: some View {
        BrandPage("Catalog", hero: {
            VStack(alignment: .leading, spacing: Space.s) {
                Text("\(store.allEntries.count) operating systems · \(store.allEntries.reduce(0) { $0 + $1.channels.count }) channels")
                    .font(.body).foregroundStyle(Brand.ink)
                if let date = store.lastCheckStartedAt {
                    Text("Last check \(date, format: .relative(presentation: .numeric))")
                        .font(.meta).foregroundStyle(Brand.muted)
                }
                if let error = store.lastLoadError {
                    Callout(kind: .failure, title: "Isotope could not read or save all of its files", message: error)
                }
                if store.catalogCheckWasOffline {
                    Callout(kind: .failure, title: "This Mac was offline at the last check",
                            message: "Last known releases are kept. Connect to the internet, then press Check for Updates.")
                } else if failedCount > 0 {
                    Callout(kind: .failure, title: "\(failedCount) channels could not be checked",
                            message: "Last known releases are kept. Open a source for details.")
                }
            }
        }, trailing: {
            Button("Check for Updates") { Task { await store.refreshCatalog() } }
                .buttonStyle(.plainAction).disabled(store.isCheckingCatalog)
            Button { isAddingSource = true } label: { Label("Custom Source", systemImage: "plus") }
                .buttonStyle(.icon).help("Add a source the catalog doesn’t know about")
        }) {
            VStack(alignment: .leading, spacing: Space.l) {
                if store.allEntries.isEmpty {
                    if store.lastLoadError != nil {
                        Button("Try Again") { Task { await store.loadAtLaunch() } }.buttonStyle(.plainAction)
                    } else {
                        EmptyStateView(symbol: "square.grid.2x2",
                                       title: store.isCheckingCatalog ? "Loading the catalog…" : "Catalog is empty",
                                       message: store.isCheckingCatalog ? "Isotope is reading the bundled sources." : "The bundled catalog contains no entries. Add a custom source to track an ISO yourself.")
                    }
                }
                // PRD F38: keep organization and flavour order.
                ForEach(store.builtInEntries.groupedByOrganization(), id: \.organization) { group in
                    sourceGroup(group.organization, entries: group.entries)
                }
                sourceGroup("Custom", entries: store.customEntries)
                if store.customEntries.isEmpty {
                    HelpText("No custom sources yet. Add one to track an ISO the catalog doesn’t cover.")
                }
            }
        }
        .sheet(isPresented: $isAddingSource) { CustomSourceSheet(existing: nil) }
        .sheet(item: $selectedEntry) { CatalogEntrySheet(entry: $0) }
    }

    private var failedCount: Int {
        store.allEntries.flatMap { entry in entry.channels.map { ReleaseKey(entryID: entry.id, channelID: $0.id) } }
            .filter { store.status(for: $0).errorMessage != nil }.count
    }

    private func sourceGroup(_ title: String, entries: [CatalogEntry]) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(title).font(.metaStrong).foregroundStyle(Brand.muted).padding(.top, Space.m)
            ForEach(entries) { entry in
                BrandRow(icon: entryGlyph(entry), title: entry.name, detail: summary(entry)) {
                    let statuses = entry.channels.map { store.status(for: ReleaseKey(entryID: entry.id, channelID: $0.id)) }
                    if statuses.contains(where: { if case .checking = $0 { return true }; return false }) {
                        StatusLabel(.checking, "Checking")
                    } else if statuses.contains(where: { $0.errorMessage != nil }) {
                        StatusLabel(.failure, "Check failed")
                    } else if statuses.contains(where: { if case .ok = $0 { return true }; return false }) {
                        StatusLabel(.good, "Up to date")
                    } else {
                        StatusLabel(.idle, "Not checked")
                    }
                } action: { selectedEntry = entry }
            }
        }
    }

    private func summary(_ entry: CatalogEntry) -> String {
        entry.channels.map { channel in
            guard let release = store.release(for: ReleaseKey(entryID: entry.id, channelID: channel.id)) else {
                return entry.channels.count > 1 ? "\(channel.name): not checked" : "Not checked"
            }
            let prefix = entry.channels.count > 1 ? "\(channel.name): " : ""
            let detail = !release.isVerifiable ? "Unverified" : release.sizeBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
            return prefix + release.displayVersion + (detail.map { " · " + $0 } ?? "")
        }.joined(separator: " · ")
    }
}

func entryGlyph(_ entry: CatalogEntry) -> String {
    switch entry.kind {
    case .linux: return "shippingbox"
    case .tool: return "wrench.and.screwdriver"
    case .windows: return "window.casement"
    case .custom: return "person.crop.square"
    }
}

/// One-line explanations of each mechanism, shared by the catalog rows and the
/// custom-source picker (PRD §5).
enum MechanismCopy {
    static func title(_ mechanism: ProviderConfig.Mechanism) -> String {
        switch mechanism {
        case .checksumFile: return "Checksum file"
        case .gitHubReleases: return "GitHub Releases"
        case .staticURL: return "Static URL"
        case .pageScrape: return "Page scrape"
        case .jsonFeed: return "Release feed"
        case .windowsManual: return "Windows (manual)"
        }
    }

    static func explanation(_ mechanism: ProviderConfig.Mechanism) -> String {
        switch mechanism {
        case .checksumFile:
            return "Reads a SHA256SUMS-style file: filename, version and checksum in one request. Best when the project publishes one."
        case .gitHubReleases:
            return "Uses the GitHub Releases API: version from the tag, ISO from a matching asset, checksum from a sibling .sha256 asset."
        case .staticURL:
            return "A URL that never changes but whose file does. Compares ETag / Last-Modified, so the “version” is a change date."
        case .pageScrape:
            return "Reads links from a download or directory page and picks the highest version. Most fragile: use Test to check the pattern."
        case .jsonFeed:
            return "Reads a project’s machine-readable release feed. Built-in catalog entries only."
        case .windowsManual:
            return "Tracks the current Windows build; the download itself stays manual because Microsoft’s links expire."
        }
    }

    /// Short per-row summary of where a channel gets its data.
    static func summary(_ config: ProviderConfig) -> String {
        switch config {
        case .checksumFile(let url, _, let index, _):
            return "Checksum file · \(host(index?.url ?? url))"
        case .gitHubReleases(let repo, _):
            return "GitHub Releases · \(repo)"
        case .staticURL(let url, _, _):
            return "Static URL · \(host(url))"
        case .pageScrape(let url, _, let index, _):
            return "Page scrape · \(host(index?.url ?? url))"
        case .jsonFeed(let url, _, _):
            return "Release feed · \(host(url))"
        case .windowsManual(let infoURL, _, _, _, _, _, _):
            return "Manual download · \(host(infoURL))"
        }
    }

    private static func host(_ url: URL) -> String { url.host() ?? url.absoluteString }
}
