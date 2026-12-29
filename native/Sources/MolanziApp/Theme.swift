import SwiftUI

/// Colors, buttons and text fields shared by every workspace, so default system controls don't mix into the keycap UI.
enum Palette {
    static let background = Color(red: 0.115, green: 0.106, blue: 0.106)
    static let surface = Color(red: 0.212, green: 0.204, blue: 0.204)
    static let raised = Color(red: 0.255, green: 0.255, blue: 0.255)
    static let accent = Color(red: 0.91, green: 0.769, blue: 0.722)
    static let text = Color(white: 0.85)
    /// Problems the user has to act on, such as missing permissions.
    static let warning = Color.orange
}

struct MolanziButtonStyle: ButtonStyle {
    enum Kind { case secondary, primary, subtle }
    var kind: Kind = .secondary
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    init(_ kind: Kind = .secondary) { self.kind = kind }
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .padding(.horizontal, 12).frame(minHeight: 34)
            .foregroundStyle(kind == .primary ? Palette.background : Palette.text)
            .background(kind == .primary ? Palette.accent : hovering || configuration.isPressed ? Palette.raised : kind == .subtle ? .clear : Palette.surface,
                        in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.white.opacity(kind == .subtle ? 0 : 0.06), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .opacity(enabled ? (configuration.isPressed ? 0.72 : 1) : 0.35)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.1), value: hovering)
    }
}

struct KeycapButtonStyle: ButtonStyle {
    var selected = false
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .medium))
            .frame(maxWidth: .infinity, minHeight: 46)
            .padding(.horizontal, 6)
            .foregroundStyle(selected ? Palette.background : Palette.text)
            .background(selected ? Palette.accent : hovering ? Palette.raised : Palette.surface,
                        in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.white.opacity(0.07), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.3)
            .onHover { hovering = $0 }
    }
}

struct MolanziTextFieldStyle: TextFieldStyle {
    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration.textFieldStyle(.plain).padding(.horizontal, 10).padding(.vertical, 8)
            .background(Palette.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.white.opacity(0.12), lineWidth: 1))
    }
}

struct MolanziToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: { configuration.label }
            .buttonStyle(MolanziButtonStyle(configuration.isOn ? .primary : .secondary))
            .accessibilityAddTraits(configuration.isOn ? .isSelected : [])
    }
}

/// A full-width warning with a symbol, for conditions that stop a feature from working.
struct WarningBanner: View {
    let text: String
    var symbol = "exclamationmark.triangle"
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .foregroundStyle(Palette.warning)
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Palette.warning.opacity(0.35), lineWidth: 1))
        .accessibilityElement(children: .combine)
    }
}

/// A row of mutually exclusive choices drawn like the action-mode selector.
struct MolanziSegmentedControl<Value: Hashable>: View {
    let options: [(value: Value, title: String, symbol: String?)]
    @Binding var selection: Value
    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.value) { option in
                let selected = selection == option.value
                Button { selection = option.value } label: {
                    Group {
                        if let symbol = option.symbol { Label(option.title, systemImage: symbol) } else { Text(option.title) }
                    }
                    .font(.system(size: 13, weight: .medium)).lineLimit(1)
                    .padding(.horizontal, 14).frame(maxHeight: .infinity)
                    .foregroundStyle(selected ? Palette.background : Palette.text)
                    .background(selected ? Palette.accent : .clear, in: RoundedRectangle(cornerRadius: 5))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3).frame(height: 32)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 7))
        .accessibilityElement(children: .contain)
    }
}

/// A key combination shown as a keycap-like chip, such as "⌃⌥K" or "Right ⌘".
struct KeyChordChip: View {
    let label: String
    var selected = false
    var body: some View {
        Text(label)
            .font(.system(size: 14, weight: .semibold, design: .rounded)).lineLimit(1).fixedSize()
            .padding(.horizontal, 10).frame(minWidth: 44, minHeight: 30)
            .foregroundStyle(selected ? Palette.background : Palette.text)
            .background(selected ? Palette.accent : Palette.raised, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.white.opacity(0.07), lineWidth: 1))
    }
}
