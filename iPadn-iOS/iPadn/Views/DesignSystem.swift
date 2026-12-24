import SwiftUI
import UIKit
import QuartzCore

// Visual language modeled on the App Store with the iPadn monochrome accent:
// grouped backgrounds, capsule action buttons, ring progress, large titles.
enum UX {
    enum Radius {
        static var card: CGFloat {
            if #available(iOS 26, *) { return 26 }
            return 10
        }
        static let control: CGFloat = 14
        /// Radius of the separated list cards (downloads/decrypt reveal
        /// cards and standaloneCard rows): one value so every list page
        /// draws the same arc.
        static let listCard: CGFloat = 24
        static let inset: CGFloat = 12
        static let hud: CGFloat = 20
        static let skeleton: CGFloat = 4
    }

    /// Colours sampled from the owner's example settings page
    /// (2026-12-24): page #F4F4F6, card white, title near-black,
    /// value/section #58585E, note #73737B, row icon #38383E.
    /// Light values are the sample; dark keeps system grouped tones.
    enum Palette {
        private static func sampled(_ light: UIColor, _ dark: UIColor) -> Color {
            Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? dark : light })
        }
        static let pageBackground = sampled(
            UIColor(red: 0.957, green: 0.957, blue: 0.965, alpha: 1), .systemGroupedBackground)
        static let card = sampled(.white, .secondarySystemGroupedBackground)
        static let primaryText = sampled(
            UIColor(red: 0.063, green: 0.063, blue: 0.075, alpha: 1), .label)
        static let secondaryText = sampled(
            UIColor(red: 0.345, green: 0.345, blue: 0.369, alpha: 1), .secondaryLabel)
        static let tertiaryText = sampled(
            UIColor(red: 0.451, green: 0.451, blue: 0.482, alpha: 1), .tertiaryLabel)
        static let separator = sampled(
            UIColor(red: 0.890, green: 0.890, blue: 0.910, alpha: 1), .separator)
        static let rowIcon = sampled(
            UIColor(red: 0.220, green: 0.220, blue: 0.243, alpha: 1), .label)
    }

    /// Type scale from the same example: row/body 16, value 15,
    /// section 14, note 13, capsule 12. UIFontMetrics keeps Dynamic
    /// Type scaling; large titles and the tab bar stay system-sized.
    enum Fonts {
        private static func scaled(_ size: CGFloat, _ weight: UIFont.Weight, _ style: UIFont.TextStyle) -> Font {
            Font(UIFontMetrics(forTextStyle: style).scaledFont(
                for: UIFont.systemFont(ofSize: size, weight: weight)))
        }
        static var body: Font { scaled(16, .regular, .body) }
        static var bodyMedium: Font { scaled(16, .medium, .body) }
        static var bodySemibold: Font { scaled(16, .semibold, .body) }
        static var value: Font { scaled(15, .regular, .subheadline) }
        static var valueMedium: Font { scaled(15, .medium, .subheadline) }
        static var valueSemibold: Font { scaled(15, .semibold, .subheadline) }
        static var valueBold: Font { scaled(15, .bold, .subheadline) }
        static var section: Font { scaled(14, .regular, .footnote) }
        static var note: Font { scaled(13, .regular, .footnote) }
        static var noteMedium: Font { scaled(13, .medium, .footnote) }
        static var noteSemibold: Font { scaled(13, .semibold, .footnote) }
        static var capsule: Font { scaled(12, .regular, .caption1) }
        static var capsuleMedium: Font { scaled(12, .medium, .caption1) }
        static var capsuleSemibold: Font { scaled(12, .semibold, .caption1) }
        static var capsuleBold: Font { scaled(12, .bold, .caption1) }
    }

    enum Semantic {
        static let positiveText = Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? .systemGreen
                : UIColor(red: 0.122, green: 0.478, blue: 0.239, alpha: 1)
        })
        static let warningText = Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? .systemOrange
                : UIColor(red: 0.698, green: 0.369, blue: 0.0, alpha: 1)
        })
        static let dangerText = Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? .systemRed
                : UIColor(red: 0.765, green: 0.133, blue: 0.122, alpha: 1)
        })

        static func badgeText(for tint: Color) -> Color {
            if tint == .green { return positiveText }
            if tint == .orange { return warningText }
            if tint == .red { return dangerText }
            return tint
        }
    }

    enum Motion {
        /// Crisp tactile spring for press highlights, chevron rotations and toggle feedback.
        static func interactive(_ reduceMotion: Bool) -> Animation? {
            reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.86)
        }
        /// Smooth layout spring for expand/collapse, selection bars and card reveals.
        static func layout(_ reduceMotion: Bool) -> Animation? {
            reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.88)
        }
        /// Subtle crossfade for toolbar principal icon and status swaps.
        static func gentle(_ reduceMotion: Bool) -> Animation? {
            reduceMotion ? nil : .easeInOut(duration: 0.18)
        }
        /// Restrained pop-in spring for blocking HUDs and floating surfaces.
        static func hud(_ reduceMotion: Bool) -> Animation? {
            reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.88)
        }
    }

    static func motion(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.9)
    }
    static let tint = Color.accentColor
    static let buttonTint = Color.accentColor
    static let onAccent = Color(uiColor: .systemBackground)
    /// Item 128: "已安装" capsule text, medium gray (lighter in dark
    /// mode so it stays readable on the dark fill). The disabled
    /// fade still applies on top of this.
    static let mutedCapsuleText = Color(uiColor: UIColor { traits in
        UIColor(white: traits.userInterfaceStyle == .dark ? 0.65 : 0.51, alpha: 1)
    })
    /// The monochrome accent is near-white in dark mode, which would make an "on" switch
    /// track blend into its white thumb; switch to system green there.
    static let switchTint = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? .systemGreen : (UIColor(named: "AccentColor") ?? .label)
    })
    static let iconCorner: CGFloat = 0.2237
    @MainActor private static let selectionGenerator = UISelectionFeedbackGenerator()
    @MainActor private static let lightImpactGenerator = UIImpactFeedbackGenerator(style: .light)
    @MainActor private static let softImpactGenerator = UIImpactFeedbackGenerator(style: .soft)
    @MainActor private static let notificationGenerator = UINotificationFeedbackGenerator()
    @MainActor static func prepare() {
        selectionGenerator.prepare()
        lightImpactGenerator.prepare()
    }
    @MainActor static func feedback() {
        selectionGenerator.selectionChanged()
        selectionGenerator.prepare()
    }
    @MainActor static func tapLight() {
        lightImpactGenerator.impactOccurred(intensity: 0.72)
        lightImpactGenerator.prepare()
    }
    @MainActor static func tapSoft() {
        softImpactGenerator.impactOccurred(intensity: 0.6)
        softImpactGenerator.prepare()
    }
    @MainActor static func success() {
        notificationGenerator.notificationOccurred(.success)
        notificationGenerator.prepare()
    }
    @MainActor static func warning() {
        notificationGenerator.notificationOccurred(.warning)
        notificationGenerator.prepare()
    }
    @MainActor static func error() {
        notificationGenerator.notificationOccurred(.error)
        notificationGenerator.prepare()
    }
    @MainActor static func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
    static var toolbarMoreSymbol: String {
        if #available(iOS 26, *) { return "ellipsis" }
        return "ellipsis.circle"
    }
}

/// Full-width primary action (App Store sign-in "继续" style).
struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(UX.Fonts.bodySemibold)
            .foregroundStyle(configuration.role == .destructive ? Color.white : UX.onAccent)
            .padding(.horizontal, 16).padding(.vertical, 14)
            .background((configuration.role == .destructive ? Color.red : UX.buttonTint).opacity(configuration.isPressed ? 0.8 : 1),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .opacity(enabled ? 1 : 0.35)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .animation(reduceMotion ? nil : .compatibleSnappy(duration: 0.15), value: configuration.isPressed)
            .hoverEffect(.lift)
            .compatibleOnChange(of: configuration.isPressed) { down in if down { UX.prepare() } }
    }
}
typealias MonochromeButtonStyle = PrimaryButtonStyle

/// Crisp tactile press feedback (`0.97` spring scale + light dim) for capsule filter pills and menus.
struct TactilePillButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.80 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .animation(UX.Motion.interactive(reduceMotion), value: configuration.isPressed)
            .hoverEffect(.highlight)
            .compatibleOnChange(of: configuration.isPressed) { down in if down { UX.prepare() } }
    }
}

/// RTL-safe disclosure indicator with fixed horizontal footprint and smooth optional rotation.
struct DisclosureChevron: View {
    var rotated = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        Image(systemName: "chevron.forward")
            .font(UX.Fonts.noteSemibold)
            .foregroundStyle(UX.Palette.tertiaryText)
            .frame(width: 12, alignment: .center)
            .rotationEffect(.degrees(rotated ? 90 : 0))
            .animation(UX.Motion.interactive(reduceMotion), value: rotated)
            .accessibilityHidden(true)
    }
}

/// Constrains page content to a comfortable reading width on regular-width iPad canvases.
private struct ReadablePageWidthModifier: ViewModifier {
    let maxWidth: CGFloat
    @Environment(\.horizontalSizeClass) private var sizeClass
    func body(content: Content) -> some View {
        if sizeClass == .regular {
            content
                .frame(maxWidth: maxWidth)
                .frame(maxWidth: .infinity)
        } else {
            content
        }
    }
}

extension View {
    func readablePageWidth(_ maxWidth: CGFloat = 720) -> some View {
        modifier(ReadablePageWidthModifier(maxWidth: maxWidth))
    }
}


/// System switch with a tint that stays legible in both appearances (see `UX.switchTint`).
struct TintedSwitchToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(configuration).toggleStyle(.switch).tint(UX.switchTint)
    }
}

private struct CapsuleAppearanceModifier: ViewModifier {
    let pressed: Bool
    let enabled: Bool
    let suppressesPress: Bool
    let pressScale: CGFloat
    let pressOpacity: Double
    var managesPressAndEnabled = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let down = pressed && !suppressesPress
        content
            .environment(\.isEnabled, enabled || suppressesPress)
            .font(UX.Fonts.valueBold)
            .lineLimit(1)
            // Capsule labels ("Download", "Get") must never be clipped.
            .fixedSize(horizontal: true, vertical: false)
            // Item 128: every capsule is the search-box light gray
            // with label-colored text; no pure-black filled variant.
            .foregroundStyle(UX.tint)
            .padding(.horizontal, 16).frame(minWidth: 74, minHeight: 30)
            .background(Color(.tertiarySystemFill), in: Capsule())
            .opacity(managesPressAndEnabled ? (down ? pressOpacity : enabled || suppressesPress ? 1 : 0.4) : 1)
            .scaleEffect(managesPressAndEnabled && down && !reduceMotion ? pressScale : 1)
            .animation(managesPressAndEnabled && !reduceMotion ? .compatibleSnappy(duration: 0.14) : nil, value: down)
            .contentShape(Capsule())
    }
}

/// Shared touch-down tracker so custom UIKit tap targets highlight on finger-down
/// while cancelling cleanly during list scroll or horizontal swipe gestures.
final class TactileContainerView: UIView {
    var onPressChange: ((Bool) -> Void)?
    private var pressed = false

    private func setPressed(_ down: Bool) {
        guard pressed != down else { return }
        pressed = down
        if down { UX.prepare() }
        onPressChange?(down)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        setPressed(true)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first else { return }
        setPressed(bounds.insetBy(dx: -12, dy: -12).contains(touch.location(in: self)))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        setPressed(false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        setPressed(false)
    }
}

private struct TactileTapOverlay: UIViewRepresentable {
    let enabled: Bool
    let onPressChange: (Bool) -> Void
    let onTap: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> TactileContainerView {
        let view = TactileContainerView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.isAccessibilityElement = false
        view.onPressChange = { [weak coordinator = context.coordinator] down in
            coordinator?.handlePressChange(down)
        }
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped))
        tap.cancelsTouchesInView = true
        tap.delaysTouchesBegan = false
        tap.delaysTouchesEnded = false
        tap.delegate = context.coordinator
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ uiView: TactileContainerView, context: Context) {
        context.coordinator.parent = self
        uiView.isUserInteractionEnabled = enabled
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: TactileTapOverlay
        init(parent: TactileTapOverlay) { self.parent = parent }

        func handlePressChange(_ down: Bool) {
            parent.onPressChange(down)
        }

        @objc func tapped() {
            guard parent.enabled else { return }
            parent.onTap()
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            parent.enabled
        }
    }
}

private struct TactileNavigationTapModifier: ViewModifier {
    let enabled: Bool
    let pressScale: CGFloat
    let pressOpacity: Double
    let onTap: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.revealSuppressesPress) private var suppressesPress
    @State private var pressed = false
    @State private var downAt: CFTimeInterval = 0
    @State private var pulseClearWork: DispatchWorkItem?

    func body(content: Content) -> some View {
        let active = pressed && enabled && !suppressesPress
        content
            .opacity(active ? pressOpacity : (enabled || suppressesPress ? 1 : 0.4))
            .scaleEffect(active && !reduceMotion ? pressScale : 1)
            .animation(reduceMotion ? nil : .compatibleSnappy(duration: 0.14), value: active)
            .overlay {
                TactileTapOverlay(
                    enabled: enabled && !suppressesPress,
                    onPressChange: { down in
                        if down {
                            pulseClearWork?.cancel()
                            pulseClearWork = nil
                            downAt = CACurrentMediaTime()
                            pressed = true
                        } else if pulseClearWork == nil {
                            pressed = false
                        }
                    },
                    onTap: {
                        let elapsed = downAt > 0 ? CACurrentMediaTime() - downAt : 0
                        downAt = 0
                        if !reduceMotion && elapsed < 0.06 {
                            pulseClearWork?.cancel()
                            pressed = true
                            let work = DispatchWorkItem {
                                pulseClearWork = nil
                                pressed = false
                            }
                            pulseClearWork = work
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
                        } else {
                            pressed = false
                        }
                        onTap()
                    }
                )
            }
    }
}

extension View {
    /// Scroll-safe, swipe-safe tap control for buttons nested inside a List `NavigationLink`.
    func tactileNavigationTap(enabled: Bool = true, pressScale: CGFloat = 0.94, pressOpacity: Double = 0.72,
                              onTap: @escaping () -> Void) -> some View {
        modifier(TactileNavigationTapModifier(enabled: enabled, pressScale: pressScale, pressOpacity: pressOpacity, onTap: onTap))
    }
}

/// App Store "获取 / 打开" capsule.
struct CapsuleButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.revealSuppressesPress) private var suppressesPress
    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && !suppressesPress
        configuration.label
            .modifier(CapsuleAppearanceModifier(pressed: pressed, enabled: enabled,
                                              suppressesPress: suppressesPress, pressScale: 0.94, pressOpacity: 0.72))
            .hoverEffect(.lift)
            .compatibleOnChange(of: pressed) { down in if down { UX.prepare() } }
    }
}

/// Primary row action pill: native `Button` outside `NavigationLink`, or
/// scroll-safe UIKit tap overlay inside a `NavigationLink` row so tapping
/// "Get" doesn't also push the detail page.
struct RowCapsule: View {
    let title: LocalizedStringKey
    var enabled = true
    var insideNavigationLink = false
    var haptic = true
    let action: () -> Void
    @Environment(\.revealSuppressesPress) private var suppressesPress
    var body: some View {
        if insideNavigationLink {
            Text(title)
                .modifier(CapsuleAppearanceModifier(pressed: false, enabled: enabled,
                                                  suppressesPress: suppressesPress, pressScale: 1, pressOpacity: 1,
                                                  managesPressAndEnabled: false))
                .tactileNavigationTap(enabled: enabled) {
                    if haptic { UX.tapLight() }
                    action()
                }
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(title)
                .accessibilityAction {
                    if enabled {
                        if haptic { UX.tapLight() }
                        action()
                    }
                }
        } else {
            Button {
                if haptic { UX.tapLight() }
                action()
            } label: {
                Text(title)
            }
            .buttonStyle(CapsuleButtonStyle())
            .disabled(!enabled)
            .accessibilityLabel(title)
        }
    }
}

/// App Store button display state for pill-to-ring morph animations.
enum AppStoreActionPhase: Equatable {
    case capsule(title: String, enabled: Bool = true, muted: Bool = false)
    case loading
    case downloading(Double)
    case processing
    case completedCheck

    var isCircular: Bool {
        switch self {
        case .loading, .downloading, .processing, .completedCheck: return true
        case .capsule: return false
        }
    }

    var isProcessing: Bool {
        if case .processing = self { return true }
        return false
    }

    var isCompletedCheck: Bool {
        if case .completedCheck = self { return true }
        return false
    }

    var isEnabled: Bool {
        switch self {
        case .capsule(_, let enabled, _): return enabled
        case .loading, .downloading, .processing, .completedCheck: return true
        }
    }
}

struct PillButtonPressStyle: ButtonStyle {
    let scale: CGFloat
    let opacity: Double
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.revealSuppressesPress) private var suppressesPress
    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && !suppressesPress
        configuration.label
            .opacity(pressed ? opacity : (enabled || suppressesPress ? 1 : 0.4))
            .scaleEffect(pressed && !reduceMotion ? scale : 1)
            .hoverEffect(.lift)
            .animation(reduceMotion ? nil : .compatibleSnappy(duration: 0.14), value: pressed)
            .compatibleOnChange(of: pressed) { down in if down { UX.prepare() } }
    }
}

/// Monochrome App Store action control that smoothly morphs a capsule button into
/// a rotating open arc while loading and a clockwise progress ring while downloading.
struct AppStoreActionButton: View {
    let phase: AppStoreActionPhase
    var alignment: Alignment = .center
    var minSlotHeight: CGFloat = 36
    var insideNavigationLink = false
    var showsStopSquare = true
    var ringSymbol = "pause.fill"
    var usesSpinningProcessingRing = false
    var accessibilityLabelText: String? = nil
    var accessibilityValueText: String? = nil
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.revealSuppressesPress) private var suppressesPress

    @State private var lastTitle = "获取"
    @State private var lastMuted = false
    @State private var pillWidth: CGFloat = 74
    @State private var pillHeight: CGFloat = 30

    private var morphAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.84)
    }

    private var isCircular: Bool { phase.isCircular }
    private var ringSize: CGFloat { max(30, dynamicTypeSize.isAccessibilitySize ? min(36, pillHeight) : 30) }
    private var slotMinWidth: CGFloat { max(74, pillWidth) }
    private var activeTitle: String {
        if case .capsule(let title, _, _) = phase, !title.isEmpty { return title }
        return lastTitle
    }
    private var activeMuted: Bool {
        if case .capsule(_, _, let muted) = phase { return muted }
        return lastMuted
    }
    private var ringProgress: Double? {
        switch phase {
        case .downloading(let fraction): return fraction
        case .loading, .processing, .completedCheck: return nil
        case .capsule: return nil
        }
    }
    private var targetWidth: CGFloat {
        if isCircular { return ringSize }
        return max(74, pillWidth)
    }
    private var targetHeight: CGFloat {
        if isCircular { return ringSize }
        return max(30, pillHeight)
    }

    @ViewBuilder private var morphBody: some View {
        let circular = isCircular
        let completedCheck = phase.isCompletedCheck
        let processingRing = usesSpinningProcessingRing && phase.isProcessing
        let showPill = !circular
        ZStack {
            ZStack {
                Capsule()
                    .fill(Color(.tertiarySystemFill))
                    .opacity(showPill ? 1 : 0)
                    .animation(
                        reduceMotion
                            ? nil
                            : (showPill ? .easeOut(duration: 0.18).delay(0.05) : .easeOut(duration: 0.12)),
                        value: showPill
                    )
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.20), value: activeMuted)

                Text(LocalizedStringKey(activeTitle))
                    .font(UX.Fonts.valueBold)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 0.75 : 1.0)
                    .foregroundStyle(activeMuted ? UX.mutedCapsuleText : UX.tint)
                    .padding(.horizontal, 16)
                    .opacity(showPill ? 1 : 0)
                    .scaleEffect(showPill || reduceMotion ? 1 : 0.72)
                    .animation(
                        reduceMotion
                            ? nil
                            : (showPill ? .easeOut(duration: 0.18).delay(0.08) : .easeOut(duration: 0.10)),
                        value: showPill
                    )
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: activeTitle)
            }
            .frame(width: targetWidth, height: targetHeight)
            .clipShape(Capsule())
            .opacity(phase.isEnabled ? 1 : 0.45)
            .animation(morphAnimation, value: circular)

            if circular {
                Group {
                    if completedCheck {
                        CompletionRing(outerPadding: 0)
                    } else if processingRing {
                        SpinningRing(outerPadding: 0)
                    } else {
                        ProgressRing(
                            progress: ringProgress,
                            symbol: ringSymbol,
                            showsStopSquare: showsStopSquare,
                            size: ringSize,
                            outerPadding: 0
                        )
                    }
                }
                .transition(
                    reduceMotion
                        ? .opacity
                        : .asymmetric(
                            insertion: .opacity
                                .combined(with: .scale(scale: 0.76))
                                .animation(.spring(response: 0.30, dampingFraction: 0.82).delay(0.05)),
                            removal: .opacity
                                .combined(with: .scale(scale: 0.74))
                                .animation(.easeIn(duration: 0.10))
                        )
                )
            }
        }
        .frame(width: targetWidth, height: targetHeight)
        .animation(morphAnimation, value: circular)
        .animation(morphAnimation, value: completedCheck)
        .animation(morphAnimation, value: processingRing)
        .background {
            Text(LocalizedStringKey(activeTitle))
                .font(UX.Fonts.valueBold)
                .lineLimit(1)
                .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 0.75 : 1.0)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 16)
                .frame(minWidth: 74, minHeight: 30)
                .hidden()
                .accessibilityHidden(true)
                .compatibleOnGeometryChange(for: CGSize.self) { $0.size } action: { size in
                    let nextWidth = max(74, size.width.rounded(.up))
                    let nextHeight = max(30, size.height.rounded(.up))
                    if size.width > 0, abs(nextWidth - pillWidth) > 0.5 { pillWidth = nextWidth }
                    if size.height > 0, abs(nextHeight - pillHeight) > 0.5 { pillHeight = nextHeight }
                }
        }
        .frame(minWidth: slotMinWidth, minHeight: minSlotHeight, alignment: alignment)
        .animation(morphAnimation, value: slotMinWidth)
        .contentShape(Rectangle())
        .onAppear { syncCachedCapsule(phase) }
        .compatibleOnChange(of: phase) { next in syncCachedCapsule(next) }
    }

    private func syncCachedCapsule(_ current: AppStoreActionPhase) {
        if case .capsule(let title, _, let muted) = current {
            lastTitle = title
            lastMuted = muted
        }
    }

    private var accessibleLabel: Text {
        accessibilityLabelText.map { Text(verbatim: $0) } ?? Text(LocalizedStringKey(activeTitle))
    }

    var body: some View {
        let enabled = phase.isEnabled
        if insideNavigationLink {
            morphBody
                .tactileNavigationTap(
                    enabled: enabled && !suppressesPress,
                    pressScale: isCircular ? 0.90 : 0.94,
                    pressOpacity: isCircular ? 0.65 : 0.72
                ) {
                    UX.tapLight()
                    action()
                }
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(accessibleLabel)
                .accessibilityValue(Text(accessibilityValueText ?? ""))
                .accessibilityAction {
                    guard enabled else { return }
                    UX.tapLight()
                    action()
                }
        } else {
            Button {
                UX.tapLight()
                action()
            } label: {
                morphBody
            }
            .buttonStyle(PillButtonPressStyle(scale: isCircular ? 0.90 : 0.94, opacity: isCircular ? 0.65 : 0.72))
            .disabled(!enabled)
            .accessibilityLabel(accessibleLabel)
            .accessibilityValue(Text(accessibilityValueText ?? ""))
        }
    }
}

/// RenderServer GPU-driven 120Hz spinning arc backed by `CAShapeLayer` + `CABasicAnimation`,
/// keeping loading rings locked at 120Hz with zero per-frame main-thread SwiftUI diffing.
struct SpinningArcLayerView: UIViewRepresentable {
    var arcFraction: CGFloat = 0.78
    var lineWidth: CGFloat = 3.0
    var strokeInset: CGFloat = 1.5
    var duration: CFTimeInterval = 0.85
    var reduceMotion: Bool = false

    final class ArcUIView: UIView {
        private static let rotationKey = "ipadn.spinning.arc.rotation"
        private let arcLayer = CAShapeLayer()
        private var lastBounds: CGRect = .zero
        private var lastArcFraction: CGFloat = -1
        private var lastLineWidth: CGFloat = -1
        private var lastStrokeInset: CGFloat = -1
        private var lastDuration: CFTimeInterval = -1
        private var foregroundObserver: NSObjectProtocol?

        var arcFraction: CGFloat = 0.78
        var lineWidth: CGFloat = 3.0
        var strokeInset: CGFloat = 1.5
        var duration: CFTimeInterval = 0.85
        var isReduceMotionEnabled: Bool = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
            backgroundColor = .clear
            isOpaque = false
            arcLayer.fillColor = UIColor.clear.cgColor
            arcLayer.lineCap = .round
            arcLayer.strokeStart = 0
            layer.addSublayer(arcLayer)
            updateColor()
            if #available(iOS 17.0, *) {
                registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: ArcUIView, _) in
                    self.updateColor()
                }
            }
            foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncAnimation(force: false) }
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        deinit {
            if let foregroundObserver {
                NotificationCenter.default.removeObserver(foregroundObserver)
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil {
                arcLayer.removeAnimation(forKey: Self.rotationKey)
            } else {
                updateColor()
                syncGeometryIfNeeded()
                syncAnimation(force: true)
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            syncGeometryIfNeeded()
            syncAnimation(force: false)
        }

        override func tintColorDidChange() {
            super.tintColorDidChange()
            updateColor()
        }

        override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
            super.traitCollectionDidChange(previousTraitCollection)
            if #available(iOS 17.0, *) { return }
            if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
                updateColor()
            }
        }

        func apply(arcFraction: CGFloat, lineWidth: CGFloat, strokeInset: CGFloat, duration: CFTimeInterval, reduceMotion: Bool) {
            let motionChanged = self.isReduceMotionEnabled != reduceMotion
            let durationChanged = abs(self.duration - duration) > 0.001
            self.arcFraction = arcFraction
            self.lineWidth = lineWidth
            self.strokeInset = strokeInset
            self.duration = duration
            self.isReduceMotionEnabled = reduceMotion
            syncGeometryIfNeeded()
            updateColor()
            if motionChanged || durationChanged {
                syncAnimation(force: true)
            } else {
                syncAnimation(force: false)
            }
        }

        func teardown() {
            arcLayer.removeAnimation(forKey: Self.rotationKey)
        }

        private func updateColor() {
            let color = (UIColor(named: "AccentColor") ?? tintColor ?? UIColor.label)
                .resolvedColor(with: traitCollection)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            arcLayer.strokeColor = color.cgColor
            CATransaction.commit()
        }

        private func syncGeometryIfNeeded() {
            guard bounds.width > 0, bounds.height > 0 else { return }
            if lastBounds == bounds,
               abs(lastArcFraction - arcFraction) < 0.0001,
               abs(lastLineWidth - lineWidth) < 0.0001,
               abs(lastStrokeInset - strokeInset) < 0.0001 {
                return
            }
            lastBounds = bounds
            lastArcFraction = arcFraction
            lastLineWidth = lineWidth
            lastStrokeInset = strokeInset
            let rect = bounds.insetBy(dx: strokeInset, dy: strokeInset)
            let radius = max(1, min(rect.width, rect.height) * 0.5)
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            let startAngle = -CGFloat.pi / 2
            let endAngle = startAngle + CGFloat.pi * 2 * max(0.05, min(1, arcFraction))
            let path = UIBezierPath(arcCenter: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: true)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            arcLayer.frame = bounds
            arcLayer.lineWidth = lineWidth
            arcLayer.path = path.cgPath
            CATransaction.commit()
        }

        private func syncAnimation(force: Bool) {
            guard window != nil, !isReduceMotionEnabled, !UIAccessibility.isReduceMotionEnabled, duration > 0 else {
                arcLayer.removeAnimation(forKey: Self.rotationKey)
                return
            }
            if !force, abs(lastDuration - duration) < 0.001, arcLayer.animation(forKey: Self.rotationKey) != nil {
                return
            }
            lastDuration = duration
            let anim = CABasicAnimation(keyPath: "transform.rotation.z")
            anim.fromValue = 0.0
            anim.toValue = Double.pi * 2.0
            anim.duration = duration
            anim.repeatCount = .infinity
            anim.isRemovedOnCompletion = false
            anim.timingFunction = CAMediaTimingFunction(name: .linear)
            if #available(iOS 15.0, *) {
                anim.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            }
            arcLayer.removeAnimation(forKey: Self.rotationKey)
            arcLayer.add(anim, forKey: Self.rotationKey)
        }
    }

    func makeUIView(context: Context) -> ArcUIView {
        let view = ArcUIView()
        view.apply(arcFraction: arcFraction, lineWidth: lineWidth, strokeInset: strokeInset, duration: duration, reduceMotion: reduceMotion)
        return view
    }

    func updateUIView(_ uiView: ArcUIView, context: Context) {
        uiView.apply(arcFraction: arcFraction, lineWidth: lineWidth, strokeInset: strokeInset, duration: duration, reduceMotion: reduceMotion)
    }

    static func dismantleUIView(_ uiView: ArcUIView, coordinator: ()) {
        uiView.teardown()
    }
}

/// App Store download progress: an open monochrome spinning arc while waiting,
/// or a clockwise circular progress ring with a stop/pause glyph inside.
struct ProgressRing: View {
    var progress: Double?
    var symbol = "pause.fill"
    var showsStopSquare = false
    var size: CGFloat = 30
    var trackLineWidth: CGFloat = 3.0
    var guideLineWidth: CGFloat = 3.0
    var outerPadding: CGFloat = 7
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Keeps strokes inside `size × size` so surrounding `Capsule()` morph clips never slice the ring in half.
    private var strokeInset: CGFloat {
        max(trackLineWidth, guideLineWidth) / 2
    }

    var body: some View {
        ZStack {
            Circle()
                .inset(by: strokeInset)
                .stroke(UX.tint.opacity(0.18), lineWidth: guideLineWidth)
                .opacity(progress == nil ? 0 : 1)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: progress == nil)
            if let progress {
                Circle()
                    .inset(by: strokeInset)
                    .trim(from: 0, to: max(0.02, min(1, progress)))
                    .stroke(UX.tint, style: StrokeStyle(lineWidth: trackLineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(reduceMotion ? nil : .linear(duration: 0.25), value: progress)
                if showsStopSquare {
                    RoundedRectangle(cornerRadius: 2.2, style: .continuous)
                        .fill(UX.tint)
                        .frame(width: 9, height: 9)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.6)))
                } else if !symbol.isEmpty {
                    Image(systemName: symbol).font(.system(size: 10, weight: .bold)).foregroundStyle(UX.tint)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.6)))
                }
            } else {
                SpinningArcLayerView(arcFraction: 0.78, lineWidth: trackLineWidth,
                                     strokeInset: strokeInset, duration: 0.85,
                                     reduceMotion: reduceMotion)
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.86), value: progress == nil)
        .frame(width: size, height: size)
        .padding(outerPadding)
        .contentShape(Circle())
    }
}

/// The ring while a finished download is checked and prepared: an arc that
/// keeps turning on the same track, so the ring never disappears mid-task.
struct SpinningRing: View {
    var outerPadding: CGFloat = 7
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        ZStack {
            Circle().stroke(Color(.tertiarySystemFill), lineWidth: 3)
            SpinningArcLayerView(arcFraction: 0.28, lineWidth: 3, strokeInset: 1.5,
                                 duration: 0.9, reduceMotion: reduceMotion)
        }
        .frame(width: 30, height: 30)
        .padding(outerPadding)
    }
}

/// Telegram's finished state: the ring closes and a check draws inside it.
struct CompletionRing: View {
    var outerPadding: CGFloat = 7
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var ring: CGFloat = 0.28
    @State private var check: CGFloat = 0
    @State private var pop: CGFloat = 1
    var body: some View {
        ZStack {
            Circle().stroke(Color(.tertiarySystemFill), lineWidth: 3)
            Circle().trim(from: 0, to: ring)
                .stroke(Color.green, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            CheckShape().trim(from: 0, to: check)
                .stroke(Color.green, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                .frame(width: 13, height: 10)
        }
        .frame(width: 30, height: 30)
        .scaleEffect(pop)
        .padding(outerPadding)
        .onAppear {
            guard !reduceMotion else { ring = 1; check = 1; return }
            withAnimation(.easeOut(duration: 0.25)) { ring = 1 }
            withAnimation(.easeOut(duration: 0.2).delay(0.2)) { check = 1 }
            withAnimation(.spring(response: 0.25, dampingFraction: 0.5).delay(0.35)) { pop = 1.12 }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7).delay(0.5)) { pop = 1 }
        }
        .accessibilityLabel("下载完成")
    }
}

struct CheckShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.36, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        return path
    }
}

struct EmptyState: View {
    let title: LocalizedStringKey
    var message: LocalizedStringKey? = nil
    var symbol: String? = nil
    var actionTitle: LocalizedStringKey? = nil
    var action: (() -> Void)? = nil
    var body: some View {
        VStack(spacing: 10) {
            if let symbol {
                // Fixed icon box: symbols have different glyph heights
                // at the same font size, and the card must not change
                // height from page to page.
                Image(systemName: symbol).font(.system(size: 44, weight: .light)).foregroundStyle(UX.Palette.secondaryText)
                    .frame(height: 52)
                    .padding(.bottom, 6)
            }
            Text(title).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
            if let message {
                Text(message).font(UX.Fonts.value).foregroundStyle(UX.Palette.secondaryText).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let actionTitle, let action {
                Button(actionTitle, action: action).buttonStyle(CapsuleButtonStyle()).padding(.top, 8)
            }
        }.padding(.vertical, 28).frame(maxWidth: .infinity).padding(.horizontal, 12)
    }
}

struct InlineIssue: View {
    /// Already in its final language: service errors and store state arrive as text.
    let message: String
    var retry: (() -> Void)? = nil
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(UX.Semantic.warningText).font(.title3)
            VStack(alignment: .leading, spacing: 8) {
                Text(message).font(UX.Fonts.value).fixedSize(horizontal: false, vertical: true)
                if let retry { Button("重试", action: retry).buttonStyle(CapsuleButtonStyle()) }
            }
        }.padding(.vertical, 6)
    }
}

/// In-list search field. `capsule` is the App Store search-tab bar: a
/// full-width pill that searches from the keyboard's Search key.
extension View {
    /// Item 123: tapping anywhere outside the focused text field
    /// dismisses the keyboard; scrolling dismisses it too. The tap
    /// is simultaneous, so rows and buttons still work — the
    /// keyboard simply goes away with them.
    func dismissKeyboardOnOutsideTap() -> some View {
        // Item 128: .immediately, so any list scroll dismisses the
        // keyboard (.interactively only followed a downward drag).
        scrollDismissesKeyboard(.immediately)
            .simultaneousGesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onEnded { value in
                        // Item 126: only taps count here; scrolls are
                        // handled by scrollDismissesKeyboard. Acting
                        // on scroll-end too made the keyboard bounce.
                        guard abs(value.translation.width) < 10,
                              abs(value.translation.height) < 10,
                              let window = UIApplication.shared.connectedScenes
                            .compactMap({ $0 as? UIWindowScene })
                            .flatMap(\.windows)
                            .first(where: \.isKeyWindow) else { return }
                        // The判定范围 is the whole search capsule plus
                        // a surrounding margin, not just the inner
                        // text field: taps on the capsule edge used
                        // to open then instantly dismiss the keyboard.
                        func expandedFrame(of view: UIView) -> CGRect {
                            view.convert(view.bounds, to: window)
                                .insetBy(dx: -28, dy: -18)
                        }
                        if let responder = window.firstResponderView {
                            if !expandedFrame(of: responder).contains(value.location) {
                                responder.resignFirstResponder()
                            }
                        } else if let field = window.textFields.first(where: {
                            expandedFrame(of: $0).contains(value.location)
                        }) {
                            field.becomeFirstResponder()
                        }
                    }
            )
    }
}

private extension UIView {
    var textFields: [UITextField] {
        var found: [UITextField] = []
        if let field = self as? UITextField, field.isUserInteractionEnabled, !field.isHidden {
            found.append(field)
        }
        for sub in subviews { found += sub.textFields }
        return found
    }
    var firstResponderView: UIView? {
        if isFirstResponder { return self }
        for sub in subviews {
            if let found = sub.firstResponderView { return found }
        }
        return nil
    }
}

struct SearchInput: View {
    @Binding var text: String
    var placeholder: LocalizedStringKey
    var capsule = false
    var submit: (() -> Void)? = nil
    var clear: (() -> Void)? = nil
    @FocusState private var focused: Bool
    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(UX.Palette.secondaryText)
            TextField(placeholder, text: $text).textInputAutocapitalization(.never).autocorrectionDisabled()
                .submitLabel(.search).focused($focused)
                .onSubmit { focused = false; if !trimmed.isEmpty { submit?() } }
                .accessibilityLabel(placeholder)
            if !text.isEmpty {
                Button { text = ""; clear?() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(UX.Palette.tertiaryText).frame(width: 32, height: 32) }
                    .buttonStyle(.borderless).accessibilityLabel("清空输入")
            }
            if submit != nil && !capsule {
                Button { focused = false; submit?() } label: { Text("搜索").font(UX.Fonts.valueSemibold) }
                    .buttonStyle(.borderless)
                    .disabled(trimmed.isEmpty)
                    .accessibilityLabel("搜索应用").accessibilityIdentifier("search.submit")
            }
        }
        .padding(.leading, capsule ? 14 : 10).padding(.trailing, capsule ? 6 : 8)
        .frame(minHeight: capsule ? 44 : 40)
        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: capsule ? 22 : 10, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .onReceive(NotificationCenter.default.publisher(for: .iPadnFocusSearch)) { _ in
            focused = true
        }
    }
}

/// A section header's 刷新 that turns into a small spinner while busy, in
/// the same place, so nothing around it moves. Taps while busy are ignored.
struct RefreshButton: View {
    let busy: Bool
    let action: () -> Void
    @State private var showsSpinner = false
    var body: some View {
        ZStack(alignment: .trailing) {
            Button("刷新") { if !busy { action() } }
                .font(UX.Fonts.body).textCase(nil)
                .opacity(showsSpinner ? 0 : 1)
            if showsSpinner { ProgressView().controlSize(.small).transition(.opacity) }
        }
        .revealAfterDelay(busy, into: $showsSpinner)
        .accessibilityValue(busy ? "正在刷新" : "")
    }
}

/// Root-tab chrome that pairs with `PageHeader`. The navigation bar stays
/// visible (hiding it made the page jump when popping back from a pushed
/// page); it shows the small title only once the header has scrolled away.
struct RootTabBar: ViewModifier {
    @Environment(\.iPadTopBarActive) private var iPadTopBarActive
    @Environment(\.iPadNativeTopTabBar) private var iPadNativeTopTabBar
    let title: LocalizedStringKey
    let headerScrolledAway: Bool
    func body(content: Content) -> some View {
        content
            .compatibleVerticalContentMargin(.top, 0)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    if iPadTopBarActive {
                        IPadTopTabBarStrip()
                    } else if iPadNativeTopTabBar {
                        Color.clear.frame(width: 1, height: 1)
                            .accessibilityHidden(true)
                    } else {
                        Text(title).font(UX.Fonts.bodySemibold)
                            .opacity(headerScrolledAway ? 1 : 0)
                            .animation(.easeInOut(duration: 0.18), value: headerScrolledAway)
                            .accessibilityHidden(!headerScrolledAway)
                    }
                }
            }
    }
}
private struct ScrolledUnderBarModifier: ViewModifier {
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    let action: (Bool) -> Void
    func body(content: Content) -> some View {
        let threshold: CGFloat = verticalSizeClass == .compact ? 52 : 104
        content.compatibleOnGeometryChange(for: Bool.self) { proxy in
            proxy.frame(in: .global).maxY < threshold
        } action: { action($0) }
    }
}

extension View {
    /// Sets `shown` once `active` has lasted a moment and clears it as soon
    /// as it ends, so quick work (a cache hit) never flashes a spinner.
    func revealAfterDelay(_ active: Bool, into shown: Binding<Bool>, delay: Duration = .milliseconds(300)) -> some View {
        task(id: active) {
            guard active else {
                if shown.wrappedValue { withAnimation(.easeOut(duration: 0.15)) { shown.wrappedValue = false } }
                return
            }
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.15)) { shown.wrappedValue = true }
        }
    }
    func rootTabBar(_ title: LocalizedStringKey, headerScrolledAway: Bool) -> some View {
        modifier(RootTabBar(title: title, headerScrolledAway: headerScrolledAway))
    }
    /// Reports whether this view has scrolled up under the navigation bar.
    func onScrolledUnderBar(_ action: @escaping (Bool) -> Void) -> some View {
        modifier(ScrolledUnderBarModifier(action: action))
    }
}

/// The soft segmented bar used in section headers (items 100/103):
/// light-gray capsule track, white capsule on the selected segment,
/// selected text medium gray (not bold, not black), unselected text
/// the header gray. One component so the purchased filter and the
/// chart switcher keep identical height, font, radius and padding;
/// only the width adapts to the option count.
struct SegmentedBar<Option: Hashable>: View {
    let options: [(value: Option, title: LocalizedStringKey)]
    let selection: Option
    /// Item 128: stretch segments equally to the full width
    /// (install sheet, aligned with the cards above it).
    var expands = false
    var onSelect: (Option) -> Void

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.value) { option in
                let selected = option.value == selection
                Button {
                    UX.feedback()
                    // Item 126: instant switch, no text slide/ghost.
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { onSelect(option.value) }
                } label: {
                    Text(option.title)
                        .font(UX.Fonts.value)
                        .foregroundStyle(selected ? Color.primary.opacity(0.62) : Color.secondary)
                        .textCase(nil)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .frame(maxWidth: expands ? .infinity : nil)
                        .background {
                            if selected {
                                Capsule()
                                    .fill(UX.Palette.card)
                                    .shadow(color: Color.black.opacity(0.08), radius: 2, y: 1)
                            }
                        }
                        .contentShape(Capsule())
                        // Item 129: instant pill/text on selection change,
                        // but the bar itself may still move with its
                        // container (install sheet expand/collapse).
                        .animation(nil, value: selection)
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        // Item 128: same light gray as the search box.
        .background(Color(.tertiarySystemFill), in: Capsule())
    }
}

/// App Store root-tab header: large title with an optional trailing control
/// on the same line, instead of a separate toolbar row.
struct PageHeader<Trailing: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder var trailing: Trailing
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(title).font(.largeTitle.weight(.bold)).lineLimit(1).minimumScaleFactor(0.7)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            trailing
        }
    }
}
extension PageHeader where Trailing == EmptyView {
    init(title: LocalizedStringKey) { self.init(title: title) { EmptyView() } }
}

struct TaskStatusPill: View {
    let status: DownloadStatus
    private var color: Color {
        switch status {
        case .failed: return .red
        case .completed: return .green
        case .paused: return .secondary
        default: return UX.tint
        }
    }
    var body: some View {
        // Not a Label: inside List rows a Label gets the list's icon column,
        // which leaves a wide gap between the glyph and the text.
        HStack(spacing: 4) {
            Image(systemName: status.symbol).imageScale(.small).accessibilityHidden(true)
            Text(status.title)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .font(UX.Fonts.capsuleSemibold)
        .foregroundStyle(color)
        .accessibilityElement(children: .combine)
    }
}

/// Small outlined capsule for platform and state tags (iOS, 已下架…).
struct TagBadge: View {
    let text: LocalizedStringKey
    var tint: Color = .secondary
    var flexibleWidth = false
    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .textCase(nil)
            .foregroundStyle(tint)
            .lineLimit(1)
            .minimumScaleFactor(flexibleWidth ? 0.8 : 1.0)
            .truncationMode(.tail)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(tint.opacity(0.1), in: Capsule())
            .overlay(Capsule().stroke(tint.opacity(0.35), lineWidth: 0.5))
            .fixedSize(horizontal: !flexibleWidth, vertical: true)
    }
}

/// Compact monochrome client-platform icon for package metadata.

struct PlatformGlyph: View {
    let platform: String
    var size: CGFloat = 14

    static func symbol(for platform: String) -> String {
        switch platform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "appletvos", "tvos", "atv9", "apple tv": return "appletv"
        case "xros", "visionos", "apple vision": return "visionpro"
        case "ipad", "ipados": return "ipad"
        case "osx", "macos", "mac": return "macbook"
        case "ios", "iphoneos", "iphone": return "iphone"
        default: return "shippingbox"
        }
    }

    static func displayName(for platform: String) -> String {
        switch platform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "appletvos", "tvos", "atv9", "apple tv": return "Apple TV"
        case "xros", "visionos", "apple vision": return "visionOS"
        case "ipad", "ipados": return "iPad"
        case "osx", "macos", "mac": return "Mac"
        case "ios", "iphoneos", "iphone": return "iOS"
        default: return platform
        }
    }

    var body: some View {
        Image(systemName: Self.symbol(for: platform))
            .font(.system(size: size, weight: .medium))
            .foregroundStyle(UX.Palette.secondaryText)
            .accessibilityLabel(Self.displayName(for: platform))
    }
}

/// Pure-Swift coordinate & phase math for window-synchronized skeleton shimmer.
enum ShimmerLayoutMath {
    static let period: CFTimeInterval = 1.45
    static let sweepFraction: Double = 0.72

    /// Aligns every mounted shimmer layer to a single wall-clock phase so rows
    /// appearing at different times sweep as one continuous wave.
    static func beginTime(forWallClock wallClock: CFTimeInterval, layerTime: CFTimeInterval,
                          period: CFTimeInterval = Self.period) -> CFTimeInterval {
        guard period > 0 else { return layerTime }
        var phase = wallClock.truncatingRemainder(dividingBy: period)
        if phase < 0 { phase += period }
        return layerTime - phase
    }

    /// Maps a global horizontal gleam sweep `[ -bandWidth, containerWidth + bandWidth ]`
    /// back into `CAGradientLayer` unit space `[0, 1]` for a subview at `viewFrameInContainer`.
    static func unitSweepEndpoints(viewFrameInContainer: CGRect, containerWidth: CGFloat) -> (
        startFrom: CGPoint, endFrom: CGPoint, startTo: CGPoint, endTo: CGPoint
    ) {
        let viewWidth = max(viewFrameInContainer.width, 1)
        let effectiveContainerWidth = max(containerWidth, viewFrameInContainer.maxX, viewWidth)
        let bandWidth = max(140, effectiveContainerWidth * 0.55)
        func unitX(_ containerX: CGFloat) -> CGFloat {
            (containerX - viewFrameInContainer.minX) / viewWidth
        }
        return (
            startFrom: CGPoint(x: unitX(-bandWidth), y: 0.25),
            endFrom: CGPoint(x: unitX(0), y: 0.75),
            startTo: CGPoint(x: unitX(effectiveContainerWidth), y: 0.25),
            endTo: CGPoint(x: unitX(effectiveContainerWidth + bandWidth), y: 0.75)
        )
    }
}

private final class ShimmerTrackUIView: UIView {
    private static let animationKey = "ipadn.monochrome.shimmer"
    private let gradientLayer = CAGradientLayer()
    private var lastAnimatedWidth: CGFloat = -1
    private var lastAnimatedHeight: CGFloat = -1
    private var lastWindowMinX: CGFloat = .nan
    var isReduceMotionEnabled = false {
        didSet {
            if oldValue != isReduceMotionEnabled { syncAnimation(force: true) }
        }
    }
    var isDarkAppearance = false {
        didSet {
            if oldValue != isDarkAppearance { updatePalette() }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        gradientLayer.type = .axial
        gradientLayer.locations = [0, 0.5, 1]
        gradientLayer.opacity = 0
        layer.addSublayer(gradientLayer)
        updatePalette()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            teardown()
        } else {
            syncAnimation(force: true)
        }
    }

    func teardown() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.removeAnimation(forKey: Self.animationKey)
        gradientLayer.opacity = 0
        CATransaction.commit()
        lastAnimatedWidth = -1
        lastAnimatedHeight = -1
        lastWindowMinX = .nan
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.frame = bounds
        CATransaction.commit()
        syncAnimation(force: false)
    }

    private func updatePalette() {
        // Masked by skeleton bone shapes (~12% light / ~24% dark alpha), so this
        // translucent gleam lifts/deepens only by ~6-10% luminance without color shift.
        let dark = isDarkAppearance || traitCollection.userInterfaceStyle == .dark
        let sheen: UIColor = dark
            ? UIColor.white.withAlphaComponent(0.42)
            : UIColor.black.withAlphaComponent(0.55)
        let edge = sheen.withAlphaComponent(0)
        gradientLayer.colors = [edge.cgColor, sheen.cgColor, edge.cgColor]
    }

    private func syncAnimation(force: Bool) {
        guard let window, !isReduceMotionEnabled, !UIAccessibility.isReduceMotionEnabled,
              bounds.width.isFinite, bounds.height.isFinite,
              bounds.width > 1, bounds.height > 1,
              window.bounds.width.isFinite, window.bounds.width > 1 else {
            teardown()
            return
        }
        let frameInWindow = convert(bounds, to: window)
        guard frameInWindow.minX.isFinite, frameInWindow.width.isFinite else {
            teardown()
            return
        }
        let roundedX = frameInWindow.minX.rounded()
        if !force,
           abs(bounds.width - lastAnimatedWidth) < 0.5,
           abs(bounds.height - lastAnimatedHeight) < 0.5,
           roundedX == lastWindowMinX,
           gradientLayer.animation(forKey: Self.animationKey) != nil {
            return
        }
        lastAnimatedWidth = bounds.width
        lastAnimatedHeight = bounds.height
        lastWindowMinX = roundedX

        let endpoints = ShimmerLayoutMath.unitSweepEndpoints(
            viewFrameInContainer: frameInWindow,
            containerWidth: window.bounds.width
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.startPoint = endpoints.startTo
        gradientLayer.endPoint = endpoints.endTo
        gradientLayer.opacity = 1
        CATransaction.commit()

        let keyTimes: [NSNumber] = [0, NSNumber(value: ShimmerLayoutMath.sweepFraction), 1]
        let timingFunctions = [
            CAMediaTimingFunction(name: .easeInEaseOut),
            CAMediaTimingFunction(name: .linear),
        ]

        let startAnim = CAKeyframeAnimation(keyPath: "startPoint")
        startAnim.values = [endpoints.startFrom, endpoints.startTo, endpoints.startTo]
        startAnim.keyTimes = keyTimes
        startAnim.timingFunctions = timingFunctions

        let endAnim = CAKeyframeAnimation(keyPath: "endPoint")
        endAnim.values = [endpoints.endFrom, endpoints.endTo, endpoints.endTo]
        endAnim.keyTimes = keyTimes
        endAnim.timingFunctions = timingFunctions

        let group = CAAnimationGroup()
        group.animations = [startAnim, endAnim]
        group.duration = ShimmerLayoutMath.period
        group.repeatCount = .infinity
        group.isRemovedOnCompletion = false
        group.fillMode = .both
        let wallNow = CACurrentMediaTime()
        let layerNow = gradientLayer.convertTime(wallNow, from: nil)
        group.beginTime = ShimmerLayoutMath.beginTime(forWallClock: wallNow, layerTime: layerNow)
        if #available(iOS 15.0, *) {
            group.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        }
        gradientLayer.removeAnimation(forKey: Self.animationKey)
        gradientLayer.add(group, forKey: Self.animationKey)
    }
}

private struct MonochromeShimmerOverlay: UIViewRepresentable {
    let reduceMotion: Bool
    let isDark: Bool
    func makeUIView(context: Context) -> ShimmerTrackUIView {
        let view = ShimmerTrackUIView()
        view.isReduceMotionEnabled = reduceMotion
        view.isDarkAppearance = isDark
        return view
    }
    func updateUIView(_ view: ShimmerTrackUIView, context: Context) {
        view.isReduceMotionEnabled = reduceMotion
        view.isDarkAppearance = isDark
    }
    static func dismantleUIView(_ view: ShimmerTrackUIView, coordinator: ()) {
        view.teardown()
    }
}

private struct MonochromeShimmerModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    func body(content: Content) -> some View {
        if reduceMotion {
            content
        } else {
            content.overlay {
                MonochromeShimmerOverlay(reduceMotion: reduceMotion, isDark: colorScheme == .dark)
                    .allowsHitTesting(false)
                    .mask { content }
            }
        }
    }
}

extension View {
    /// Sweeps a synchronized, 120Hz GPU-driven monochrome gleam across placeholder shapes.
    func monochromeShimmer() -> some View {
        modifier(MonochromeShimmerModifier())
    }
}

/// One cell of the App Store product page's horizontal info strip.
struct InfoStripItem: View {
    let caption: LocalizedStringKey
    /// Store data (version, size, category): already in its final language.
    let value: String
    var detail: String? = nil
    var symbol: String? = nil
    var valueColor: Color = .secondary
    var body: some View {
        VStack(spacing: 4) {
            Text(caption).font(.caption2.weight(.semibold)).foregroundStyle(UX.Palette.secondaryText).lineLimit(1)
            Group {
                if let symbol {
                    Image(systemName: symbol).font(.title3.weight(.semibold))
                } else {
                    Text(value).font(.title3.weight(.bold).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.6)
                }
            }
            .foregroundStyle(valueColor)
            .frame(height: 26)
            Text(detail ?? (symbol == nil ? " " : value)).font(UX.Fonts.capsule).foregroundStyle(UX.Palette.secondaryText)
                .lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
    }
}

/// Six separate digit boxes like Apple's two-factor screen. Backed by a UIKit
/// one-time-code `UITextField` so iPadOS Stage Manager / system 2FA alerts never
/// leave SwiftUI's `@FocusState` stuck while the software keyboard stays hidden.
struct VerificationCodeField: View {
    @Binding var code: String
    var length = 6
    var disabled = false
    var onComplete: (String) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var focused = false
    @State private var focusRequest = 0
    @State private var forceKeyboardReload = false
    @State private var userInitiatedFocus = false
    @State private var lastActiveRecovery: TimeInterval = 0

    var body: some View {
        ZStack {
            VerificationCodeInputField(
                code: $code,
                isFocused: $focused,
                length: length,
                disabled: disabled,
                focusRequest: focusRequest,
                forceKeyboardReload: forceKeyboardReload,
                userInitiatedFocus: userInitiatedFocus,
                onComplete: onComplete
            )
            .frame(maxWidth: .infinity, minHeight: 56, maxHeight: 56)
            .opacity(0.02)
            .accessibilityIdentifier("apple.verification.code")

            HStack(spacing: 10) {
                ForEach(0..<length, id: \.self) { index in
                    let characters = Array(code)
                    let current = index == characters.count && focused && !disabled
                    Text(index < characters.count ? String(characters[index]) : "")
                        .font(.title.monospacedDigit().weight(.semibold))
                        .foregroundStyle(disabled ? .secondary : .primary)
                        .frame(width: 44, height: 56)
                        .background(UX.Palette.card,
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(current ? UX.tint : Color(.separator), lineWidth: current ? 2 : 0.5))
                }
            }
            .environment(\.layoutDirection, .leftToRight)
            .contentShape(Rectangle())
            .onTapGesture { requestFocus(forceReload: true, userInitiated: true) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("验证码，已输入 \(code.count) 位")
        }
        .onAppear { requestFocus(forceReload: false, userInitiated: false) }
        .compatibleOnChange(of: disabled) { value in
            if !value { requestFocus(forceReload: false, userInitiated: false) }
        }
        .compatibleOnChange(of: scenePhase) { phase in
            // After dismissing Apple's system 2FA popup on iPadOS, the app scene
            // transitions back to `.active`; re-assert first responder cleanly.
            if phase == .active { requestActiveRecoveryFocus() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            requestActiveRecoveryFocus()
        }
    }

    private func requestActiveRecoveryFocus() {
        let now = Date().timeIntervalSinceReferenceDate
        guard now - lastActiveRecovery > 0.4 else { return }
        lastActiveRecovery = now
        requestFocus(forceReload: true, userInitiated: false)
    }

    private func requestFocus(forceReload: Bool, userInitiated: Bool) {
        guard !disabled else { return }
        forceKeyboardReload = forceReload
        userInitiatedFocus = userInitiated
        focusRequest &+= 1
    }
}

private struct VerificationCodeInputField: UIViewRepresentable {
    @Binding var code: String
    @Binding var isFocused: Bool
    let length: Int
    let disabled: Bool
    let focusRequest: Int
    let forceKeyboardReload: Bool
    let userInitiatedFocus: Bool
    let onComplete: (String) -> Void

    final class HiddenCursorTextField: UITextField {
        override func caretRect(for position: UITextPosition) -> CGRect { .zero }
        override func selectionRects(for range: UITextRange) -> [UITextSelectionRect] { [] }

        var onWindowReady: (() -> Void)?
        private(set) var keyboardVisible = false

        func invalidateKeyboardVisibility() {
            keyboardVisible = false
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(keyWindowChanged(_:)), name: UIWindow.didBecomeKeyNotification, object: nil)
            center.addObserver(self, selector: #selector(keyWindowChanged(_:)), name: UIWindow.didResignKeyNotification, object: nil)
            center.addObserver(self, selector: #selector(keyboardHidden(_:)), name: UIResponder.keyboardWillHideNotification, object: nil)
            center.addObserver(self, selector: #selector(keyboardHidden(_:)), name: UIResponder.keyboardDidHideNotification, object: nil)
            center.addObserver(self, selector: #selector(keyboardMoved(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            keyboardVisible = false
            if window?.isKeyWindow == true && traitCollection.userInterfaceIdiom == .pad { onWindowReady?() }
        }

        @objc private func keyWindowChanged(_ note: Notification) {
            guard let window, note.object as? UIWindow === window else { return }
            if note.name == UIWindow.didResignKeyNotification { keyboardVisible = false }
            else if traitCollection.userInterfaceIdiom == .pad { onWindowReady?() }
        }
        @objc private func keyboardHidden(_ note: Notification) { keyboardVisible = false }
        @objc private func keyboardMoved(_ note: Notification) {
            guard isFirstResponder, let window, window.isKeyWindow,
                  let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            // Keyboard notifications are process-wide, including other iPad windows.
            let local = window.convert(frame, from: window.screen.coordinateSpace)
            keyboardVisible = window.bounds.intersection(local).height > window.safeAreaInsets.bottom
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: VerificationCodeInputField
        var lastFocusRequest = -1
        var lastCompletedCode: String?
        private var pendingRetry: DispatchWorkItem?

        init(_ parent: VerificationCodeInputField) {
            self.parent = parent
        }

        deinit {
            pendingRetry?.cancel()
        }

        @objc func editingChanged(_ textField: UITextField) {
            applyText(textField.text ?? "", to: textField)
        }

        func textFieldDidBeginEditing(_ textField: UITextField) {
            if !parent.isFocused {
                DispatchQueue.main.async { [weak self] in
                    self?.parent.isFocused = true
                }
            }
        }

        func textFieldDidEndEditing(_ textField: UITextField) {
            if parent.isFocused {
                DispatchQueue.main.async { [weak self] in
                    self?.parent.isFocused = false
                }
            }
        }

        func textField(
            _ textField: UITextField,
            shouldChangeCharactersIn range: NSRange,
            replacementString string: String
        ) -> Bool {
            guard !parent.disabled else { return false }
            let current = textField.text ?? ""
            guard let swiftRange = Range(range, in: current) else { return false }
            let proposed = current.replacingCharacters(in: swiftRange, with: string)
            applyText(proposed, to: textField)
            return false
        }

        private func applyText(_ raw: String, to textField: UITextField) {
            let digits = String(raw.filter { $0.isASCII && $0.isNumber }.prefix(parent.length))
            if textField.text != digits {
                textField.text = digits
            }
            if digits.count < parent.length {
                lastCompletedCode = nil
            }
            if parent.code != digits {
                parent.code = digits
            }
            if digits.count == parent.length, lastCompletedCode != digits {
                lastCompletedCode = digits
                parent.onComplete(digits)
            }
        }

        func cancelPendingFocus() {
            pendingRetry?.cancel()
            pendingRetry = nil
        }

        func focusIfNeeded(_ textField: HiddenCursorTextField, forceReload: Bool, userInitiated: Bool) {
            guard !parent.disabled else {
                cancelPendingFocus()
                if textField.isFirstResponder { textField.resignFirstResponder() }
                return
            }
            cancelPendingFocus()
            // On iPadOS, Apple's SpringBoard 2FA popup can dismiss the software keyboard
            // without firing UIResponder.keyboardWillHideNotification in our process,
            // leaving `keyboardVisible` stale. Clear it on iPad foreground recovery or
            // explicit iPad tap so the keyboard can always be brought back (while avoiding
            // unnecessary bounce on iPhone when the keyboard is already visible).
            if textField.traitCollection.userInterfaceIdiom == .pad && (userInitiated || forceReload) {
                textField.invalidateKeyboardVisibility()
            }

            scheduleFocus(textField, forceReload: forceReload, userInitiated: userInitiated, attempt: 0)
        }

        private func scheduleFocus(_ field: HiddenCursorTextField, forceReload: Bool, userInitiated: Bool, attempt: Int) {
            let work = DispatchWorkItem { [weak self, weak field] in
                guard let self, let field, field.isEnabled, !self.parent.disabled else { return }
                if let window = field.window, window.isKeyWindow,
                   window.windowScene?.activationState == .foregroundActive {
                    if field.isFirstResponder {
                        guard forceReload, !field.keyboardVisible else { return }
                        // On explicit tap (attempt 0) or after UIKit's grace window (attempt > 0),
                        // cycle first responder so iPadOS restores the software keyboard.
                        if userInitiated || attempt > 0 {
                            field.resignFirstResponder()
                            field.invalidateKeyboardVisibility()
                            let reassert = DispatchWorkItem { [weak self, weak field] in
                                guard let self, let field, field.isEnabled, !self.parent.disabled else { return }
                                _ = field.becomeFirstResponder()
                                field.reloadInputViews()
                            }
                            self.pendingRetry = reassert
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: reassert)
                            return
                        }
                    } else if field.becomeFirstResponder() {
                        field.reloadInputViews()
                        if field.traitCollection.userInterfaceIdiom == .pad && forceReload && !userInitiated {
                            self.scheduleFocus(field, forceReload: true, userInitiated: false, attempt: 1)
                        }
                        return
                    }
                }
                if attempt < 3 {
                    self.scheduleFocus(field, forceReload: forceReload, userInitiated: userInitiated, attempt: attempt + 1)
                }
            }
            pendingRetry = work
            DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 0 : 0.24), execute: work)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> HiddenCursorTextField {
        let field = HiddenCursorTextField(frame: .zero)
        field.onWindowReady = { [weak coordinator = context.coordinator, weak field] in
            guard let field else { return }
            coordinator?.focusIfNeeded(field, forceReload: true, userInitiated: false)
        }
        field.keyboardType = .numberPad
        field.textContentType = .oneTimeCode
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.textColor = .clear
        field.tintColor = .clear
        field.backgroundColor = .clear
        field.borderStyle = .none
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.editingChanged(_:)), for: .editingChanged)
        return field
    }

    func updateUIView(_ uiView: HiddenCursorTextField, context: Context) {
        context.coordinator.parent = self
        uiView.isEnabled = !disabled
        if uiView.text != code {
            uiView.text = code
        }
        if code.count < length {
            context.coordinator.lastCompletedCode = nil
        }
        if disabled {
            context.coordinator.cancelPendingFocus()
            if uiView.isFirstResponder { uiView.resignFirstResponder() }
            return
        }
        if context.coordinator.lastFocusRequest != focusRequest {
            context.coordinator.lastFocusRequest = focusRequest
            context.coordinator.focusIfNeeded(uiView, forceReload: forceKeyboardReload, userInitiated: userInitiatedFocus)
        }
    }
}

/// Row labels in the example's manner: 16pt title, deep-gray thin icon.
struct RowLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            configuration.icon
                .font(.system(size: 16, weight: .light))
                .foregroundStyle(UX.Palette.rowIcon)
                .frame(width: 24, alignment: .center)
            configuration.title
        }
    }
}

struct ToolPageStyle: ViewModifier {
    func body(content: Content) -> some View {
        content.listStyle(.insetGrouped).scrollContentBackground(.hidden)
            .labelStyle(RowLabelStyle())
            .background(UX.Palette.pageBackground).scrollDismissesKeyboard(.immediately)
            .compatibleListSectionSpacing(20)
            .compatibleVerticalContentMargin(.bottom, 20)
    }
}
extension View { func toolPage() -> some View { modifier(ToolPageStyle()) } }

/// One separated card row, matching the downloads/decrypt reveal
/// cards (item 111): same surface, radius, horizontal padding and
/// B-tier vertical padding, without the swipe actions. Search,
/// chart and purchased rows use it instead of one grouped card.
private struct StandaloneCardModifier: ViewModifier {
    var contentVerticalPadding: CGFloat = 6
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 20).padding(.vertical, contentVerticalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(UX.Palette.card,
                        in: RoundedRectangle(cornerRadius: UX.Radius.listCard, style: .continuous))
            .padding(.vertical, 2)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }
}

extension View {
    func standaloneCard(contentVerticalPadding: CGFloat = 6) -> some View {
        modifier(StandaloneCardModifier(contentVerticalPadding: contentVerticalPadding))
    }
    /// Item 130: section headers on the card pages align with the
    /// cards below: left text at the card's left edge, right
    /// capsule/control at the card's right edge. Inset-grouped
    /// headers sit 20pt inside the card edges, so outset by 20.
    func cardAlignedHeader() -> some View {
        padding(.horizontal, -20)
    }
}

/// One line of text that, when it does not fit, scrolls once in place to
/// reveal the rest and returns, instead of being cut off with an ellipsis.
struct MarqueeText: View {
    let text: String
    var font: Font = .subheadline
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var textWidth: CGFloat = 0
    @State private var boxWidth: CGFloat = 0
    @State private var offset: CGFloat = 0
    private var overflow: CGFloat { max(0, textWidth - boxWidth) }
    var body: some View {
        // The hidden copy sets the line height and takes the available width.
        Text(text).font(font).lineLimit(1).hidden()
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) {
                Text(text).font(font).lineLimit(1).fixedSize()
                    .offset(x: offset)
                    .compatibleOnGeometryChange(for: CGFloat.self) { $0.size.width } action: { nextWidth in
                        if abs(textWidth - nextWidth) > 0.5 { textWidth = nextWidth }
                    }
            }
            .compatibleOnGeometryChange(for: CGFloat.self) { $0.size.width } action: { nextWidth in
                if abs(boxWidth - nextWidth) > 0.5 { boxWidth = nextWidth }
            }
            .clipped()
            .mask {
                HStack(spacing: 0) {
                    Rectangle()
                    if overflow > 0 {
                        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 14)
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(text)
            .accessibilityAddTraits(.isStaticText)
            .task(id: overflow) {
                offset = 0
                guard overflow > 1, !reduceMotion else { return }
                do {
                    try await Task.sleep(for: .milliseconds(900))
                    withAnimation(.easeInOut(duration: max(0.8, Double(overflow) / 35))) { offset = -overflow - 14 }
                    try await Task.sleep(for: .milliseconds(Int(max(0.8, Double(overflow) / 35) * 1000) + 1200))
                    withAnimation(.easeInOut(duration: 0.45)) { offset = 0 }
                } catch { offset = 0 }
            }
    }
}

extension AnyTransition {
    /// Replaces a status label or button without the old and new content
    /// being visible at the same time: the old one fades out quickly, then
    /// the new one fades and scales in.
    static var statusSwap: AnyTransition {
        .asymmetric(
            insertion: .opacity.combined(with: .offset(y: 4))
                .animation(.easeOut(duration: 0.18).delay(0.06)),
            removal: .opacity.combined(with: .offset(y: -3))
                .animation(.easeIn(duration: 0.10)))
    }

    static func statusSwap(reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : statusSwap
    }
}

extension Animation {
    static var compatibleSnappy: Animation {
        if #available(iOS 17, *) { return .snappy }
        return compatibleSnappy(duration: 0.5)
    }
    static func compatibleSnappy(duration: Double) -> Animation {
        if #available(iOS 17, *) { return .snappy(duration: duration) }
        return .spring(response: duration, dampingFraction: 0.85)
    }
}

extension View {
    @ViewBuilder func compatibleSymbolReplacement() -> some View {
        if #available(iOS 17, *) { contentTransition(.symbolEffect(.replace)) }
        else { contentTransition(.opacity) }
    }
    @ViewBuilder func compatibleSelectionFeedback<T: Equatable>(trigger: T) -> some View {
        if #available(iOS 17, *) { sensoryFeedback(.selection, trigger: trigger) }
        else { onChange(of: trigger) { _ in UX.feedback() } }
    }
    @ViewBuilder func compatibleListSectionSpacing(_ spacing: CGFloat) -> some View {
        if #available(iOS 17, *) { listSectionSpacing(spacing) }
        else { self }
    }
    @ViewBuilder func compatibleVerticalContentMargin(_ edge: Edge.Set, _ length: CGFloat) -> some View {
        if #available(iOS 17, *) { contentMargins(edge, length, for: .scrollContent) }
        else if edge == .bottom {
            safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: length).allowsHitTesting(false) }
        } else { self }
    }
    @ViewBuilder func compatibleScrollTargetLayout() -> some View {
        if #available(iOS 17, *) { scrollTargetLayout() }
        else { self }
    }
    @ViewBuilder func compatibleViewAlignedScrolling() -> some View {
        if #available(iOS 17, *) { scrollTargetBehavior(.viewAligned) }
        else { self }
    }
}

/// The reveal animation needs independently animated top and bottom radii.
/// Uses UIKit continuous-corner paths directly instead of `UnevenRoundedRectangle`
/// so builds compiled with newer iOS SDKs never emit strong `UnevenRoundedRectangle`
/// fixups that break early iOS 16 launches.
struct CompatibleCardShape: Shape {
    var top: CGFloat
    var bottom: CGFloat
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(top, bottom) }
        set { top = newValue.first; bottom = newValue.second }
    }
    func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }
        let limit = max(0, min(rect.width, rect.height) / 2)
        let t = min(max(0, top), limit), b = min(max(0, bottom), limit)
        if abs(t - b) < 0.01 {
            return Path(UIBezierPath(roundedRect: rect, cornerRadius: t).cgPath)
        }
        if b < 0.01 {
            return Path(UIBezierPath(
                roundedRect: rect,
                byRoundingCorners: [.topLeft, .topRight],
                cornerRadii: CGSize(width: t, height: t)
            ).cgPath)
        }
        if t < 0.01 {
            return Path(UIBezierPath(
                roundedRect: rect,
                byRoundingCorners: [.bottomLeft, .bottomRight],
                cornerRadii: CGSize(width: b, height: b)
            ).cgPath)
        }
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + t, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - t, y: rect.minY))
        path.addArc(center: CGPoint(x: rect.maxX - t, y: rect.minY + t), radius: t,
                    startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - b))
        path.addArc(center: CGPoint(x: rect.maxX - b, y: rect.maxY - b), radius: b,
                    startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
        path.addLine(to: CGPoint(x: rect.minX + b, y: rect.maxY))
        path.addArc(center: CGPoint(x: rect.minX + b, y: rect.maxY - b), radius: b,
                    startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + t))
        path.addArc(center: CGPoint(x: rect.minX + t, y: rect.minY + t), radius: t,
                    startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        path.closeSubpath()
        return path
    }
}

private struct GeometryObserver<Value: Equatable>: View {
    let value: Value
    let action: (Value) -> Void
    var body: some View {
        Color.clear
            .onAppear { action(value) }
            .compatibleOnChange(of: value) { next in action(next) }
    }
}

extension ToolbarItemPlacement {
    static var compatibleTopBarTrailing: Self {
        if #available(iOS 17, *) { return .topBarTrailing }
        return .navigationBarTrailing
    }
    static var compatibleTopBarLeading: Self {
        if #available(iOS 17, *) { return .topBarLeading }
        return .navigationBarLeading
    }
}

extension View {
    /// Observes a derived geometry value using `GeometryReader` + `onChange`, avoiding
    /// SwiftUI's backported `_GeometryActionModifier` strong link symbols on iOS 16
    /// and nonisolated layout-pass callbacks on Swift 6 / iOS 27.2 beta.
    func compatibleOnGeometryChange<T: Equatable>(
        for type: T.Type,
        of transform: @escaping (GeometryProxy) -> T,
        action: @escaping (T) -> Void
    ) -> some View {
        background(
            GeometryReader { proxy in
                GeometryObserver(value: transform(proxy), action: action)
            }
            .allowsHitTesting(false)
        )
    }

    @ViewBuilder func compatibleOnChange<Value: Equatable>(of value: Value, perform action: @escaping (Value) -> Void) -> some View {
        if #available(iOS 17, *) { onChange(of: value) { _, newValue in action(newValue) } }
        else { onChange(of: value, perform: action) }
    }

    @ViewBuilder func compatibleNavigationDestination<Item: Hashable, Destination: View>(
        item: Binding<Item?>, @ViewBuilder destination: @escaping (Item) -> Destination
    ) -> some View {
        if #available(iOS 17, *) {
            navigationDestination(item: item, destination: destination)
        } else {
            navigationDestination(isPresented: Binding(
                get: { item.wrappedValue != nil },
                set: { if !$0 { item.wrappedValue = nil } }
            )) {
                if let value = item.wrappedValue { destination(value) }
            }
        }
    }

    @ViewBuilder func compatibleInteractionShape<S: Shape>(_ shape: S) -> some View {
        if #available(iOS 17, *) { contentShape([.interaction, .accessibility], shape) }
        else { contentShape(.interaction, shape) }
    }

    @ViewBuilder func compatibleScrollBounce() -> some View {
        if #available(iOS 16.4, *) { scrollBounceBehavior(.basedOnSize) }
        else { self }
    }

    /// Digits roll down as a countdown ticks, like Telegram's undo timer.
    @ViewBuilder func compatibleCountdownTransition() -> some View {
        if #available(iOS 17, *) { contentTransition(.numericText(countsDown: true)) }
        else { contentTransition(.numericText()) }
    }

    @ViewBuilder func compatibleNumericTransition() -> some View {
        contentTransition(.numericText())
    }

    @ViewBuilder func compatibleBounce(trigger: some Equatable) -> some View {
        if #available(iOS 17, *) { symbolEffect(.bounce, value: trigger) }
        else { self }
    }

    @ViewBuilder func compatibleHorizontalScrollMargins(_ margin: CGFloat) -> some View {
        if #available(iOS 17, *) { contentMargins(.horizontal, margin, for: .scrollContent) }
        else { self }
    }

    @ViewBuilder func legacyHorizontalPadding(_ margin: CGFloat) -> some View {
        if #available(iOS 17, *) { self }
        else { padding(.horizontal, margin) }
    }
}

/// Places views left to right and wraps to a new line when one doesn't fit,
/// like tags (recent searches).
struct ChipFlow: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let rows = arrange(subviews, width: width)
        let height = rows.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(subviews, width: bounds.width) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row { var indices: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(ProposedViewSize(width: width, height: nil))
            let needed = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            if needed > width, !current.indices.isEmpty {
                rows.append(current); current = Row()
            }
            current.width = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            current.height = max(current.height, size.height)
            current.indices.append(index)
        }
        if !current.indices.isEmpty { rows.append(current) }
        return rows
    }
}

/// App Store-style product header layout: places a square icon on the leading edge,
/// pins the title/subtitle block to the icon's top edge, and pins the primary action row
/// flush with the icon's bottom edge (0pt delta for 1–2 line titles), while letting large
/// Dynamic Type text grow vertically without clipping or overlapping.
struct DetailHeaderLayout: Layout {
    var spacing: CGFloat = 16
    var minVerticalGap: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let icon = subviews.first else { return .zero }
        let iconSize = icon.sizeThatFits(.unspecified)
        let availableWidth = proposal.width ?? (iconSize.width + spacing + 200)
        let rightWidth = max(0, availableWidth - iconSize.width - spacing)
        let rightProposal = ProposedViewSize(width: rightWidth, height: nil)
        let topSize = subviews.count > 1 ? subviews[1].sizeThatFits(rightProposal) : .zero
        let bottomSize = subviews.count > 2 ? subviews[2].sizeThatFits(rightProposal) : .zero
        let rightMinHeight = bottomSize.height > 0
            ? topSize.height + minVerticalGap + bottomSize.height
            : topSize.height
        let height = max(iconSize.height, rightMinHeight)
        return CGSize(
            width: proposal.width ?? (iconSize.width + spacing + max(topSize.width, bottomSize.width)),
            height: height
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let icon = subviews.first else { return }
        let iconSize = icon.sizeThatFits(.unspecified)
        icon.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(iconSize)
        )
        let rightX = bounds.minX + iconSize.width + spacing
        let rightWidth = max(0, bounds.width - iconSize.width - spacing)
        let rightProposal = ProposedViewSize(width: rightWidth, height: nil)
        if subviews.count > 1 {
            let topSize = subviews[1].sizeThatFits(rightProposal)
            subviews[1].place(
                at: CGPoint(x: rightX, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: rightWidth, height: topSize.height)
            )
        }
        if subviews.count > 2 {
            let bottomSize = subviews[2].sizeThatFits(rightProposal)
            subviews[2].place(
                at: CGPoint(x: rightX, y: bounds.maxY),
                anchor: .bottomLeading,
                proposal: ProposedViewSize(width: rightWidth, height: bottomSize.height)
            )
        }
    }
}

/// A capsule chip whose long-press menu lifts only the chip, keeping its round
/// ends. SwiftUI's own context menu inside a List lifts the whole row as a
/// square-cornered rectangle, so the menu comes from UIKit here.
struct MenuChip: UIViewRepresentable {
    let title: String
    let symbol: String
    let identifier: String
    let deleteTitle: String
    let onTap: () -> Void
    let onDelete: () -> Void

    struct Label: View {
        let title: String
        let symbol: String
        var pressed = false
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        var body: some View {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(UX.Fonts.noteMedium).foregroundStyle(UX.Palette.secondaryText)
                Text(verbatim: title).font(UX.Fonts.value).foregroundStyle(UX.Palette.primaryText).lineLimit(1)
            }
            .padding(.horizontal, 14).frame(minHeight: 38)
            .background(UX.Palette.card, in: Capsule())
            .opacity(pressed ? 0.72 : 1)
            .scaleEffect(pressed && !reduceMotion ? 0.94 : 1)
            .animation(reduceMotion ? nil : .compatibleSnappy(duration: 0.14), value: pressed)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> TactileContainerView {
        let host = UIHostingController(rootView: Label(title: title, symbol: symbol))
        host.view.backgroundColor = .clear
        host.view.isUserInteractionEnabled = false
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        context.coordinator.host = host
        let view = TactileContainerView()
        view.backgroundColor = .clear
        view.onPressChange = { [weak coordinator = context.coordinator] down in
            coordinator?.setPressed(down)
        }
        host.view.frame = view.bounds
        view.addSubview(host.view)
        view.addInteraction(UIContextMenuInteraction(delegate: context.coordinator))
        view.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped)))
        view.isAccessibilityElement = true
        view.accessibilityTraits = .button
        update(view, context: context)
        return view
    }

    func updateUIView(_ view: TactileContainerView, context: Context) {
        context.coordinator.chip = self
        context.coordinator.host?.rootView = Label(title: title, symbol: symbol, pressed: context.coordinator.pressed)
        update(view, context: context)
    }

    private func update(_ view: UIView, context: Context) {
        view.accessibilityLabel = title
        view.accessibilityIdentifier = identifier
        let coordinator = context.coordinator
        view.accessibilityCustomActions = [UIAccessibilityCustomAction(name: deleteTitle) { _ in
            coordinator.chip.onDelete(); return true
        }]
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: TactileContainerView, context: Context) -> CGSize? {
        context.coordinator.host?.sizeThatFits(in: CGSize(width: proposal.width ?? .greatestFiniteMagnitude,
                                                          height: .greatestFiniteMagnitude))
    }

    final class Coordinator: NSObject, UIContextMenuInteractionDelegate {
        var chip: MenuChip
        var host: UIHostingController<Label>?
        var pressed = false
        init(_ chip: MenuChip) { self.chip = chip }

        func setPressed(_ down: Bool) {
            guard pressed != down else { return }
            pressed = down
            host?.rootView = Label(title: chip.title, symbol: chip.symbol, pressed: down)
        }

        @objc func tapped() {
            setPressed(false)
            UX.tapSoft()
            chip.onTap()
        }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                    configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
            UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                guard let self else { return nil }
                return UIMenu(children: [
                    UIAction(title: self.chip.deleteTitle, image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                        self?.chip.onDelete()
                    },
                ])
            }
        }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                    previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
            UIView.performWithoutAnimation { setPressed(false) }
            return preview(interaction)
        }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                    previewForDismissingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
            preview(interaction)
        }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                    willDisplayMenuFor configuration: UIContextMenuConfiguration,
                                    animator: (any UIContextMenuInteractionAnimating)?) {
            setPressed(false)
        }

        private func preview(_ interaction: UIContextMenuInteraction) -> UITargetedPreview? {
            guard let view = interaction.view, let window = view.window else { return nil }
            let parameters = UIPreviewParameters()
            parameters.backgroundColor = .clear
            parameters.visiblePath = UIBezierPath(roundedRect: view.bounds, cornerRadius: view.bounds.height / 2)
            // No drop shadow around the lifted chip.
            parameters.shadowPath = UIBezierPath()
            // Lift it in the window: the list cell clips the enlarged chip at its edge.
            let center = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: window)
            return UITargetedPreview(view: view, parameters: parameters, target: UIPreviewTarget(container: window, center: center))
        }
    }
}

/// Transient copy confirmation icon that smoothly transitions to a green checkmark
/// for ~1.4 seconds after a copy action, with iOS 17+ symbol-replace isolation and
/// an iOS 16 scale/opacity fallback.
struct CopyFeedbackIcon: View {
    let copied: Bool
    var symbol: String = "doc.on.doc"
    var font: Font = .caption
    var idleColor: Color = .secondary
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if #available(iOS 17.0, *) {
                CopyFeedbackSymbolView(copied: copied, symbol: symbol, font: font, idleColor: idleColor)
            } else {
                ZStack {
                    if copied {
                        Image(systemName: "checkmark")
                            .font(font.weight(.semibold))
                            .foregroundStyle(UX.Semantic.positiveText)
                            .transition(reduceMotion ? .opacity : .scale(scale: 0.72).combined(with: .opacity))
                    } else {
                        Image(systemName: symbol)
                            .font(font)
                            .foregroundStyle(idleColor)
                            .transition(reduceMotion ? .opacity : .scale(scale: 0.72).combined(with: .opacity))
                    }
                }
            }
        }
        .animation(UX.Motion.interactive(reduceMotion), value: copied)
        .accessibilityHidden(true)
    }
}

@available(iOS 17.0, *)
private struct CopyFeedbackSymbolView: View {
    let copied: Bool
    let symbol: String
    let font: Font
    let idleColor: Color

    var body: some View {
        Image(systemName: copied ? "checkmark" : symbol)
            .font(copied ? font.weight(.semibold) : font)
            .foregroundStyle(copied ? UX.Semantic.positiveText : idleColor)
            .contentTransition(.symbolEffect(.replace))
    }
}

/// Tactile micro-bounce for high-frequency toggle symbols (favorite star, update bell,
/// filter active icon, sort/edit toggle). Weak-links iOS 17+ `.symbolEffect(.bounce, value:)`
/// behind `@available` and falls back to a crisp scale pulse on iOS 16.
extension View {
    @ViewBuilder
    func compatibleSymbolBounce<Value: Equatable>(value: Value) -> some View {
        if #available(iOS 17.0, *) {
            modifier(SymbolBounce17Modifier(value: value))
        } else {
            modifier(SymbolBounce16Modifier(value: value))
        }
    }
}

@available(iOS 17.0, *)
private struct SymbolBounce17Modifier<Value: Equatable>: ViewModifier {
    let value: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if reduceMotion {
            content
        } else {
            content.symbolEffect(.bounce, value: value)
        }
    }
}

private struct SymbolBounce16Modifier<Value: Equatable>: ViewModifier {
    let value: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    func body(content: Content) -> some View {
        content
            .scaleEffect(pulsing && !reduceMotion ? 1.15 : 1)
            .animation(UX.Motion.interactive(reduceMotion), value: pulsing)
            .compatibleOnChange(of: value) { _ in
                guard !reduceMotion else { return }
                pulsing = true
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 140_000_000)
                    pulsing = false
                }
            }
    }
}

extension View {
    @ViewBuilder func compatibleFormSheetSizing() -> some View {
        if #available(iOS 18.0, *) {
            presentationSizing(.form)
        } else {
            self
        }
    }
}
