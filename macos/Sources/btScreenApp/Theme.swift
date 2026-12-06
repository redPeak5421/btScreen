import SwiftUI
import BTScreenCore

// MARK: - Design Tokens & Unified Metrics

public enum BTScreenTheme {
    // Brand palette — tuned for crisp contrast in both Light and Dark macOS appearances
    public static let brandSapphire = Color(red: 0.14, green: 0.44, blue: 0.96)
    public static let brandCyan = Color(red: 0.05, green: 0.72, blue: 0.92)
    public static let captureEmerald = Color(red: 0.08, green: 0.76, blue: 0.50)
    public static let captureTeal = Color(red: 0.04, green: 0.64, blue: 0.68)
    public static let warningAmber = Color(red: 0.94, green: 0.60, blue: 0.10)
    public static let dangerCoral = Color(red: 0.90, green: 0.27, blue: 0.30)
    public static let neutralSlate = Color(red: 0.48, green: 0.53, blue: 0.60)

    public static let brandGradient = LinearGradient(
        colors: [brandSapphire, brandCyan],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    public static let captureGradient = LinearGradient(
        colors: [captureEmerald, captureTeal],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    public static let dangerGradient = LinearGradient(
        colors: [dangerCoral, Color(red: 0.80, green: 0.20, blue: 0.26)],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    // Unified layout geometry
    public static let sidebarWidth: CGFloat = 168
    public static let pagePadding: CGFloat = 16
    public static let sectionSpacing: CGFloat = 10
    public static let cardPadding: CGFloat = 13
    public static let cardCornerRadius: CGFloat = 12
    public static let tileCornerRadius: CGFloat = 9

    // Unified control heights
    public static let pageHeaderHeight: CGFloat = 28
    public static let buttonHeight: CGFloat = 32
    public static let compactButtonHeight: CGFloat = 26
    public static let badgeHeight: CGFloat = 22
    public static let rowHeight: CGFloat = 38
}

// MARK: - Zero-Redundant-Scrollbar Page Container

/// Renders page content directly without an `NSScrollView` whenever it fits the window height
/// (preventing legacy mouse scrollbar tracks), and automatically enables vertical scrolling only when overflow occurs.
public struct AdaptivePageContainer<Content: View>: View {
    @ViewBuilder public let content: () -> Content

    public init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
    }

    public var body: some View {
        ViewThatFits(in: .vertical) {
            content()
                .frame(maxWidth: .infinity, alignment: .topLeading)

            ScrollView(.vertical, showsIndicators: true) {
                content()
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - Unified Page Header

public struct PageHeaderView<Trailing: View>: View {
    public let title: String
    @ViewBuilder public let trailing: () -> Trailing

    public init(
        title: String,
        @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }
    ) {
        self.title = title
        self.trailing = trailing
    }

    public var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Text(title)
                .font(.system(size: 19, weight: .bold))
                .foregroundStyle(.primary)

            Spacer(minLength: 8)
            trailing()
        }
        .frame(height: BTScreenTheme.pageHeaderHeight)
    }
}

// MARK: - Card Surface

public struct GlassCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    let padding: CGFloat
    let cornerRadius: CGFloat
    let highlighted: Bool
    let accentColor: Color

    public func body(content: Content) -> some View {
        content
            .padding(padding)
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.regularMaterial)
                    .overlay {
                        if highlighted {
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .fill(accentColor.opacity(colorScheme == .dark ? 0.09 : 0.05))
                        }
                    }
            }
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        highlighted
                            ? accentColor.opacity(colorScheme == .dark ? 0.48 : 0.38)
                            : Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08),
                        lineWidth: highlighted ? 1.0 : 0.75
                    )
            }
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.20 : 0.045),
                radius: highlighted ? 10 : 6,
                x: 0,
                y: 2
            )
    }
}

public extension View {
    func glassCard(
        padding: CGFloat = BTScreenTheme.cardPadding,
        cornerRadius: CGFloat = BTScreenTheme.cardCornerRadius,
        highlighted: Bool = false,
        accentColor: Color = BTScreenTheme.brandSapphire
    ) -> some View {
        modifier(
            GlassCardModifier(
                padding: padding,
                cornerRadius: cornerRadius,
                highlighted: highlighted,
                accentColor: accentColor
            )
        )
    }
}

// MARK: - Animated Status Pulse Dot

public struct StatusPulseDot: View {
    public let color: Color
    public let isPulsing: Bool
    public let size: CGFloat

    @State private var animatePulse = false

    public init(color: Color, isPulsing: Bool = false, size: CGFloat = 8) {
        self.color = color
        self.isPulsing = isPulsing
        self.size = size
    }

    public var body: some View {
        ZStack {
            if isPulsing {
                Circle()
                    .fill(color.opacity(0.45))
                    .frame(width: size, height: size)
                    .scaleEffect(animatePulse ? 2.2 : 1.0)
                    .opacity(animatePulse ? 0.0 : 0.75)
                    .animation(
                        .easeOut(duration: 1.5).repeatForever(autoreverses: false),
                        value: animatePulse
                    )
            }

            Circle()
                .fill(color)
                .frame(width: size, height: size)
        }
        .frame(width: size * 2.0, height: size * 2.0)
        .onAppear {
            animatePulse = isPulsing
        }
        .onChange(of: isPulsing) { _, pulsing in
            animatePulse = pulsing
        }
    }
}

// MARK: - Uniform-Height Status Badge

public struct StatusBadgePill: View {
    public let text: String
    public let color: Color
    public var icon: String?
    public var isPulsing: Bool

    public init(text: String, color: Color, icon: String? = nil, isPulsing: Bool = false) {
        self.text = text
        self.color = color
        self.icon = icon
        self.isPulsing = isPulsing
    }

    public var body: some View {
        HStack(spacing: 5) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
            } else {
                StatusPulseDot(color: color, isPulsing: isPulsing, size: 6.5)
                    .frame(width: 11, height: 11)
            }
            Text(text)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 9)
        .frame(height: BTScreenTheme.badgeHeight)
        .background(
            Capsule(style: .continuous)
                .fill(color.opacity(0.12))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(color.opacity(0.25), lineWidth: 0.75)
        )
    }
}

// MARK: - Keyboard Keycap Badges

public enum KeycapStyle {
    case standard
    case darkHUD
    case accent
}

public struct KeycapView: View {
    @Environment(\.colorScheme) private var colorScheme

    public let label: String
    public let style: KeycapStyle
    public var compact: Bool

    public init(_ label: String, style: KeycapStyle = .standard, compact: Bool = false) {
        self.label = label
        self.style = style
        self.compact = compact
    }

    private var foregroundColor: Color {
        switch style {
        case .standard: return .primary
        case .darkHUD, .accent: return .white
        }
    }

    private var backgroundColor: Color {
        switch style {
        case .standard:
            return colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.055)
        case .darkHUD:
            return Color.white.opacity(0.16)
        case .accent:
            return Color.white.opacity(0.22)
        }
    }

    private var borderColor: Color {
        switch style {
        case .standard:
            return colorScheme == .dark ? Color.white.opacity(0.18) : Color.black.opacity(0.14)
        case .darkHUD:
            return Color.white.opacity(0.26)
        case .accent:
            return Color.white.opacity(0.32)
        }
    }

    public var body: some View {
        Text(label)
            .font(.system(size: compact ? 10.5 : 11.5, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, compact ? 5 : 6.5)
            .frame(minWidth: compact ? 20 : 23)
            .frame(height: compact ? 20 : 23)
            .background {
                RoundedRectangle(cornerRadius: compact ? 5 : 6, style: .continuous)
                    .fill(backgroundColor)
            }
            .overlay {
                RoundedRectangle(cornerRadius: compact ? 5 : 6, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 0.75)
            }
    }
}

public struct HotkeyKeycapsView: View {
    public let combo: HotkeyCombo
    public let style: KeycapStyle
    public var compact: Bool

    public init(combo: HotkeyCombo, style: KeycapStyle = .standard, compact: Bool = false) {
        self.combo = combo
        self.style = style
        self.compact = compact
    }

    private var tokens: [String] {
        var list: [String] = []
        if combo.modifiers.contains(.leftControl) || combo.modifiers.contains(.rightControl) { list.append("⌃") }
        if combo.modifiers.contains(.leftAlt) || combo.modifiers.contains(.rightAlt) { list.append("⌥") }
        if combo.modifiers.contains(.leftShift) || combo.modifiers.contains(.rightShift) { list.append("⇧") }
        if combo.modifiers.contains(.leftGUI) || combo.modifiers.contains(.rightGUI) { list.append("⌘") }
        list.append(combo.keyLabel.uppercased())
        return list
    }

    public var body: some View {
        HStack(spacing: compact ? 3 : 4) {
            ForEach(Array(tokens.enumerated()), id: \.offset) { _, token in
                KeycapView(token, style: style, compact: compact)
            }
        }
    }
}

// MARK: - Uniform-Height Pill Button Style

public enum TactilePillVariant {
    case primary
    case capture
    case stop
    case secondary
}

public struct TactilePillButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme

    public let variant: TactilePillVariant
    public let compact: Bool
    public let horizontalPadding: CGFloat?

    public init(
        variant: TactilePillVariant = .primary,
        compact: Bool = false,
        horizontalPadding: CGFloat? = nil
    ) {
        self.variant = variant
        self.compact = compact
        self.horizontalPadding = horizontalPadding
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 12 : 13, weight: .semibold))
            .lineLimit(1)
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, horizontalPadding ?? (compact ? 12 : 16))
            .frame(height: compact ? BTScreenTheme.compactButtonHeight : BTScreenTheme.buttonHeight)
            .background {
                Capsule(style: .continuous)
                    .fill(backgroundStyle)
            }
            .overlay {
                Capsule(style: .continuous)
                    .strokeBorder(borderColor, lineWidth: variant == .secondary ? 0.85 : 0.5)
            }
            .shadow(
                color: shadowColor.opacity(isEnabled ? (configuration.isPressed ? 0.10 : 0.22) : 0),
                radius: configuration.isPressed ? 2 : 6,
                x: 0,
                y: configuration.isPressed ? 1 : 2
            )
            .scaleEffect(configuration.isPressed ? 0.98 : 1.0)
            .opacity(isEnabled ? 1.0 : 0.45)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }

    private var foregroundColor: Color {
        switch variant {
        case .primary, .capture, .stop: return .white
        case .secondary: return .primary
        }
    }

    private var backgroundStyle: AnyShapeStyle {
        switch variant {
        case .primary: return AnyShapeStyle(BTScreenTheme.brandGradient)
        case .capture: return AnyShapeStyle(BTScreenTheme.captureGradient)
        case .stop: return AnyShapeStyle(BTScreenTheme.dangerGradient)
        case .secondary:
            return AnyShapeStyle(
                colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.05)
            )
        }
    }

    private var borderColor: Color {
        switch variant {
        case .primary, .capture, .stop:
            return Color.white.opacity(0.20)
        case .secondary:
            return Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.10)
        }
    }

    private var shadowColor: Color {
        switch variant {
        case .primary: return BTScreenTheme.brandSapphire
        case .capture: return BTScreenTheme.captureEmerald
        case .stop: return BTScreenTheme.dangerCoral
        case .secondary: return .clear
        }
    }
}

// MARK: - Section Header

public struct SectionHeaderView<Trailing: View>: View {
    public let title: String
    public var subtitle: String?
    public var icon: String?
    @ViewBuilder public let trailing: () -> Trailing

    public init(
        title: String,
        subtitle: String? = nil,
        icon: String? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }
    ) {
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
        self.trailing = trailing
    }

    public var body: some View {
        HStack(alignment: .center, spacing: 8) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(BTScreenTheme.brandSapphire)
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(BTScreenTheme.brandSapphire.opacity(0.12))
                    )
            }

            Text(title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.primary)

            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)
            trailing()
        }
    }
}
