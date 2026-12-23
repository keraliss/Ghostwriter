import AppKit
import SwiftUI

/// Colours come from the app icon: violet ink, and the cyan of the pen nib for the text cursor only.
enum Theme {
    static let page = dynamic(0xFBFAFE, 0x15131C)
    static let sidebar = dynamic(0xF2F0F9, 0x100E16)
    static let surface = dynamic(0xFFFFFF, 0x1D1A26)
    static let well = dynamic(0xF6F4FB, 0x14121B)
    static let raised = dynamic(0xEFECF8, 0x2A2636)
    static let selected = dynamic(0xE1DCF4, 0x2A2636)
    static let line = dynamic(0x1B1628, 0xFFFFFF, alpha: (0.10, 0.08))
    static let ink = dynamic(0x1B1628, 0xF2F0F8)
    static let soft = dynamic(0x635C77, 0xA8A2BA)
    /// Words that are suggested but not yet written.
    static let ghost = dynamic(0x857D9B, 0x857D9C)
    static let accent = dynamic(0x5A40DE, 0xA898FF)
    static let fill = dynamic(0x5A40DE, 0x6B52E8)
    static let nib = dynamic(0x0E9FAE, 0x5CDFE4)
    static let good = dynamic(0x23894E, 0x57CF89)
    static let warn = dynamic(0xA9620B, 0xF2AE4E)
    static let bad = dynamic(0xC0303C, 0xFF7F86)

    /// New York, the serif that ships with macOS. For headlines and for things people wrote.
    static func serif(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font { .system(size: size, weight: weight, design: .serif) }

    private static func dynamic(_ light: Int, _ dark: Int, alpha: (CGFloat, CGFloat) = (1, 1)) -> Color {
        func color(_ hex: Int, _ alpha: CGFloat) -> NSColor {
            NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: alpha)
        }
        return Color(nsColor: NSColor(name: nil) {
            $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? color(dark, alpha.1) : color(light, alpha.0)
        })
    }
}

extension View {
    func surface(_ radius: CGFloat = 14, border: Color = Theme.line) -> some View {
        background(Theme.surface, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(border))
    }
}

// MARK: Layout

struct Page<Content: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(Theme.serif(30, .medium)).foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
                    Text(subtitle).font(.system(size: 14)).foregroundStyle(Theme.soft)
                }
                content
            }
            .frame(maxWidth: 720, alignment: .leading)
            .padding(.horizontal, 44).padding(.top, 46).padding(.bottom, 44)
            .frame(maxWidth: .infinity)
        }
    }
}

/// A titled group of rows, with `Hairline` between them.
struct Panel<Content: View>: View {
    var title: String?
    var footer: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
            }
            VStack(spacing: 0) { content }.surface()
            if let footer { Note(footer) }
        }
    }
}

struct Note: View {
    let text: String
    var color = Theme.soft
    init(_ text: String, color: Color = Theme.soft) { self.text = text; self.color = color }
    var body: some View {
        Text(text).font(.system(size: 12)).foregroundStyle(color).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
    }
}

struct Hairline: View {
    var body: some View { Rectangle().fill(Theme.line).frame(height: 1).padding(.leading, 18) }
}

struct Row<Trailing: View>: View {
    let title: String
    var detail: String?
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.ink)
                if let detail { Note(detail) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }
        .padding(.horizontal, 18).padding(.vertical, 12).frame(minHeight: 50)
    }
}

struct SwitchRow: View {
    let title: String
    var detail: String?
    @Binding var isOn: Bool
    var body: some View {
        Row(title: title, detail: detail) {
            Toggle(title, isOn: $isOn).labelsHidden().toggleStyle(.switch).tint(Theme.fill)
        }
    }
}

// MARK: Controls

struct InkButton: ButtonStyle {
    enum Kind { case primary, quiet, danger }
    var kind = Kind.quiet

    func makeBody(configuration: Configuration) -> some View { Face(kind: kind, configuration: configuration) }

    private struct Face: View {
        let kind: Kind
        let configuration: Configuration
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
            configuration.label
                .font(.system(size: 13, weight: .medium)).lineLimit(1).fixedSize()
                .foregroundStyle(kind == .primary ? Color.white : kind == .danger ? Theme.bad : Theme.ink)
                .padding(.horizontal, 14).frame(height: 32)
                .background(kind == .primary ? Theme.fill : Theme.raised, in: shape)
                .overlay(shape.fill(Color.white.opacity(hovering && isEnabled ? 0.09 : 0)))
                .overlay(shape.strokeBorder(kind == .primary ? Color.white.opacity(0.14) : Theme.line))
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .opacity(isEnabled ? 1 : 0.45)
                .contentShape(shape)
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: 0.12), value: hovering)
                .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
        }
    }
}

extension ButtonStyle where Self == InkButton {
    static var primary: InkButton { InkButton(kind: .primary) }
    static var quiet: InkButton { InkButton() }
    static var danger: InkButton { InkButton(kind: .danger) }
}

struct TrashButton: View {
    let label: String
    let action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            Image(systemName: "trash").font(.system(size: 12)).foregroundStyle(hovering ? Theme.bad : Theme.soft)
                .frame(width: 28, height: 28).background(hovering ? Theme.raised : .clear, in: Circle()).contentShape(Circle())
        }
        .buttonStyle(.plain).onHover { hovering = $0 }.help(label).accessibilityLabel(label)
    }
}

struct StepControl: View {
    let label: String
    let text: String
    @Binding var value: Int
    let range: ClosedRange<Int>

    private func button(_ symbol: String, _ step: Int) -> some View {
        Button { value = min(range.upperBound, max(range.lowerBound, value + step)) } label: {
            Image(systemName: symbol).font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.ink)
                .frame(width: 30, height: 28).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(!range.contains(value + step))
    }

    var body: some View {
        HStack(spacing: 0) {
            button("minus", -1)
            Text(text).font(.system(size: 13, weight: .medium)).monospacedDigit().foregroundStyle(Theme.ink).frame(minWidth: 62)
            button("plus", 1)
        }
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label).accessibilityValue(text)
        .accessibilityAdjustableAction { value = min(range.upperBound, max(range.lowerBound, value + ($0 == .increment ? 1 : -1))) }
    }
}

struct KeyCap: View {
    let name: String
    var width: CGFloat?
    var height: CGFloat = 26
    var tone: Color?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Group {
            // The lone backtick is hard to recognise. The real key also shows its tilde.
            if name == "`" { VStack(spacing: -7) { Text("~").font(.system(size: 12, weight: .semibold)); Text("`").font(.system(size: 17, weight: .bold)).offset(y: 5) } }
            else { Text(name).font(.system(size: name.count > 1 ? 11 : 13, weight: .semibold)) }
        }
        .foregroundStyle(tone == nil ? Theme.ink : .white)
        .padding(.horizontal, 7)
        .frame(minWidth: 28).frame(width: width, height: height)
        .background(tone ?? Theme.surface, in: shape)
        .overlay(shape.strokeBorder(tone == nil ? Theme.line : .white.opacity(0.2)))
        .background(shape.fill(tone?.opacity(0.55) ?? Theme.raised).offset(y: 2))
        .accessibilityLabel(name == "`" ? "Key above Tab" : name)
    }
}

/// A sentence with the ghost of its ending, the way a suggestion looks.
struct GhostText: View {
    let typed: String
    let ghost: String
    let font: Font
    var showsCursor = true
    var body: some View {
        (Text(typed).foregroundStyle(Theme.ink)
            + Text(showsCursor ? "|" : "").foregroundStyle(Theme.nib).fontWeight(.light)
            + Text(ghost).foregroundStyle(Theme.ghost))
            .font(font).fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .ignore).accessibilityLabel(typed + ghost)
    }
}
