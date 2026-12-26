import ObjectiveC
import SwiftUI
import UIKit

public enum ReaderColorTheme: String, CaseIterable, Codable, Identifiable, Sendable {
    case system = "system"
    case light = "light"
    case dark = "dark"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    public var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? "system"
        switch raw {
        case "light", "paper", "sepia": self = .light
        case "dark", "inkDark": self = .dark
        default: self = .system
        }
    }
}

/// Unified typography tokens across Library, Reader, Vocab, and Settings.
public enum AppFont {
    public static let pageTitle = Font.system(size: 24, weight: .bold)
    public static let sectionHeader = Font.system(size: 13, weight: .medium)
    public static let rowTitle = Font.system(size: 16, weight: .regular)
    public static let rowValue = Font.system(size: 15, weight: .regular)
    public static let cardTitle = Font.system(size: 16.5, weight: .semibold)
    public static let cardSubtitle = Font.system(size: 14, weight: .regular)
    public static let meta = Font.system(size: 12, weight: .regular).monospacedDigit()
    public static let badge = Font.system(size: 11, weight: .semibold)
}

/// Unified monochrome Apple HIG design system:
/// pure white / pure black canvas, soft neutral grouped cards (20pt continuous radius),
/// crisp 24pt monochrome icon rails, true Liquid Glass floating capsules on iOS 26+.
public enum AppTheme {
    // Unified Radii
    public static let cardRadius: CGFloat = 20
    public static let controlRadius: CGFloat = 12
    public static let popoverRadius: CGFloat = 18

    // Primary Monochrome Surfaces
    public static let lightCanvas = Color.white
    public static let lightGroupedSurface = Color(red: 245.0 / 255.0, green: 245.0 / 255.0, blue: 247.0 / 255.0)
    public static let lightSurface = Color.white
    public static let darkCanvas = Color.black
    public static let darkGroupedSurface = Color(red: 21.0 / 255.0, green: 21.0 / 255.0, blue: 23.0 / 255.0)
    public static let darkElevated = Color(red: 30.0 / 255.0, green: 30.0 / 255.0, blue: 33.0 / 255.0)

    /// Restrained warm highlight strictly for tapped word / starred bookmark.
    public static let warmHighlight = Color(red: 226.0 / 255.0, green: 120.0 / 255.0, blue: 42.0 / 255.0)

    public static func isDark(theme: ReaderColorTheme, scheme: ColorScheme) -> Bool {
        theme == .dark || (theme == .system && scheme == .dark)
    }

    public static func canvasBackground(theme: ReaderColorTheme, scheme: ColorScheme) -> Color {
        isDark(theme: theme, scheme: scheme) ? darkCanvas : lightCanvas
    }

    public static func readerPageBackground(theme: ReaderColorTheme, scheme: ColorScheme) -> Color {
        isDark(theme: theme, scheme: scheme) ? darkCanvas : lightCanvas
    }

    /// Unified grouped card surface (Settings groups, Library cards, Vocab cards, detail cards).
    public static func cardBackground(theme: ReaderColorTheme, scheme: ColorScheme) -> Color {
        isDark(theme: theme, scheme: scheme) ? darkGroupedSurface : lightGroupedSurface
    }

    public static func popoverBackground(theme: ReaderColorTheme, scheme: ColorScheme) -> Color {
        isDark(theme: theme, scheme: scheme) ? darkElevated : lightSurface
    }

    public static func hairlineColor(theme: ReaderColorTheme, scheme: ColorScheme) -> Color {
        isDark(theme: theme, scheme: scheme) ? Color.white.opacity(0.09) : Color.black.opacity(0.06)
    }

    public static func cardBorderColor(theme: ReaderColorTheme, scheme: ColorScheme) -> Color {
        isDark(theme: theme, scheme: scheme) ? Color.white.opacity(0.06) : Color.black.opacity(0.03)
    }

    public static func pillSelectedBackground(theme: ReaderColorTheme, scheme: ColorScheme) -> Color {
        isDark(theme: theme, scheme: scheme) ? Color.white : Color(red: 17.0 / 255.0, green: 17.0 / 255.0, blue: 19.0 / 255.0)
    }

    public static func pillSelectedForeground(theme: ReaderColorTheme, scheme: ColorScheme) -> Color {
        isDark(theme: theme, scheme: scheme) ? Color.black : Color.white
    }

    public static func pillUnselectedBackground(theme: ReaderColorTheme, scheme: ColorScheme) -> Color {
        isDark(theme: theme, scheme: scheme) ? Color.white.opacity(0.09) : Color.black.opacity(0.055)
    }

    /// Consistent Apple HIG native Toggle track tint across both Light and Dark modes.
    public static func toggleTint(theme: ReaderColorTheme, scheme: ColorScheme) -> Color {
        Color(UIColor.systemGreen)
    }

    public static func readerPrimaryUIColor(theme: ReaderColorTheme, scheme: ColorScheme) -> UIColor {
        if isDark(theme: theme, scheme: scheme) {
            return UIColor(red: 0.94, green: 0.94, blue: 0.96, alpha: 1.0)
        }
        return UIColor(red: 0.09, green: 0.09, blue: 0.11, alpha: 1.0)
    }

    public static func platformLabel(_ platform: String) -> String {
        switch platform.lowercased() {
        case "douyin": return "抖音"
        case "youtube": return "YouTube"
        case "bilibili": return "B站"
        case "tiktok": return "TikTok"
        case "podcast": return "播客"
        case "web": return "网页"
        case "book": return "书籍"
        case "photo": return "拍照"
        case "manual": return "手动"
        default: return platform.uppercased()
        }
    }

    public static func platformIcon(_ platform: String) -> String {
        switch platform.lowercased() {
        case "douyin", "tiktok": return "play.square"
        case "youtube": return "play.rectangle"
        case "bilibili": return "tv"
        case "podcast": return "waveform"
        case "book": return "book.closed"
        case "photo": return "camera.viewfinder"
        case "web": return "globe"
        default: return "doc.text"
        }
    }

    /// Returns a clean display author string, hiding empty or legacy `"Unknown"` placeholders.
    public static func displayAuthor(_ author: String) -> String? {
        let trimmed = author.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.lowercased() == "unknown" {
            return nil
        }
        return trimmed
    }

    @MainActor
    public static var isPad: Bool {
        UIDevice.current.userInterfaceIdiom == .pad
    }

    @MainActor
    public static func hideKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    /// Tears down any active UIKit modal sheet / `fullScreenCover` chain and pops pushed `UINavigationController` stacks
    /// so external Widget / Shortcut deep links (`anyread://...`) can present their target sheet cleanly.
    @MainActor
    public static func tearDownAllModalsAndPopToRoot() async {
        hideKeyboard()
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap(\.windows)
        guard let rootVC = windows.first(where: \.isKeyWindow)?.rootViewController ?? windows.first?.rootViewController else {
            return
        }

        // Wait briefly if SwiftUI already started an interactive/programmatic dismissal transition
        // so UIKit never drops a duplicate `dismiss(animated:completion:)` completion handler.
        for _ in 0..<8 {
            let dismissing = rootVC.presentedViewController?.isBeingDismissed == true
            if !dismissing && rootVC.transitionCoordinator == nil {
                break
            }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }

        if let presented = rootVC.presentedViewController, !presented.isBeingDismissed {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                final class ResumeOnceBox: @unchecked Sendable {
                    private let lock = NSLock()
                    private var resumed = false
                    private let continuation: CheckedContinuation<Void, Never>

                    init(_ continuation: CheckedContinuation<Void, Never>) {
                        self.continuation = continuation
                    }

                    func resumeIfNeeded() {
                        lock.lock()
                        let shouldResume = !resumed
                        resumed = true
                        lock.unlock()
                        if shouldResume {
                            continuation.resume()
                        }
                    }
                }

                let box = ResumeOnceBox(cont)
                rootVC.dismiss(animated: false) {
                    box.resumeIfNeeded()
                }
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    box.resumeIfNeeded()
                }
            }
        }

        popAllNavigationControllersToRoot(from: rootVC)

        for _ in 0..<8 {
            if rootVC.presentedViewController == nil && rootVC.transitionCoordinator == nil {
                break
            }
            try? await Task.sleep(nanoseconds: 35_000_000)
        }
    }

    @MainActor
    private static func popAllNavigationControllersToRoot(from vc: UIViewController) {
        if let nav = vc as? UINavigationController, nav.viewControllers.count > 1 {
            nav.popToRootViewController(animated: false)
        }
        for child in vc.children {
            popAllNavigationControllersToRoot(from: child)
        }
    }
}

/// Restrained Apple HIG tactile feedback for high-frequency reading & review interactions.
@MainActor
public enum AppHaptics {
    public static func selection() {
        let g = UISelectionFeedbackGenerator()
        g.selectionChanged()
    }

    public static func impactLight() {
        let g = UIImpactFeedbackGenerator(style: .light)
        g.impactOccurred()
    }

    public static func impactSoft() {
        let g = UIImpactFeedbackGenerator(style: .soft)
        g.impactOccurred()
    }

    public static func success() {
        let g = UINotificationFeedbackGenerator()
        g.notificationOccurred(.success)
    }
}

/// Consistent Reduce-Motion-aware animation helper across the entire app.
public enum AppMotion {
    public static func animate(_ animation: Animation, reduceMotion: Bool, _ body: () -> Void) {
        if reduceMotion {
            body()
        } else {
            withAnimation(animation, body)
        }
    }
}

// MARK: - True Floating Liquid Glass Surface (consistent on iOS 26 real device, simulator, and iOS 15–18)

public struct DockGlassSurface<S: InsettableShape>: View {
    public let shape: S
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme

    public init(shape: S) {
        self.shape = shape
    }

    @ViewBuilder
    private var fallbackMaterialSurface: some View {
        shape.fill(.ultraThinMaterial)
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        stops: [
                            .init(color: .white.opacity(colorScheme == .dark ? 0.30 : 0.72), location: 0.0),
                            .init(color: .white.opacity(colorScheme == .dark ? 0.10 : 0.24), location: 0.35),
                            .init(color: .clear, location: 0.72),
                            .init(color: .black.opacity(colorScheme == .dark ? 0.22 : 0.05), location: 1.0),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.5
                )
            )
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.32 : 0.09), radius: 14, x: 0, y: 5)
    }

    @ViewBuilder
    private var surfaceBody: some View {
        if reduceTransparency {
            shape.fill(Color(UIColor.secondarySystemBackground))
                .overlay(shape.strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5))
        } else {
            #if compiler(>=6.2) && canImport(FoundationModels)
            if #available(iOS 26.0, *) {
                Color.clear
                    .glassEffect(.regular, in: shape)
                    .overlay(
                        shape.strokeBorder(
                            colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.08),
                            lineWidth: 0.5
                        )
                    )
            } else {
                fallbackMaterialSurface
            }
            #else
            fallbackMaterialSurface
            #endif
        }
    }

    public var body: some View {
        surfaceBody
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

public struct FloatingTabBar: View {
    @Binding public var selectedTab: Int
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var store = ReadLibraryStore.shared

    private let items: [(tag: Int, title: String, icon: String, activeIcon: String)] = [
        (0, "文库", "books.vertical", "books.vertical.fill"),
        (1, "生词本", "star", "star.fill"),
        (2, "设置", "slider.horizontal.3", "slider.horizontal.3"),
    ]

    public init(selectedTab: Binding<Int>) {
        self._selectedTab = selectedTab
    }

    private var isDark: Bool {
        AppTheme.isDark(theme: store.preferences.colorTheme, scheme: colorScheme)
    }

    public var body: some View {
        HStack(spacing: 4) {
            ForEach(items, id: \.tag) { item in
                let isSelected = selectedTab == item.tag
                Button {
                    if selectedTab != item.tag {
                        AppHaptics.selection()
                    }
                    AppMotion.animate(.spring(response: 0.26, dampingFraction: 0.84), reduceMotion: reduceMotion) {
                        selectedTab = item.tag
                    }
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: isSelected ? item.activeIcon : item.icon)
                            .font(.system(size: 18, weight: isSelected ? .semibold : .regular))
                        Text(item.title)
                            .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium))
                    }
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .background {
                        if isSelected {
                            Capsule(style: .continuous)
                                .fill(isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.07))
                        }
                    }
                    .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.title)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier("tab.\(item.tag == 0 ? "library" : (item.tag == 1 ? "vocab" : "settings"))")
            }
        }
        .padding(4)
        .frame(maxWidth: 300)
        .frame(height: 58)
        .background {
            DockGlassSurface(shape: Capsule(style: .continuous))
        }
        .clipShape(Capsule(style: .continuous))
        .shadow(color: .black.opacity(isDark ? 0.34 : 0.10), radius: 18, x: 0, y: 6)
        .padding(.bottom, 8)
    }
}

/// Unified monochrome top header for root screens (left bold title + right floating glass capsule).
public struct UnifiedRootHeader<Trailing: View>: View {
    public let title: String
    @ViewBuilder public let trailing: () -> Trailing

    public init(title: String, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.title = title
        self.trailing = trailing
    }

    public var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(title)
                .font(AppFont.pageTitle)
                .tracking(-0.3)
                .foregroundStyle(.primary)

            Spacer()

            trailing()
        }
        .frame(maxWidth: 700, alignment: .leading)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, AppTheme.isPad ? 24 : 16)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }
}

/// Clean monochrome rounded grouped section card (`20pt` continuous radius, zero harsh dividers).
public struct UnifiedGroupSection<Content: View>: View {
    public let title: String?
    @ViewBuilder public let content: () -> Content
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var store = ReadLibraryStore.shared

    public init(_ title: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title, !title.isEmpty {
                Text(title)
                    .font(AppFont.sectionHeader)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 6)
            }

            VStack(spacing: 0) {
                content()
            }
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                    .fill(AppTheme.cardBackground(theme: store.preferences.colorTheme, scheme: colorScheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                    .strokeBorder(AppTheme.cardBorderColor(theme: store.preferences.colorTheme, scheme: colorScheme), lineWidth: 0.5)
            )
        }
    }
}

/// Subtle 0.5pt inset hairline divider aligned with Settings row text (leading 53pt to skip 24pt icon rail).
public struct UnifiedRowDivider: View {
    public var leadingInset: CGFloat
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var store = ReadLibraryStore.shared

    public init(leadingInset: CGFloat = 53) {
        self.leadingInset = leadingInset
    }

    public var body: some View {
        Rectangle()
            .fill(AppTheme.hairlineColor(theme: store.preferences.colorTheme, scheme: colorScheme))
            .frame(height: 0.5)
            .padding(.leading, leadingInset)
            .padding(.trailing, 16)
    }
}

/// Standard T3-style Settings row label with fixed 24pt monochrome SF Symbol rail.
public struct UnifiedRowLabel: View {
    public let icon: String
    public let title: String
    public let value: String?
    public let showChevron: Bool
    public let isDestructive: Bool

    public init(
        icon: String,
        title: String,
        value: String? = nil,
        showChevron: Bool = true,
        isDestructive: Bool = false
    ) {
        self.icon = icon
        self.title = title
        self.value = value
        self.showChevron = showChevron
        self.isDestructive = isDestructive
    }

    public var body: some View {
        HStack(spacing: 13) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(isDestructive ? Color.red : Color.primary)
                .frame(width: 24, alignment: .center)

            Text(title)
                .font(AppFont.rowTitle)
                .foregroundStyle(isDestructive ? Color.red : Color.primary)

            Spacer(minLength: 8)

            if let value, !value.isEmpty {
                Text(value)
                    .font(AppFont.rowValue)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if showChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color(UIColor.tertiaryLabel))
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 50)
        .contentShape(Rectangle())
    }
}

/// Standard 50pt Apple HIG Toggle row aligned to Level-1 Settings' exact 24pt icon rail.
public struct UnifiedToggleRow: View {
    public let icon: String
    public let title: String
    @Binding public var isOn: Bool
    public let accessibilityId: String?
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var store = ReadLibraryStore.shared

    public init(icon: String, title: String, isOn: Binding<Bool>, accessibilityId: String? = nil) {
        self.icon = icon
        self.title = title
        self._isOn = isOn
        self.accessibilityId = accessibilityId
    }

    public var body: some View {
        HStack(spacing: 13) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(.primary)
                .frame(width: 24, alignment: .center)

            Toggle(title, isOn: $isOn)
                .font(AppFont.rowTitle)
                .tint(AppTheme.toggleTint(theme: store.preferences.colorTheme, scheme: colorScheme))
                .modifier(OptionalAccessibilityIdModifier(id: accessibilityId))
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 50)
    }
}

/// Clean Apple Settings-style inline labeled input row (zero clunky nested boxes inside cards).
public struct UnifiedLabeledFieldRow: View {
    public let label: String
    public let placeholder: String
    @Binding public var text: String
    public let isSecure: Bool
    public let isURL: Bool
    public let isCode: Bool
    public let autocapitalization: UITextAutocapitalizationType
    public let disableAutocorrection: Bool
    public let submitLabel: SubmitLabel
    public let accessibilityId: String?
    public let onSubmitAction: (() -> Void)?

    public init(
        label: String,
        placeholder: String,
        text: Binding<String>,
        isSecure: Bool = false,
        isURL: Bool = false,
        isCode: Bool = false,
        autocapitalization: UITextAutocapitalizationType = .none,
        disableAutocorrection: Bool = true,
        submitLabel: SubmitLabel = .done,
        accessibilityId: String? = nil,
        onSubmit: (() -> Void)? = nil
    ) {
        self.label = label
        self.placeholder = placeholder
        self._text = text
        self.isSecure = isSecure
        self.isURL = isURL
        self.isCode = isCode
        self.autocapitalization = autocapitalization
        self.disableAutocorrection = disableAutocorrection
        self.submitLabel = submitLabel
        self.accessibilityId = accessibilityId
        self.onSubmitAction = onSubmit
    }

    public var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(label)
                .font(AppFont.rowTitle)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.86)
                .frame(minWidth: 74, idealWidth: 78, maxWidth: 96, alignment: .leading)

            Group {
                if isSecure {
                    SecureField(placeholder, text: $text)
                } else {
                    TextField(placeholder, text: $text)
                }
            }
            .font(isCode ? .system(size: 14, design: .monospaced) : AppFont.rowValue)
            .foregroundStyle(.primary)
            .keyboardType(isURL ? .URL : .default)
            .autocapitalization(isURL ? .none : autocapitalization)
            .disableAutocorrection(isURL ? true : disableAutocorrection)
            .submitLabel(submitLabel)
            .onSubmit {
                if let onSubmitAction {
                    onSubmitAction()
                } else {
                    AppTheme.hideKeyboard()
                }
            }
            .modifier(OptionalAccessibilityIdModifier(id: accessibilityId))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 50)
    }
}

/// Standard 50pt interactive action row with 24pt icon rail, optional loading spinner or trailing checkmark.
public struct UnifiedActionRow: View {
    public let icon: String
    public let title: String
    public let value: String?
    public let isLoading: Bool
    public let isSelected: Bool
    public let isDestructive: Bool

    public init(
        icon: String,
        title: String,
        value: String? = nil,
        isLoading: Bool = false,
        isSelected: Bool = false,
        isDestructive: Bool = false
    ) {
        self.icon = icon
        self.title = title
        self.value = value
        self.isLoading = isLoading
        self.isSelected = isSelected
        self.isDestructive = isDestructive
    }

    public var body: some View {
        HStack(spacing: 13) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(isDestructive ? Color.red : Color.primary)
                .frame(width: 24, alignment: .center)

            Text(title)
                .font(AppFont.rowTitle)
                .foregroundStyle(isDestructive ? Color.red : Color.primary)

            Spacer(minLength: 8)

            if isLoading {
                ProgressView().scaleEffect(0.8)
            } else if let value, !value.isEmpty {
                Text(value)
                    .font(AppFont.rowValue)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if isSelected {
                Image(systemName: "checkmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 50)
        .contentShape(Rectangle())
    }
}

private struct OptionalAccessibilityIdModifier: ViewModifier {
    let id: String?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let id, !id.isEmpty {
            content.accessibilityIdentifier(id)
        } else {
            content
        }
    }
}

/// Real UIKit hit-test absorber placed behind floating glass bars over UIKit ScrollViews/UITextViews
/// so taps in capsule gaps or rims are intercepted at UIView.hitTest and NEVER bleed through to prose underneath.
public struct TouchShieldView: UIViewRepresentable {
    public init() {}

    public func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        view.isOpaque = false
        view.isUserInteractionEnabled = true
        return view
    }

    public func updateUIView(_ uiView: UIView, context: Context) {}
}

public struct CompatibleNavigationContainer<Content: View>: View {
    @ViewBuilder let content: () -> Content

    public init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
    }

    public var body: some View {
        if #available(iOS 16.0, *) {
            NavigationStack {
                content()
            }
        } else {
            NavigationView {
                content()
            }
            .navigationViewStyle(.stack)
        }
    }
}

public struct GlassSurfaceModifier<S: InsettableShape>: ViewModifier {
    let shape: S

    public func body(content: Content) -> some View {
        content
            .background {
                DockGlassSurface(shape: shape)
            }
            .clipShape(shape)
    }
}

public extension View {
    func adaptiveGlass<S: InsettableShape>(in shape: S) -> some View {
        modifier(GlassSurfaceModifier(shape: shape))
    }

    @ViewBuilder
    func compatibleHiddenNavBar() -> some View {
        if #available(iOS 16.0, *) {
            toolbar(.hidden, for: .navigationBar)
        } else {
            navigationBarHidden(true)
        }
    }

    @ViewBuilder
    func compatibleScrollDismissesKeyboard() -> some View {
        if #available(iOS 16.0, *) {
            scrollDismissesKeyboard(.interactively)
        } else {
            self
        }
    }

    @ViewBuilder
    func compatibleHiddenScrollBackground() -> some View {
        if #available(iOS 16.0, *) {
            scrollContentBackground(.hidden)
        } else {
            self
        }
    }

    @ViewBuilder
    func compatibleInlineNavigationTitle(_ title: String) -> some View {
        self
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .background {
                NavigationBackButtonMinimalizer()
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
            }
    }
}

public struct NavigationBackButtonMinimalizer: UIViewControllerRepresentable {
    public init() {}

    public func makeUIViewController(context: Context) -> MinimalBackButtonHostController {
        MinimalBackButtonHostController()
    }

    public func updateUIViewController(_ uiViewController: MinimalBackButtonHostController, context: Context) {
        uiViewController.applyMinimalBackButtons()
    }

    public final class MinimalBackButtonHostController: UIViewController {
        public override func loadView() {
            let v = UIView(frame: .zero)
            v.isUserInteractionEnabled = false
            v.backgroundColor = .clear
            self.view = v
        }

        public override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            applyMinimalBackButtons()
        }

        func applyMinimalBackButtons() {
            if let nav = self.navigationController {
                for vc in nav.viewControllers {
                    vc.navigationItem.backButtonDisplayMode = .minimal
                    vc.navigationItem.backButtonTitle = ""
                }
                nav.topViewController?.navigationItem.backButtonDisplayMode = .minimal
                nav.topViewController?.navigationItem.backButtonTitle = ""
                SafeInteractivePopGestureGuard.installIfNeeded(on: nav)
            }
        }
    }
}

@MainActor
private final class SafeInteractivePopGestureGuard: NSObject, UIGestureRecognizerDelegate {
    private static let associatedKey = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)
    private weak var navigationController: UINavigationController?

    private init(navigationController: UINavigationController) {
        self.navigationController = navigationController
        super.init()
    }

    static func installIfNeeded(on nav: UINavigationController) {
        let guardDelegate: SafeInteractivePopGestureGuard
        if let existing = objc_getAssociatedObject(nav, Self.associatedKey) as? SafeInteractivePopGestureGuard {
            guardDelegate = existing
        } else {
            let created = SafeInteractivePopGestureGuard(navigationController: nav)
            objc_setAssociatedObject(nav, Self.associatedKey, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            guardDelegate = created
        }
        nav.interactivePopGestureRecognizer?.isEnabled = true
        nav.interactivePopGestureRecognizer?.delegate = guardDelegate
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let nav = navigationController else { return false }
        return nav.viewControllers.count > 1 && nav.transitionCoordinator == nil
    }
}
