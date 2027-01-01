import SwiftUI

// Actions by kind (SahilUX/sahil-design design.md §1e.3):
//   primary      the one filled button on a flow or form, pinned at the bottom
//   destructive  a filled red button, alone at the bottom, always confirmed
//   neutral      plain text, no fill, no box
//   edit         an icon next to the thing it changes
// Never a row of same-looking buttons.

// MARK: - Primary

/// The one filled call to action. Ink with white text (white with ink in dark).
struct PrimaryButtonStyle: ButtonStyle {
    var fullWidth = false

    func makeBody(configuration: Configuration) -> some View {
        PrimaryBody(configuration: configuration, fullWidth: fullWidth)
    }

    private struct PrimaryBody: View {
        let configuration: ButtonStyleConfiguration
        let fullWidth: Bool
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.brand(14, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(Brand.onPrimary)
                .padding(.horizontal, 20)
                .frame(minWidth: 120, maxWidth: fullWidth ? .infinity : nil, minHeight: 36)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Brand.primaryFill))
                .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.35)
                .contentShape(Rectangle())
        }
    }
}

// MARK: - Destructive

/// Filled red. Erase, delete, unregister: anything that cannot be taken back.
/// Use a trash icon only when something is actually deleted.
struct DestructiveButtonStyle: ButtonStyle {
    var fullWidth = false

    func makeBody(configuration: Configuration) -> some View {
        DestructiveBody(configuration: configuration, fullWidth: fullWidth)
    }

    private struct DestructiveBody: View {
        let configuration: ButtonStyleConfiguration
        let fullWidth: Bool
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.brand(14, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(.white)
                .padding(.horizontal, 20)
                .frame(minWidth: 120, maxWidth: fullWidth ? .infinity : nil, minHeight: 36)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Brand.red))
                .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.35)
                .contentShape(Rectangle())
        }
    }
}

// MARK: - Neutral

/// Plain text. Secondary actions: Cancel, Eject, Rescan, Clear finished.
struct PlainActionStyle: ButtonStyle {
    var tint: Color = Brand.ink
    var size: CGFloat = 13

    func makeBody(configuration: Configuration) -> some View {
        PlainBody(configuration: configuration, tint: tint, size: size)
    }

    private struct PlainBody: View {
        let configuration: ButtonStyleConfiguration
        let tint: Color
        let size: CGFloat
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(.brand(size, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(tint)
                .underline(hovering && isEnabled, color: tint.opacity(0.5))
                .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.35)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}

// MARK: - Icon

/// A bare icon: edit beside the thing it changes, + at the top right of a list.
struct IconButtonStyle: ButtonStyle {
    var size: CGFloat = 15

    func makeBody(configuration: Configuration) -> some View {
        IconBody(configuration: configuration, size: size)
    }

    private struct IconBody: View {
        let configuration: ButtonStyleConfiguration
        let size: CGFloat
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            configuration.label
                .labelStyle(.iconOnly)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(Brand.ink)
                .frame(width: 30, height: 30)
                .background(Circle().fill(hovering && isEnabled ? Brand.surface : .clear))
                .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.35)
                .contentShape(Circle())
                .onHover { hovering = $0 }
        }
    }
}

extension ButtonStyle where Self == PrimaryButtonStyle {
    static var primary: PrimaryButtonStyle { PrimaryButtonStyle() }
    static var primaryWide: PrimaryButtonStyle { PrimaryButtonStyle(fullWidth: true) }
}

extension ButtonStyle where Self == DestructiveButtonStyle {
    static var destructive: DestructiveButtonStyle { DestructiveButtonStyle() }
    static var destructiveWide: DestructiveButtonStyle { DestructiveButtonStyle(fullWidth: true) }
}

extension ButtonStyle where Self == PlainActionStyle {
    static var plainAction: PlainActionStyle { PlainActionStyle() }
}

extension ButtonStyle where Self == IconButtonStyle {
    static var icon: IconButtonStyle { IconButtonStyle() }
}

// MARK: - Toggle

/// A lime switch with an ink knob. The label sits leading, the switch trailing.
struct BrandSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        SwitchBody(configuration: configuration)
    }

    private struct SwitchBody: View {
        let configuration: ToggleStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            Button {
                configuration.isOn.toggle()
            } label: {
                HStack(alignment: .center, spacing: Space.l) {
                    configuration.label
                        .font(.body)
                        .foregroundStyle(Brand.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                        Capsule()
                            .fill(configuration.isOn ? Brand.lime : Brand.hairline)
                            .frame(width: 36, height: 20)
                        Circle()
                            .fill(configuration.isOn ? Brand.onAccent : Brand.muted)
                            .frame(width: 14, height: 14)
                            .padding(3)
                    }
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: configuration.isOn)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(isEnabled ? 1 : 0.4)
            .accessibilityRepresentation {
                Toggle(isOn: configuration.$isOn) { configuration.label }
            }
        }
    }
}

extension ToggleStyle where Self == BrandSwitchStyle {
    static var brand: BrandSwitchStyle { BrandSwitchStyle() }
}

/// A checkbox in brand colours, for a choice inside a confirmation.
struct BrandCheckboxStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                ZStack {
                    // Unchecked, the box needs a visible edge (3:1 against the
                    // ground); checked, the lime fill is the edge.
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(configuration.isOn ? Brand.lime : Brand.ground)
                        .overlay {
                            if !configuration.isOn {
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(Brand.muted, lineWidth: 1.5)
                            }
                        }
                        .frame(width: 16, height: 16)
                    if configuration.isOn {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .heavy))
                            .foregroundStyle(Brand.onAccent)
                    }
                }
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                configuration.label
                    .font(.body)
                    .foregroundStyle(Brand.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
        }
    }
}

extension ToggleStyle where Self == BrandCheckboxStyle {
    static var brandCheckbox: BrandCheckboxStyle { BrandCheckboxStyle() }
}

// MARK: - Text field

/// A filled field: no outline on a rounded box (design.md §1a).
struct BrandFieldStyle: TextFieldStyle {
    var monospaced = false

    // swiftlint:disable:next identifier_name
    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration
            .textFieldStyle(.plain)
            .font(monospaced ? .system(size: 13, design: .monospaced) : .body)
            .foregroundStyle(Brand.ink)
            .padding(.horizontal, 10)
            .frame(minHeight: 32)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Brand.surface))
    }
}

extension TextFieldStyle where Self == BrandFieldStyle {
    static var brand: BrandFieldStyle { BrandFieldStyle() }
    static var brandMono: BrandFieldStyle { BrandFieldStyle(monospaced: true) }
}

// MARK: - Menu

/// A brand-styled menu label: the value in Archivo with a chevron. The menu
/// itself stays the system's.
struct BrandMenuLabel: View {
    let text: String

    var body: some View {
        HStack(spacing: 6) {
            Text(text).font(.bodyStrong).foregroundStyle(Brand.ink).lineLimit(1)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(Brand.muted)
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 28)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Brand.surface))
    }
}

/// A picker drawn as a brand menu: one value shown, the choices in the system menu.
struct BrandPicker<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [(label: String, value: Value)]

    var body: some View {
        HStack(spacing: Space.l) {
            Text(title).font(.body).foregroundStyle(Brand.ink)
            Spacer(minLength: Space.m)
            Menu {
                ForEach(options.indices, id: \.self) { index in
                    let option = options[index]
                    Button {
                        selection = option.value
                    } label: {
                        if option.value == selection {
                            Label(option.label, systemImage: "checkmark")
                        } else {
                            Text(option.label)
                        }
                    }
                }
            } label: {
                BrandMenuLabel(text: options.first { $0.value == selection }?.label ?? "")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(title)
        }
    }
}
