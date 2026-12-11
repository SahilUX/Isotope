import SwiftUI

// Page and sheet scaffolds that carry the hierarchy rules (design.md §1e.1):
// a large title, one hero, the main content at full weight, secondary items
// smaller and muted, and at most one filled primary pinned at the bottom.

// MARK: - Page

/// A detail-column page. `trailing` holds the page's top-right controls (the +
/// on a list page, plain-text neutral actions). `footer` is the pinned primary
/// for flow pages; list pages leave it empty.
struct BrandPage<Hero: View, Content: View, Trailing: View, Footer: View>: View {
    let title: String
    var titleAccessory: AnyView?
    @ViewBuilder var hero: Hero
    @ViewBuilder var content: Content
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var footer: Footer

    init(_ title: String,
         titleAccessory: AnyView? = nil,
         @ViewBuilder hero: () -> Hero = { EmptyView() },
         @ViewBuilder trailing: () -> Trailing = { EmptyView() },
         @ViewBuilder footer: () -> Footer = { EmptyView() },
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.titleAccessory = titleAccessory
        self.hero = hero()
        self.content = content()
        self.trailing = trailing()
        self.footer = footer()
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .firstTextBaseline, spacing: Space.m) {
                        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                            Text(title)
                                .font(.pageTitle)
                                .foregroundStyle(Brand.ink)
                                .lineLimit(2)
                                .minimumScaleFactor(0.7)
                                .accessibilityAddTraits(.isHeader)
                            if let titleAccessory { titleAccessory }
                        }
                        Spacer(minLength: Space.m)
                        HStack(spacing: Space.l) { trailing }
                    }
                    hero
                        .padding(.top, Space.s)
                    content
                        .padding(.top, Space.xl)
                }
                .padding(.horizontal, Space.page)
                .padding(.top, Space.xl)
                .padding(.bottom, Space.xxl)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollContentBackground(.hidden)
            PinnedFooter { footer }
        }
        .background(Brand.ground)
    }
}

/// The bottom bar of a page or sheet. Collapses when it has nothing to show.
struct PinnedFooter<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        // Modifiers on an `EmptyView` produce nothing, so a list page's empty
        // footer takes no space.
        content
            .padding(.horizontal, Space.page)
            .padding(.vertical, Space.l)
            .frame(maxWidth: .infinity)
            .background(Brand.ground)
    }
}

// MARK: - Sections and rows

/// A group heading inside a page. Smaller than the title, never a stack of
/// equally heavy headings: body content carries the weight.
struct GroupHeading: View {
    let text: String
    var detail: String?

    init(_ text: String, detail: String? = nil) {
        self.text = text
        self.detail = detail
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(text)
                .font(.groupHeading)
                .foregroundStyle(Brand.ink)
                .accessibilityAddTraits(.isHeader)
            if let detail {
                Text(detail).font(.meta).foregroundStyle(Brand.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One roomy list row: icon, name, one line of detail, status. No container.
/// Tapping opens the item's own page or sheet (design.md §1e.2).
struct BrandRow<Status: View>: View {
    let icon: String
    var iconTint: Color = Brand.ink
    let title: String
    let detail: String
    var showsChevron = true
    var status: Status
    var action: (() -> Void)?

    @State private var hovering = false

    init(icon: String, iconTint: Color = Brand.ink, title: String, detail: String,
         showsChevron: Bool = true,
         @ViewBuilder status: () -> Status = { EmptyView() },
         action: (() -> Void)? = nil) {
        self.icon = icon
        self.iconTint = iconTint
        self.title = title
        self.detail = detail
        self.showsChevron = showsChevron
        self.status = status()
        self.action = action
    }

    var body: some View {
        let row = HStack(spacing: Space.l) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .regular))
                .foregroundStyle(iconTint)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.rowTitle)
                    .foregroundStyle(Brand.ink)
                    .lineLimit(1)
                Text(detail)
                    .font(.meta)
                    .foregroundStyle(Brand.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: Space.m)
            status
            if showsChevron, action != nil {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Brand.muted)
            }
        }
        .padding(.vertical, Space.m)
        .padding(.horizontal, Space.s)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(hovering && action != nil ? Brand.surface.opacity(0.7) : .clear)
        )
        .padding(.horizontal, -Space.s)
        .contentShape(Rectangle())

        if let action {
            Button(action: action) { row }
                .buttonStyle(.plain)
                .onHover { hovering = $0 }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
        } else {
            row.accessibilityElement(children: .combine)
        }
    }
}

/// A label and its value, for detail pages and sheets.
struct DetailLine: View {
    let label: String
    let value: String
    var monospaced = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.l) {
            Text(label)
                .font(.meta)
                .foregroundStyle(Brand.muted)
                .frame(width: 120, alignment: .leading)
            Text(value)
                .font(monospaced ? .system(size: 12, design: .monospaced) : .body)
                .foregroundStyle(Brand.ink)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}

/// Secondary explanation under a control: small and muted.
struct HelpText: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.meta)
            .foregroundStyle(Brand.muted)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Status

/// A status is always a word beside a symbol, never colour alone.
enum StatusKind {
    case good, update, warning, failure, idle, checking

    var color: Color {
        switch self {
        case .good: return Brand.good
        case .update: return Brand.ink
        case .warning: return Brand.amber
        case .failure: return Brand.red
        case .idle, .checking: return Brand.muted
        }
    }

    var symbol: String {
        switch self {
        case .good: return "checkmark.circle.fill"
        case .update: return "arrow.down.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .failure: return "xmark.octagon.fill"
        case .idle: return "circle.dashed"
        case .checking: return "circle.dotted"
        }
    }
}

struct StatusLabel: View {
    let kind: StatusKind
    let text: String

    init(_ kind: StatusKind, _ text: String) {
        self.kind = kind
        self.text = text
    }

    var body: some View {
        HStack(spacing: 5) {
            if kind == .update {
                // An update is the product's news: a lime dot, ink word.
                Circle().fill(Brand.lime).frame(width: 8, height: 8)
            } else {
                Image(systemName: kind.symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(kind.color)
            }
            Text(text)
                .font(.metaStrong)
                .foregroundStyle(kind == .warning ? Brand.ink : kind == .update ? Brand.ink : kind.color)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Callouts

/// A filled block for things that need a surface: warnings and failures.
struct Callout: View {
    enum Kind { case warning, failure, info }
    let kind: Kind
    let title: String
    var message: String?

    var body: some View {
        HStack(alignment: .top, spacing: Space.m) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(iconColor)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.bodyStrong).foregroundStyle(Brand.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if let message {
                    Text(message).font(.body).foregroundStyle(Brand.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(Space.l)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(fill))
        .accessibilityElement(children: .combine)
    }

    private var symbol: String {
        switch kind {
        case .warning: return "exclamationmark.triangle.fill"
        case .failure: return "xmark.octagon.fill"
        case .info: return "info.circle.fill"
        }
    }

    private var iconColor: Color {
        switch kind {
        case .warning: return Color(hex: 0xB7791F)
        case .failure: return Brand.red
        case .info: return Brand.ink
        }
    }

    private var fill: Color {
        switch kind {
        case .warning: return Brand.amberFill
        case .failure: return Brand.redFill
        case .info: return Brand.surface
        }
    }
}

// MARK: - Progress

/// A restrained lime bar. Nil fraction is indeterminate (hashing): a still,
/// striped bar, never a made-up percentage.
struct BrandProgressBar: View {
    let fraction: Double?
    var height: CGFloat = 6
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: CGFloat = 0

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Brand.hairline)
                if let fraction {
                    Capsule()
                        .fill(Brand.lime)
                        .frame(width: max(height, geo.size.width * min(max(fraction, 0), 1)))
                } else {
                    Capsule()
                        .fill(Brand.lime)
                        .frame(width: geo.size.width * 0.3)
                        .offset(x: (geo.size.width * 0.7) * phase)
                        .onAppear {
                            guard !reduceMotion else { phase = 0.35; return }
                            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                                phase = 1
                            }
                        }
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: height)
        .accessibilityElement()
        .accessibilityLabel(fraction.map { "\(Int($0 * 100)) percent" } ?? "In progress")
    }
}

// MARK: - Sheet

/// A sheet with a large title, scrolling content and a fixed footer. The
/// footer holds Cancel (plain text, leading) and the one primary (filled,
/// trailing). Destructive confirmations pass a destructive style instead.
struct BrandSheet<Content: View, Footer: View>: View {
    let title: String
    var subtitle: String?
    var width: CGFloat = 520
    @ViewBuilder var content: Content
    @ViewBuilder var footer: Footer
    /// The content's natural height, so a short confirmation is short and a
    /// long plan scrolls under a footer that stays put.
    @State private var contentHeight: CGFloat = 0
    private let maxContentHeight: CGFloat = 600

    init(_ title: String, subtitle: String? = nil, width: CGFloat = 520,
         @ViewBuilder content: () -> Content,
         @ViewBuilder footer: () -> Footer) {
        self.title = title
        self.subtitle = subtitle
        self.width = width
        self.content = content()
        self.footer = footer()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.l) {
                    VStack(alignment: .leading, spacing: Space.xs) {
                        Text(title)
                            .font(.sheetTitle)
                            .foregroundStyle(Brand.ink)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                        if let subtitle {
                            Text(subtitle).font(.body).foregroundStyle(Brand.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    content
                }
                .padding(.horizontal, Space.xl)
                .padding(.top, Space.xl)
                .padding(.bottom, Space.l)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(GeometryReader { geo in
                    Color.clear.preference(key: SheetContentHeightKey.self, value: geo.size.height)
                })
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(max(contentHeight, 80), maxContentHeight))
            .onPreferenceChange(SheetContentHeightKey.self) { contentHeight = $0 }
            HStack(spacing: Space.l) { footer }
                .padding(.horizontal, Space.xl)
                .padding(.vertical, Space.l)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .background(Brand.surface.opacity(0.5))
        }
        .frame(width: width)
        .background(Brand.ground)
    }
}

private struct SheetContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// The branded confirmation: what happens, to what, and one red button.
/// Every destructive action goes through one of these.
struct ConfirmSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let message: String
    let confirmTitle: String
    /// "trash" only when something is actually deleted.
    var confirmIcon: String?
    /// An optional second, milder outcome offered as plain text (e.g. "Stop
    /// Tracking, Keep File" beside "Remove and Delete ISO").
    var alternativeTitle: String?
    var onAlternative: (() -> Void)?
    var isDestructive = true
    /// False for a notice that only needs acknowledging (an error).
    var showsCancel = true
    let onConfirm: () -> Void

    var body: some View {
        BrandSheet(title, width: 460) {
            Text(message)
                .font(.body)
                .foregroundStyle(Brand.ink)
                .fixedSize(horizontal: false, vertical: true)
        } footer: {
            if showsCancel {
                Button("Cancel") { dismiss() }
                    .buttonStyle(.plainAction)
                    .keyboardShortcut(.cancelAction)
            }
            Spacer()
            if let alternativeTitle, let onAlternative {
                Button(alternativeTitle) {
                    onAlternative()
                    dismiss()
                }
                .buttonStyle(.plainAction)
            }
            if isDestructive {
                Button {
                    onConfirm()
                    dismiss()
                } label: {
                    if let confirmIcon {
                        Label(confirmTitle, systemImage: confirmIcon)
                    } else {
                        Text(confirmTitle)
                    }
                }
                .buttonStyle(.destructive)
            } else {
                Button(confirmTitle) {
                    onConfirm()
                    dismiss()
                }
                .buttonStyle(.primary)
                .keyboardShortcut(.defaultAction)
            }
        }
    }
}

// MARK: - Empty state

struct EmptyStateView: View {
    let symbol: String
    let title: String
    let message: String

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Image(systemName: symbol)
                .font(.system(size: 30, weight: .regular))
                .foregroundStyle(Brand.muted)
            Text(title).font(.display(24)).foregroundStyle(Brand.ink)
            Text(message).font(.body).foregroundStyle(Brand.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 440, alignment: .leading)
        .padding(.vertical, Space.xl)
    }
}
