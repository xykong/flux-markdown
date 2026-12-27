import SwiftUI
import AppKit

// MARK: - Helpers

private struct NoFocusRingContainer<Content: View>: NSViewRepresentable {
    let content: Content

    func makeNSView(context: Context) -> NSHostingView<Content> {
        let host = NSHostingView(rootView: content)
        host.focusRingType = .none
        return host
    }

    func updateNSView(_ nsView: NSHostingView<Content>, context: Context) {
        nsView.rootView = content
    }
}

private extension View {
    func noFocusRing() -> some View {
        NoFocusRingContainer(content: self)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Keeps the Settings window from restoring to a size that clips the sidebar.
private struct SettingsWindowSizer: NSViewRepresentable {
    let minSize: NSSize

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.contentMinSize = minSize
            let current = window.contentLayoutRect.size
            guard current.width < minSize.width || current.height < minSize.height else { return }
            window.setContentSize(NSSize(width: max(current.width, minSize.width),
                                         height: max(current.height, minSize.height)))
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

// MARK: - Models

enum SettingsTab: String, CaseIterable, Identifiable {
    case general
    case appearance
    case rendering
    case editor

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return NSLocalizedString("General", comment: "General settings tab")
        case .appearance: return NSLocalizedString("Appearance", comment: "Appearance settings tab")
        case .rendering: return NSLocalizedString("Rendering", comment: "Rendering settings tab")
        case .editor: return NSLocalizedString("Editor", comment: "Editor settings tab")
        }
    }

    var icon: String {
        switch self {
        case .general: return "gearshape"
        case .appearance: return "paintbrush.fill"
        case .rendering: return "cpu"
        case .editor: return "textformat"
        }
    }
}

/// Shared accessibility descriptor applied by every selectable Settings row so runtime views
/// and headless XCTests verify each row's exact label, identifier, and `.isSelected` state (H17-45).
struct SelectableRowAccessibilityState: Equatable {
    let identifier: String
    let label: String
    let isSelected: Bool
}

private extension View {
    func selectableRowAccessibility(_ state: SelectableRowAccessibilityState) -> some View {
        self
            .accessibilityIdentifier(state.identifier)
            .accessibilityLabel(Text(state.label))
            .accessibilityAddTraits(state.isSelected ? .isSelected : [])
    }
}

// MARK: - Main View

struct SettingsView: View {
    static let preferredWidth: CGFloat = 700
    static let preferredHeight: CGFloat = 500

    @ObservedObject private var preference: AppearancePreference
    @State private var selectedTab: SettingsTab?

    init(preference: AppearancePreference = .shared, initialTab: SettingsTab? = .general) {
        self.preference = preference
        self._selectedTab = State(initialValue: initialTab)
    }

    var body: some View {
        HStack(spacing: 0) {
            // Sidebar
            List {
                ForEach(SettingsTab.allCases) { tab in
                    SidebarRow(
                        id: tab.rawValue,
                        title: tab.title,
                        icon: tab.icon,
                        isSelected: selectedTab == tab,
                        action: { selectedTab = tab }
                    )
                }
            }
            .listStyle(SidebarListStyle())
            .frame(width: 200)

            Divider()

            // Content
            Group {
                if let tab = selectedTab {
                    ScrollView {
                        VStack(spacing: 20) {
                            if let incident = preference.lastSaveFailureIncident {
                                PreferenceSaveFailureBanner(
                                    incident: incident,
                                    onRetry: { preference.retrySaveSharedPreferencesAsync() },
                                    onReport: { ErrorFeedback.report(IncidentDraft(incident)) },
                                    onReview: { ErrorFeedback.report(IncidentDraft(incident), review: true) }
                                )
                            }
                            switch tab {
                            case .general:
                                GeneralSettingsView()
                            case .appearance:
                                AppearanceSettingsView(preference: preference)
                            case .rendering:
                                RenderingSettingsView(preference: preference)
                            case .editor:
                                EditorSettingsView(preference: preference)
                            }
                        }
                        .padding(24)
                    }
                } else {
                    Color.clear
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: Self.preferredWidth, minHeight: Self.preferredHeight)
        .background(SettingsWindowSizer(minSize: NSSize(width: Self.preferredWidth, height: Self.preferredHeight)))
        .onAppear { preference.observePreferenceChangesNonBlocking { _ in } }
        .interfaceLayoutDirection(for: preference.cachedUILanguage)
    }

    static func sidebarRowAccessibility(tab: SettingsTab, selectedTab: SettingsTab?) -> SelectableRowAccessibilityState {
        SelectableRowAccessibilityState(
            identifier: "settings-sidebar-\(tab.rawValue)",
            label: tab.title,
            isSelected: selectedTab == tab
        )
    }

    private func SidebarRow(id: String, title: String, icon: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        let a11y = SelectableRowAccessibilityState(identifier: "settings-sidebar-\(id)", label: title, isSelected: isSelected)
        return Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 18)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 13))
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .selectableRowAccessibility(a11y)
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? Color.accentColor.opacity(0.15) : Color.clear)
        )
        .foregroundColor(isSelected ? .accentColor : .primary)
    }
}

struct GeneralSettingsView: View {
    @AppStorage(LaunchDocumentRestoration.preferenceKey)
    private var reopensDocuments = LaunchDocumentRestoration.defaultEnabled
    @AppStorage(TabMRUSwitching.preferenceKey)
    private var switchTabsInRecentlyUsedOrder = TabMRUSwitching.defaultEnabled

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Toggle(NSLocalizedString("Reopen previous documents on launch", comment: "Document restoration toggle"),
                       isOn: $reopensDocuments)
                Text(NSLocalizedString("Turn this off to start without reopening documents, including after an update. Recent files and reading positions are kept.",
                                         comment: "Document restoration setting description"))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Toggle(NSLocalizedString("Switch tabs in recently used order with Control-Tab", comment: "Tab MRU switching toggle"),
                       isOn: $switchTabsInRecentlyUsedOrder)
                Text(NSLocalizedString("Hold Control and press Tab or Shift-Tab to move through tabs by recency. Show Previous/Next Tab continues to follow tab bar order.",
                                         comment: "Tab MRU switching setting description"))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .onChange(of: switchTabsInRecentlyUsedOrder) { _ in
                NotificationCenter.default.post(name: TabMRUSwitching.preferenceChangedNotification, object: nil)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Appearance Tab

struct AppearanceSettingsView: View {
    @ObservedObject var preference: AppearancePreference

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsSectionHeader(
                title: NSLocalizedString("Theme", comment: "Theme section title"),
                description: NSLocalizedString("Choose your preferred interface style", comment: "Theme section description")
            )

            HStack(spacing: 0) {
                ThemeOptionButton(mode: .light, icon: "sun.max",
                                  label: NSLocalizedString("Light", comment: "Light appearance mode"),
                                  current: preference.currentMode) {
                    preference.currentMode = .light
                }
                Divider()
                ThemeOptionButton(mode: .dark, icon: "moon.fill",
                                  label: NSLocalizedString("Dark", comment: "Dark appearance mode"),
                                  current: preference.currentMode) {
                    preference.currentMode = .dark
                }
                Divider()
                ThemeOptionButton(mode: .system, icon: "circle.lefthalf.filled",
                                  label: NSLocalizedString("System", comment: "System appearance mode"),
                                  current: preference.currentMode) {
                    preference.currentMode = .system
                }
            }
            .background(Color(NSColor.controlBackgroundColor))
            .cornerRadius(8)
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color(NSColor.separatorColor), lineWidth: 1)
            )
            .noFocusRing()

            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(NSLocalizedString("Contents Position", comment: "Contents position setting"))
                        .font(.headline)
                    Text(NSLocalizedString("Keep contents and its button on the same side", comment: "Contents position hint"))
                        .font(.caption).foregroundColor(.secondary)
                }
                Spacer()
                Picker(NSLocalizedString("Contents Position", comment: "Contents position setting"),
                       selection: Binding(get: { preference.cachedContentsSide }, set: { preference.contentsSide = $0 })) {
                    ForEach(ContentsSidebarSide.allCases) { side in
                        Text(side.displayName).tag(side)
                    }
                }
                .labelsHidden()
                .pickerStyle(SegmentedPickerStyle())
                .frame(width: 180)
            }
            .padding(12)
            .background(Color(NSColor.controlBackgroundColor))
            .cornerRadius(8)

            SettingsSectionHeader(
                title: NSLocalizedString("Language", comment: "Language section title"),
                description: NSLocalizedString("Interface language for the entire app", comment: "Language section description")
            )

            VStack(spacing: 0) {
                LanguageOptionRow(label: NSLocalizedString("System Default", comment: "Follow OS language"),
                                  value: "system", current: preference.cachedUILanguage) {
                    preference.uiLanguage = "system"
                }
                Divider().padding(.leading, 12)
                LanguageOptionRow(label: "English", value: "en", current: preference.cachedUILanguage) {
                    preference.uiLanguage = "en"
                }
                Divider().padding(.leading, 12)
                LanguageOptionRow(label: "Deutsch", value: "de", current: preference.cachedUILanguage) {
                    preference.uiLanguage = "de"
                }
                Divider().padding(.leading, 12)
                LanguageOptionRow(label: "Français", value: "fr", current: preference.cachedUILanguage) {
                    preference.uiLanguage = "fr"
                }
                Divider().padding(.leading, 12)
                LanguageOptionRow(label: "Español", value: "es", current: preference.cachedUILanguage) {
                    preference.uiLanguage = "es"
                }
                Divider().padding(.leading, 12)
                LanguageOptionRow(label: "中文", value: "zh", current: preference.cachedUILanguage) {
                    preference.uiLanguage = "zh"
                }
                Divider().padding(.leading, 12)
                LanguageOptionRow(label: "العربية", value: "ar", current: preference.cachedUILanguage) {
                    preference.uiLanguage = "ar"
                }
            }
            .background(Color(NSColor.controlBackgroundColor))
            .cornerRadius(8)
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color(NSColor.separatorColor), lineWidth: 1)
            )

            if Self.needsRestartForLanguage(currentPreference: preference.cachedUILanguage, launchPreference: LocalizationManager.launchPreference) {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .foregroundColor(.accentColor)
                    Text(NSLocalizedString("Some menus update only after restarting the app.", comment: "Restart hint"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Button(NSLocalizedString("Restart Now", comment: "Restart now button")) {
                        relaunchApp()
                    }
                    .buttonStyle(.bordered)
                    .disabled(relaunchCoordinator.isRelaunching)
                }
                .padding(.top, 6)
            }

            Divider()
            UsageTelemetrySetting()
            StarReminderSetting()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ObservedObject private var relaunchCoordinator = AppRelaunchCoordinator.shared

    private func relaunchApp() {
        relaunchCoordinator.requestRelaunch()
    }

    static func isLanguageSelected(rowValue: String, currentPreference: String) -> Bool {
        AppearancePreference.canonicalPickerLanguage(currentPreference) == AppearancePreference.canonicalPickerLanguage(rowValue)
    }

    static func needsRestartForLanguage(currentPreference: String, launchPreference: String) -> Bool {
        AppearancePreference.canonicalPickerLanguage(currentPreference) != AppearancePreference.canonicalPickerLanguage(launchPreference)
    }

    static func languageRowAccessibility(label: String, value: String, current: String) -> SelectableRowAccessibilityState {
        SelectableRowAccessibilityState(
            identifier: "settings-language-\(value)",
            label: label,
            isSelected: isLanguageSelected(rowValue: value, currentPreference: current)
        )
    }

    static func themeRowAccessibility(mode: AppearanceMode, label: String, current: AppearanceMode) -> SelectableRowAccessibilityState {
        SelectableRowAccessibilityState(
            identifier: "settings-theme-\(mode.rawValue)",
            label: label,
            isSelected: current == mode
        )
    }

    private func LanguageOptionRow(label: String, value: String, current: String, action: @escaping () -> Void) -> some View {
        let a11y = Self.languageRowAccessibility(label: label, value: value, current: current)
        let isSelected = a11y.isSelected
        return Button(action: action) {
            HStack(spacing: 10) {
                Text(label)
                    .font(.system(size: 13))
                    .foregroundColor(.primary)
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .foregroundColor(.accentColor)
                        .font(.system(size: 11, weight: .semibold))
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .selectableRowAccessibility(a11y)
    }

    private func ThemeOptionButton(mode: AppearanceMode, icon: String, label: String, current: AppearanceMode, action: @escaping () -> Void) -> some View {
        let a11y = Self.themeRowAccessibility(mode: mode, label: label, current: current)
        let isSelected = a11y.isSelected
        return Button(action: action) {
            ZStack(alignment: .bottom) {
                if isSelected {
                    Color.accentColor.opacity(0.12)
                } else {
                    Color(NSColor.controlBackgroundColor)
                }
                VStack(spacing: 6) {
                    Image(systemName: icon)
                        .font(.system(size: 18))
                    Text(label)
                        .font(.system(size: 12))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .foregroundColor(isSelected ? .accentColor : .secondary)

                Rectangle()
                    .fill(isSelected ? Color.accentColor : Color.clear)
                    .frame(height: 2)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .selectableRowAccessibility(a11y)
        .noFocusRing()
    }
}

// MARK: - Rendering Tab

struct RenderingSettingsView: View {
    @ObservedObject var preference: AppearancePreference

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsSectionHeader(
                title: NSLocalizedString("Features", comment: "Features section title"),
                description: NSLocalizedString("Enable or disable rendering capabilities", comment: "Features section description")
            )

            VStack(spacing: 0) {
                FeatureToggleRow(
                    title: NSLocalizedString("Mermaid Diagrams", comment: "Mermaid toggle title"),
                    subtitle: NSLocalizedString("Flowcharts, sequence diagrams, and more", comment: "Mermaid toggle subtitle"),
                    icon: "point.topleft.down.curvedto.point.bottomright.up",
                    isOn: Binding(get: { preference.cachedEnableMermaid }, set: { preference.enableMermaid = $0 })
                )
                Divider().padding(.leading, 52)
                FeatureToggleRow(
                    title: NSLocalizedString("Mathematical Formulas", comment: "Mathematical rendering toggle title"),
                    subtitle: NSLocalizedString("Mathematical expressions and equations", comment: "Mathematical rendering toggle subtitle"),
                    icon: "function",
                    isOn: Binding(get: { preference.cachedEnableKatex }, set: { preference.enableKatex = $0 })
                )
                Divider().padding(.leading, 52)
                FeatureToggleRow(
                    title: NSLocalizedString("Emoji Support", comment: "Emoji toggle title"),
                    subtitle: NSLocalizedString("GitHub flavored emoji codes like :smile:", comment: "Emoji toggle subtitle"),
                    icon: "face.smiling",
                    isOn: Binding(get: { preference.cachedEnableEmoji }, set: { preference.enableEmoji = $0 })
                )
                Divider().padding(.leading, 52)
                FeatureToggleRow(
                    title: NSLocalizedString("Typst Math", comment: "Typst toggle title"),
                    subtitle: NSLocalizedString("Typst math expressions in ```typst code blocks", comment: "Typst toggle subtitle"),
                    icon: "x.squareroot",
                    isOn: Binding(get: { preference.cachedEnableTypst }, set: { preference.enableTypst = $0 })
                )
                Divider().padding(.leading, 52)
                FeatureToggleRow(
                    title: NSLocalizedString("Collapse Blockquotes by Default", comment: "Blockquote collapse toggle title"),
                    subtitle: NSLocalizedString("Collapse blockquote sections when opening a document", comment: "Blockquote collapse toggle subtitle"),
                    icon: "text.quote",
                    isOn: Binding(get: { preference.cachedCollapseBlockquotesByDefault }, set: { preference.collapseBlockquotesByDefault = $0 })
                )
                Divider().padding(.leading, 52)
                FeatureToggleRow(
                    title: NSLocalizedString("Show Line Numbers", comment: "Line numbers toggle title"),
                    subtitle: NSLocalizedString("Display source line numbers in rendered preview and source view", comment: "Line numbers toggle subtitle"),
                    icon: "list.number",
                    isOn: Binding(get: { preference.cachedShowLineNumbers }, set: { preference.showLineNumbers = $0 })
                )
                Divider().padding(.leading, 52)
                FeatureToggleRow(
                    title: NSLocalizedString("Show Copy Buttons", comment: "Block copy setting"),
                    subtitle: NSLocalizedString("Copy code and quotes. Reload open Quick Look previews to apply.", comment: "Block copy setting description"),
                    icon: "doc.on.doc",
                    isOn: Binding(get: { preference.cachedShowCopyButtons }, set: { preference.showCopyButtons = $0 })
                )
                Divider().padding(.leading, 52)
                HStack(spacing: 12) {
                    Image(systemName: "doc.on.clipboard")
                        .font(.system(size: 16))
                        .foregroundColor(.accentColor)
                        .frame(width: 28)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(NSLocalizedString("Default Copy Format (⌘C)", comment: "Default copy format setting title"))
                            .font(.system(size: 13))
                        Text(NSLocalizedString("Choose what Command-C copies in rendered preview", comment: "Default copy format setting subtitle"))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    Spacer()

                    Picker(
                        NSLocalizedString("Default Copy Format (⌘C)", comment: "Default copy format setting title"),
                        selection: Binding(get: { preference.cachedDefaultCopyFormat }, set: { preference.defaultCopyFormat = $0 })
                    ) {
                        ForEach(DefaultCopyFormat.allCases) { format in
                            Text(format.displayName).tag(format)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 160)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .background(Color(NSColor.controlBackgroundColor))
            .cornerRadius(8)
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color(NSColor.separatorColor), lineWidth: 1)
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func FeatureToggleRow(title: String, subtitle: String, icon: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 16))
                .foregroundColor(.accentColor)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13))
                Text(subtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer()

            Toggle("", isOn: isOn)
                .accessibilityLabel(Text(title))
                .accessibilityHint(Text(subtitle))
                .toggleStyle(SwitchToggleStyle(tint: .accentColor))
                .labelsHidden()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

// MARK: - Editor Tab

struct EditorSettingsView: View {
    @ObservedObject var preference: AppearancePreference

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            // Font Size
            VStack(alignment: .leading, spacing: 12) {
                SettingsSectionHeader(
                    title: NSLocalizedString("Typography", comment: "Typography section title"),
                    description: NSLocalizedString("Adjust the reading experience", comment: "Typography section description")
                )

                VStack(spacing: 0) {
                    HStack {
                        Text(NSLocalizedString("Font Size", comment: "Font size label"))
                            .font(.system(size: 13))
                        Spacer()
                        Text("\(Int(preference.cachedBaseFontSize))px")
                            .font(.system(size: 13, weight: .medium, design: .monospaced))
                            .foregroundColor(.accentColor)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)

                    Divider()

                    HStack(spacing: 8) {
                        Text("A").font(.system(size: 11)).foregroundColor(.secondary).accessibilityHidden(true)
                        Slider(
                            value: Binding(
                                get: { preference.cachedBaseFontSize },
                                set: { preference.baseFontSize = $0 }
                            ),
                            in: 12...24,
                            step: 1
                        )
                        .accentColor(.accentColor)
                        .accessibilityLabel(Text(NSLocalizedString("Font Size", comment: "Font size label")))
                        .accessibilityValue(Text("\(Int(preference.cachedBaseFontSize))px"))
                        Text("A").font(.system(size: 20)).foregroundColor(.secondary).accessibilityHidden(true)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(8)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color(NSColor.separatorColor), lineWidth: 1)
                )
            }
 
            // Finder Pane Font Size
            VStack(alignment: .leading, spacing: 12) {
                SettingsSectionHeader(
                    title: NSLocalizedString("Finder Preview Font Size", comment: "Finder pane font size section title"),
                    description: NSLocalizedString("Font size when previewing in Finder's column view", comment: "Finder pane font size section description")
                )

                VStack(spacing: 0) {
                    HStack {
                        Text(NSLocalizedString("Font Size", comment: "Font size label"))
                            .font(.system(size: 13))
                        Spacer()
                        Text("\(Int(preference.cachedFinderPaneFontSize))px")
                            .font(.system(size: 13, weight: .medium, design: .monospaced))
                            .foregroundColor(.accentColor)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)

                    Divider()

                    HStack(spacing: 8) {
                        Text("A").font(.system(size: 11)).foregroundColor(.secondary).accessibilityHidden(true)
                        Slider(
                            value: Binding(
                                get: { preference.cachedFinderPaneFontSize },
                                set: { preference.finderPaneFontSize = $0 }
                            ),
                            in: 10...24,
                            step: 1
                        )
                        .accentColor(.accentColor)
                        .accessibilityLabel(Text(NSLocalizedString("Finder Preview Font Size", comment: "Finder pane font size section title")))
                        .accessibilityValue(Text("\(Int(preference.cachedFinderPaneFontSize))px"))
                        Text("A").font(.system(size: 20)).foregroundColor(.secondary).accessibilityHidden(true)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(8)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color(NSColor.separatorColor), lineWidth: 1)
                )
            }

            // Code Theme
            VStack(alignment: .leading, spacing: 12) {
                SettingsSectionHeader(
                    title: NSLocalizedString("Code Highlighting", comment: "Code theme section title"),
                    description: NSLocalizedString("Syntax highlighting theme for code blocks", comment: "Code theme section description")
                )


                VStack(spacing: 0) {
                    CodeThemeRow(name: NSLocalizedString("Default", comment: "Default code theme"),
                                 id: "default", color: Color(NSColor.textColor))
                    Divider().padding(.leading, 36)
                    CodeThemeRow(name: "GitHub", id: "github", color: Color(red: 0.141, green: 0.161, blue: 0.243))
                    Divider().padding(.leading, 36)
                    CodeThemeRow(name: "Monokai", id: "monokai", color: Color(red: 0.153, green: 0.157, blue: 0.133))
                    Divider().padding(.leading, 36)
                    CodeThemeRow(name: "Atom One Dark", id: "atom-one-dark", color: Color(red: 0.157, green: 0.173, blue: 0.204))
                }
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(8)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color(NSColor.separatorColor), lineWidth: 1)
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func codeThemeRowAccessibility(name: String, id: String, current: String) -> SelectableRowAccessibilityState {
        SelectableRowAccessibilityState(
            identifier: "settings-code-theme-\(id)",
            label: name,
            isSelected: current == id
        )
    }

    private func CodeThemeRow(name: String, id: String, color: Color) -> some View {
        let a11y = Self.codeThemeRowAccessibility(name: name, id: id, current: preference.cachedCodeHighlightTheme)
        let isSelected = a11y.isSelected
        return Button(action: { preference.codeHighlightTheme = id }) {
            HStack(spacing: 10) {
                Circle()
                    .fill(color)
                    .frame(width: 12, height: 12)
                    .overlay(Circle().stroke(Color(NSColor.separatorColor), lineWidth: 0.5))
                    .accessibilityHidden(true)

                Text(name)
                    .font(.system(size: 13))
                    .foregroundColor(.primary)

                Spacer()

                if isSelected {
                    Image(systemName: "checkmark")
                        .foregroundColor(.accentColor)
                        .font(.system(size: 11, weight: .semibold))
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .selectableRowAccessibility(a11y)
    }
}

// MARK: - Shared Components

struct SettingsSectionHeader: View {
    let title: String
    let description: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.headline)
            Text(description)
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }
}


private struct PreferenceSaveFailureBanner: View {
    let incident: ErrorIncident
    let onRetry: () -> Void
    let onReport: () -> Void
    let onReview: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(ErrorFeedback.text(incident.displayTitle))
                .font(.headline)
            Text(ErrorFeedback.text(incident.guidance))
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(ErrorFeedback.disclosure)
                .font(.caption2)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button(ErrorFeedback.text("Try Again"), action: onRetry)
                Button(ErrorFeedback.text("Report This Problem"), action: onReport)
                Button(ErrorFeedback.text("Review Feedback…"), action: onReview)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(NSColor.controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color(NSColor.separatorColor), lineWidth: 1)
        )
    }
}

/// Persistent coordinator that outlives the Appearance Settings tab so an in-flight usage
/// statistics write failure still surfaces its recovery alert and retains retry state even if
/// the user switched tabs or closed the tab view before the write finished (H24-29).
@MainActor
final class UsageTelemetryWriteCoordinator: ObservableObject {
    static let shared = UsageTelemetryWriteCoordinator()

    struct FailedWriteState: Equatable {
        let requestedEnabled: Bool
        let failureCount: Int
        let incident: ErrorIncident

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.requestedEnabled == rhs.requestedEnabled
                && lhs.failureCount == rhs.failureCount
                && lhs.incident.id == rhs.incident.id
                && lhs.incident.stage == rhs.incident.stage
        }
    }

    @Published private(set) var inFlightRequestedByKey: [ObjectIdentifier: Bool] = [:]
    @Published private(set) var failedWriteByKey: [ObjectIdentifier: FailedWriteState] = [:]

    func isUpdating(for telemetry: UsageTelemetry) -> Bool {
        inFlightRequestedByKey[ObjectIdentifier(telemetry)] != nil
    }

    private var latestAttemptIDByKey: [ObjectIdentifier: UInt64] = [:]

    func failedWrite(for telemetry: UsageTelemetry) -> FailedWriteState? {
        failedWriteByKey[ObjectIdentifier(telemetry)]
    }

    func latestAttemptID(for telemetry: UsageTelemetry) -> UInt64 {
        latestAttemptIDByKey[ObjectIdentifier(telemetry)] ?? 0
    }

    func isLatestAttempt(_ attemptID: UInt64, for telemetry: UsageTelemetry) -> Bool {
        latestAttemptIDByKey[ObjectIdentifier(telemetry)] == attemptID
    }

    func beginWrite(requestedEnabled: Bool, for telemetry: UsageTelemetry) -> Bool {
        beginWriteWithAttempt(requestedEnabled: requestedEnabled, for: telemetry) != nil
    }

    /// Atomically begins a coordinated settings write, returning its monotonic attempt ID and
    /// notifying live controllers so UI controls stay disabled across alert retries too (H-23).
    func beginWriteWithAttempt(requestedEnabled: Bool, for telemetry: UsageTelemetry) -> UInt64? {
        let key = ObjectIdentifier(telemetry)
        guard inFlightRequestedByKey[key] == nil else { return nil }
        let nextAttempt = (latestAttemptIDByKey[key] ?? 0) &+ 1
        latestAttemptIDByKey[key] = nextAttempt
        inFlightRequestedByKey[key] = requestedEnabled
        notifyObservers(for: telemetry, event: .writeStarted)
        return nextAttempt
    }

    enum CoordinatorEvent {
        case writeStarted
        case writeFinished(saved: Bool)
        case failedWriteCleared
    }

    private var observersByKey: [ObjectIdentifier: [UUID: (CoordinatorEvent) -> Void]] = [:]

    func addObserver(for telemetry: UsageTelemetry, handler: @escaping (CoordinatorEvent) -> Void) -> UUID {
        let token = UUID()
        let key = ObjectIdentifier(telemetry)
        observersByKey[key, default: [:]][token] = handler
        return token
    }

    func removeObserver(_ token: UUID, for telemetry: UsageTelemetry) {
        let key = ObjectIdentifier(telemetry)
        observersByKey[key]?.removeValue(forKey: token)
        if observersByKey[key]?.isEmpty == true {
            observersByKey.removeValue(forKey: key)
        }
    }

    private func notifyObservers(for telemetry: UsageTelemetry, event: CoordinatorEvent) {
        let handlers = Array((observersByKey[ObjectIdentifier(telemetry)] ?? [:]).values)
        for handler in handlers {
            handler(event)
        }
    }

    @discardableResult
    func finishWrite(requestedEnabled: Bool, saved: Bool, for telemetry: UsageTelemetry) -> FailedWriteState? {
        let key = ObjectIdentifier(telemetry)
        inFlightRequestedByKey.removeValue(forKey: key)
        let resultingFailure: FailedWriteState?
        if saved {
            failedWriteByKey.removeValue(forKey: key)
            resultingFailure = nil
        } else {
            let prev = failedWriteByKey[key]?.failureCount ?? 0
            // H-15: Capture the safe incident once per failed write attempt and retain it in the
            // shared coordinator so BOTH the alert and any reopened Settings inline notice share
            // the original failed attempt without triggering another preference write.
            let stage = requestedEnabled ? "usage-enable" : "usage-disable"
            let incident = ErrorFeedback.capture(.usageSettings, stage: stage, useCachedPreferences: true)
            let state = FailedWriteState(
                requestedEnabled: requestedEnabled,
                failureCount: prev + 1,
                incident: incident
            )
            failedWriteByKey[key] = state
            resultingFailure = state
        }
        notifyObservers(for: telemetry, event: .writeFinished(saved: saved))
        return resultingFailure
    }

    func clearFailedWrite(for telemetry: UsageTelemetry) {
        failedWriteByKey.removeValue(forKey: ObjectIdentifier(telemetry))
        notifyObservers(for: telemetry, event: .failedWriteCleared)
    }

    func resetForTesting() {
        inFlightRequestedByKey.removeAll()
        failedWriteByKey.removeAll()
        latestAttemptIDByKey.removeAll()
        observersByKey.removeAll()
    }
}

/// Versioned state coordinator for `UsageTelemetrySetting` so out-of-order availability reads
/// can never revert a newer write or clear a current unavailable incident, and the control stays
/// busy through the confirming post-write readback (H22-62, H24-29).
@MainActor
final class UsageTelemetrySettingController: ObservableObject {
    @Published private(set) var loadState: UsageTelemetrySetting.LoadState
    @Published private(set) var isUpdating = false
    @Published private(set) var unavailableDraft: IncidentDraft?
    @Published var includeUnavailableDiagnostics = true {
        didSet {
            unavailableDraft?.includeDiagnostics = includeUnavailableDiagnostics
        }
    }
    @Published private(set) var lastFailedWrite: UsageTelemetryWriteCoordinator.FailedWriteState?
    @Published var includeFailedWriteDiagnostics = true
    var failedWriteReportHandlerForTesting: ((IncidentDraft, Bool) -> Void)?

    private let telemetry: UsageTelemetry
    private let writeCoordinator: UsageTelemetryWriteCoordinator
    private let readAvailability: (@escaping (UsageTelemetry.AvailabilityState) -> Void) -> Void
    private let writeEnabled: (Bool, @escaping (Bool) -> Void) -> Void
    private let presentFailure: (Bool, @escaping () -> Void) -> Void
    private let onRenderedStateChanged: ((UsageTelemetrySetting.RenderedControlState) -> Void)?
    private var readSequence: UInt64 = 0
    private var minAcceptedReadSequence: UInt64 = 0
    private var lastAppliedReadSequence: UInt64 = 0
    private var confirmingWriteReadSequence: UInt64?
    private var ownsInFlightWrite = false
    private var coordinatorObserverToken: UUID?

    init(
        telemetry: UsageTelemetry = .shared,
        initialLoadState: UsageTelemetrySetting.LoadState = .loading,
        writeCoordinator: UsageTelemetryWriteCoordinator? = nil,
        readAvailability: ((@escaping (UsageTelemetry.AvailabilityState) -> Void) -> Void)? = nil,
        writeEnabled: ((Bool, @escaping (Bool) -> Void) -> Void)? = nil,
        presentFailure: ((Bool, @escaping () -> Void) -> Void)? = nil,
        onRenderedStateChanged: ((UsageTelemetrySetting.RenderedControlState) -> Void)? = nil
    ) {
        let resolvedCoordinator = writeCoordinator ?? .shared
        let resolvedWriteEnabled: (Bool, @escaping (Bool) -> Void) -> Void = writeEnabled ?? { val, cb in
            telemetry.setEnabledAsync(val, completion: cb)
        }
        self.telemetry = telemetry
        self.writeCoordinator = resolvedCoordinator
        self.loadState = initialLoadState
        self.isUpdating = resolvedCoordinator.isUpdating(for: telemetry)
        self.lastFailedWrite = resolvedCoordinator.failedWrite(for: telemetry)
        self.readAvailability = readAvailability ?? { cb in telemetry.readAvailabilityStateAsync(completion: cb) }
        self.writeEnabled = resolvedWriteEnabled
        self.presentFailure = presentFailure ?? { requested, onSuccess in
            // H-23: Route the alert's recovery action back through `UsageTelemetryWriteCoordinator`
            // with attempt-ID tracking so alert retries keep Settings controls disabled, prevent
            // concurrent duplicate writes, refresh live controllers, and suppress obsolete alerts.
            func presentCoordinatedAlert(forAttempt expectedAttempt: UInt64) {
                let isLatest = MainActor.assumeIsolated {
                    resolvedCoordinator.isLatestAttempt(expectedAttempt, for: telemetry)
                }
                guard isLatest else { return }
                UsageTelemetry.showPreferenceFailure(
                    requestedEnabled: requested,
                    telemetry: telemetry,
                    incident: MainActor.assumeIsolated { resolvedCoordinator.failedWrite(for: telemetry)?.incident },
                    retryActionOverride: {
                        Task { @MainActor in
                            guard let retryAttempt = resolvedCoordinator.beginWriteWithAttempt(
                                requestedEnabled: requested,
                                for: telemetry
                            ) else { return }
                            resolvedWriteEnabled(requested) { saved in
                                Task { @MainActor in
                                    _ = resolvedCoordinator.finishWrite(
                                        requestedEnabled: requested,
                                        saved: saved,
                                        for: telemetry
                                    )
                                    if saved {
                                        onSuccess()
                                    } else {
                                        presentCoordinatedAlert(forAttempt: retryAttempt)
                                    }
                                }
                            }
                        }
                    },
                    onSuccess: { _ in onSuccess() }
                )
            }
            let latestAttempt = MainActor.assumeIsolated {
                resolvedCoordinator.latestAttemptID(for: telemetry)
            }
            presentCoordinatedAlert(forAttempt: latestAttempt)
        }
        self.onRenderedStateChanged = onRenderedStateChanged
        if case .resolved(.unavailable) = initialLoadState {
            let incident = ErrorFeedback.capture(.usageSettings, reason: .operationFailed, stage: "usage-read", useCachedPreferences: true)
            self.unavailableDraft = IncidentDraft(incident)
        }
        // Subscribe to shared coordinator completion events so reopening Appearance mid-write
        // always transitions out of `.loading` on both write success and write failure (H25-20).
        self.coordinatorObserverToken = self.writeCoordinator.addObserver(for: telemetry) { [weak self] event in
            self?.handleCoordinatorEvent(event)
        }
    }

    deinit {
        if let token = coordinatorObserverToken {
            let coordinator = writeCoordinator
            let targetTelemetry = telemetry
            Task { @MainActor in
                coordinator.removeObserver(token, for: targetTelemetry)
            }
        }
    }

    private func handleCoordinatorEvent(_ event: UsageTelemetryWriteCoordinator.CoordinatorEvent) {
        switch event {
        case .writeStarted:
            // H-23: Reflect coordinated alert retries (or sibling controller writes) immediately
            // so the toggle and inline Try Again stay disabled while the retry write is pending.
            guard !ownsInFlightWrite else { return }
            isUpdating = true
            refreshPendingAfterUpdate = false
            readSequence &+= 1
            minAcceptedReadSequence = readSequence + 1
            confirmingWriteReadSequence = nil
            onRenderedStateChanged?(renderedState)
        case .writeFinished(let saved):
            // The controller that initiated this write handles its own confirming readback directly.
            guard !ownsInFlightWrite else { return }
            lastFailedWrite = writeCoordinator.failedWrite(for: telemetry)
            refreshPendingAfterUpdate = false
            readSequence &+= 1
            minAcceptedReadSequence = readSequence + 1
            confirmingWriteReadSequence = nil
            if saved {
                isUpdating = true
                refreshAvailability(completingWrite: true)
            } else {
                isUpdating = false
                onRenderedStateChanged?(renderedState)
                refreshAvailability()
            }
        case .failedWriteCleared:
            lastFailedWrite = nil
            if !isUpdating {
                refreshAvailability()
            }
        }
    }

    var renderedState: UsageTelemetrySetting.RenderedControlState {
        UsageTelemetrySetting.renderedControlState(for: loadState, isUpdating: isUpdating)
    }

    /// Coalesces incoming refresh notifications that arrive while a write or its confirming
    /// readback is in flight so one final authoritative reread runs before enabling the control (H23-10).
    private var refreshPendingAfterUpdate = false

    func refreshAvailability(completingWrite: Bool = false) {
        // While a write + confirming readback is already in progress, coalesce background triggers
        // instead of dropping them so a concurrent change is never left stale (H22-62, H23-10).
        if isUpdating && !completingWrite {
            refreshPendingAfterUpdate = true
            return
        }
        readSequence &+= 1
        let seq = readSequence
        if completingWrite {
            confirmingWriteReadSequence = seq
        }
        readAvailability { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard seq >= self.minAcceptedReadSequence, seq >= self.lastAppliedReadSequence else {
                    return
                }
                self.lastAppliedReadSequence = seq
                if self.confirmingWriteReadSequence == seq {
                    self.confirmingWriteReadSequence = nil
                    if self.refreshPendingAfterUpdate {
                        self.refreshPendingAfterUpdate = false
                        self.loadState = .resolved(state)
                        self.refreshAvailability(completingWrite: true)
                        return
                    }
                    self.isUpdating = false
                }
                self.loadState = .resolved(state)
                if case .unavailable = state {
                    if self.unavailableDraft == nil {
                        let incident = ErrorFeedback.capture(.usageSettings, reason: .operationFailed, stage: "usage-read", useCachedPreferences: true)
                        let draft = IncidentDraft(incident)
                        draft.includeDiagnostics = self.includeUnavailableDiagnostics
                        self.unavailableDraft = draft
                    }
                } else {
                    self.unavailableDraft = nil
                }
                self.onRenderedStateChanged?(self.renderedState)
            }
        }
    }

    func ensureUnavailableDraft() -> IncidentDraft {
        if let existing = unavailableDraft {
            existing.includeDiagnostics = includeUnavailableDiagnostics
            return existing
        }
        let incident = ErrorFeedback.capture(.usageSettings, reason: .operationFailed, stage: "usage-read", useCachedPreferences: true)
        let draft = IncidentDraft(incident)
        draft.includeDiagnostics = includeUnavailableDiagnostics
        unavailableDraft = draft
        return draft
    }

    func reportFailedWrite(review: Bool) {
        guard let failedWrite = lastFailedWrite ?? writeCoordinator.failedWrite(for: telemetry) else { return }
        let draft = IncidentDraft(failedWrite.incident)
        draft.includeDocument = false
        draft.materialContext = nil
        draft.includeDiagnostics = includeFailedWriteDiagnostics
        if let handler = failedWriteReportHandlerForTesting {
            handler(draft, review)
            return
        }
        ErrorFeedback.report(draft, review: review, failure: { ErrorFeedback.showDraft($0, failed: true) })
    }

    func dismissFailedWrite() {
        writeCoordinator.clearFailedWrite(for: telemetry)
        lastFailedWrite = nil
    }

    func applyEnabled(_ newValue: Bool) {
        guard !isUpdating else { return }
        guard let attemptID = writeCoordinator.beginWriteWithAttempt(requestedEnabled: newValue, for: telemetry) else { return }
        isUpdating = true
        ownsInFlightWrite = true
        refreshPendingAfterUpdate = false
        // Invalidate ALL in-flight pre-write reads before starting the write so a late earlier
        // observation can never overwrite the newly persisted choice (H22-62).
        readSequence &+= 1
        minAcceptedReadSequence = readSequence + 1
        confirmingWriteReadSequence = nil
        onRenderedStateChanged?(renderedState)
        // Capture coordinator, telemetry, and failure presenter independently of the transient
        // view controller so switching Settings tabs mid-write never silently drops failure recovery (H24-29).
        let coordinator = self.writeCoordinator
        let targetTelemetry = self.telemetry
        let failurePresenter = self.presentFailure
        writeEnabled(newValue) { [weak self] saved in
            Task { @MainActor [weak self] in
                coordinator.finishWrite(requestedEnabled: newValue, saved: saved, for: targetTelemetry)
                self?.ownsInFlightWrite = false
                if saved {
                    guard let self else { return }
                    self.lastFailedWrite = nil
                    // Keep `isUpdating == true` through the authoritative confirming readback so
                    // the switch cannot accept repeated changes against stale UI state (H22-62).
                    self.refreshAvailability(completingWrite: true)
                } else {
                    if let self {
                        let hadPendingRefresh = self.refreshPendingAfterUpdate
                        self.refreshPendingAfterUpdate = false
                        self.isUpdating = false
                        self.lastFailedWrite = coordinator.failedWrite(for: targetTelemetry)
                        self.onRenderedStateChanged?(self.renderedState)
                        if hadPendingRefresh {
                            self.refreshAvailability()
                        }
                    }
                    guard coordinator.isLatestAttempt(attemptID, for: targetTelemetry) else { return }
                    failurePresenter(newValue) { [weak self] in
                        Task { @MainActor [weak self] in
                            coordinator.clearFailedWrite(for: targetTelemetry)
                            self?.lastFailedWrite = nil
                            self?.refreshAvailability()
                        }
                    }
                }
            }
        }
    }
}

struct UsageTelemetrySetting: View {
    /// Distinguishes initial async loading from a confirmed `.unavailable` read error (H10-55).
    enum LoadState: Equatable {
        case loading
        case resolved(UsageTelemetry.AvailabilityState)
    }

    /// Exact rendered control contract shared directly by `body` and headless XCTests so removing,
    /// disabling, or mislabeling the resolved toggle fails verification immediately (H17-40).
    enum RenderedControlState: Equatable {
        case loading(indicatorIdentifier: String, rowIdentifier: String, label: String, status: String)
        case unavailable(label: String, isUpdating: Bool)
        case toggle(identifier: String, label: String, isOn: Bool, isEnabled: Bool)
    }

    let telemetry: UsageTelemetry
    @StateObject private var controller: UsageTelemetrySettingController
    @State private var showDetails = false

    init(
        telemetry: UsageTelemetry = .shared,
        initialLoadState: LoadState = .loading,
        onRenderedStateChangedForTesting: ((RenderedControlState) -> Void)? = nil
    ) {
        self.telemetry = telemetry
        self._controller = StateObject(wrappedValue: UsageTelemetrySettingController(
            telemetry: telemetry,
            initialLoadState: initialLoadState,
            onRenderedStateChanged: onRenderedStateChangedForTesting
        ))
    }

    static func renderedControlState(for loadState: LoadState, isUpdating: Bool) -> RenderedControlState {
        let title = NSLocalizedString("Share Usage Statistics", comment: "Telemetry setting")
        switch loadState {
        case .loading:
            return .loading(
                indicatorIdentifier: "usage-telemetry-loading-indicator",
                rowIdentifier: "usage-telemetry-loading-row",
                label: title,
                status: NSLocalizedString("Checking usage statistics preference…", comment: "Telemetry loading status")
            )
        case .resolved(.unavailable):
            return .unavailable(label: title, isUpdating: isUpdating)
        case .resolved(.enabled):
            return .toggle(identifier: "usage-telemetry-toggle", label: title, isOn: true, isEnabled: !isUpdating)
        case .resolved(.disabled):
            return .toggle(identifier: "usage-telemetry-toggle", label: title, isOn: false, isEnabled: !isUpdating)
        }
    }

    var currentLoadStateForTesting: LoadState { controller.loadState }
    var showsLoadingIndicatorForTesting: Bool { controller.loadState == .loading }
    var unavailableDraftForTesting: IncidentDraft? { controller.unavailableDraft }

    private func refreshAvailability() {
        controller.refreshAvailability()
    }

    private func ensureUnavailableDraft() -> IncidentDraft {
        controller.ensureUnavailableDraft()
    }

    private func applyEnabled(_ newValue: Bool) {
        controller.applyEnabled(newValue)
    }

    var body: some View {
        let rendered = controller.renderedState
        VStack(alignment: .leading, spacing: 6) {
            switch rendered {
            case .loading(let indicatorID, let rowID, let label, let statusText):
                // Never display an "Off" switch before the preference has actually been read (H11-39, H17-40).
                VStack(alignment: .leading, spacing: 4) {
                    Text(label)
                        .font(.system(size: 13, weight: .medium))
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityIdentifier(indicatorID)
                        Text(statusText)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier(rowID)
                    .accessibilityLabel(label)
                    .accessibilityValue(statusText)
                }
            case .unavailable(let label, let busy):
                // Distinguish confirmed unreadable/contended telemetry state from initial load and explicit Off opt-out (H7-19, H10-55, H11-33).
                Text(label)
                    .font(.system(size: 13, weight: .medium))
                Text(NSLocalizedString("Usage statistics status could not be read. Try again or turn statistics off explicitly.", comment: "Telemetry unavailable state"))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(ErrorFeedback.alertDisclosure(includeDiagnostics: controller.includeUnavailableDiagnostics))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Toggle(ErrorFeedback.text("Include diagnostics"), isOn: Binding(
                    get: { controller.includeUnavailableDiagnostics },
                    set: { newValue in
                        controller.includeUnavailableDiagnostics = newValue
                    }
                ))
                .font(.caption)
                .disabled(busy)
                HStack(spacing: 8) {
                    Button(NSLocalizedString("Try Again", comment: "Retry reading telemetry preference")) {
                        refreshAvailability()
                    }
                    .disabled(busy)
                    Button(NSLocalizedString("Turn Off Usage Statistics", comment: "Telemetry action")) {
                        applyEnabled(false)
                    }
                    .disabled(busy)
                    Button(ErrorFeedback.text("Report This Problem")) {
                        let draft = ensureUnavailableDraft()
                        ErrorFeedback.report(draft, failure: { ErrorFeedback.showDraft($0, failed: true) })
                    }
                    .disabled(busy)
                    Button(ErrorFeedback.text("Review Feedback…")) {
                        let draft = ensureUnavailableDraft()
                        ErrorFeedback.report(draft, review: true, failure: { ErrorFeedback.showDraft($0, failed: true) })
                    }
                    .disabled(busy)
                }
            case .toggle(let toggleID, let label, let isOn, let isEnabledFlag):
                Toggle(label,
                    isOn: Binding(get: { isOn }, set: { newValue in
                        applyEnabled(newValue)
                    }))
                .accessibilityIdentifier(toggleID)
                .disabled(!isEnabledFlag)
            }
            if let failedWrite = controller.lastFailedWrite {
                VStack(alignment: .leading, spacing: 6) {
                    Text(NSLocalizedString("Your previous usage statistics change could not be saved.", comment: "Unresolved telemetry write failure"))
                        .font(.caption)
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(ErrorFeedback.alertDisclosure(includeDiagnostics: controller.includeFailedWriteDiagnostics))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Toggle(ErrorFeedback.text("Include diagnostics"), isOn: $controller.includeFailedWriteDiagnostics)
                        .font(.caption)
                        .disabled(controller.isUpdating)
                    HStack(spacing: 8) {
                        Button(NSLocalizedString("Try Again", comment: "Retry failed telemetry preference change")) {
                            applyEnabled(failedWrite.requestedEnabled)
                        }
                        .disabled(controller.isUpdating)
                        Button(ErrorFeedback.text("Report This Problem")) {
                            controller.reportFailedWrite(review: false)
                        }
                        .disabled(controller.isUpdating)
                        Button(ErrorFeedback.text("Review Feedback…")) {
                            controller.reportFailedWrite(review: true)
                        }
                        .disabled(controller.isUpdating)
                        Button(ErrorFeedback.text("Dismiss")) {
                            controller.dismissFailedWrite()
                        }
                        .disabled(controller.isUpdating)
                    }
                    .controlSize(.small)
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(NSColor.controlBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(NSColor.separatorColor), lineWidth: 1))
            }
            Text(NSLocalizedString("Share a random installation identifier, app/system versions, CPU architecture, system timezone, daily reading time, view counts, and first-use measurement. No document names or contents. Uploads occur at most hourly while in use.", comment: "Telemetry disclosure"))
                .font(.caption).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            DisclosureGroup(NSLocalizedString("What is shared…", comment: "Telemetry details disclosure"), isExpanded: $showDetails) {
                Text(NSLocalizedString("Included fields: random installation UUID (reset when turned off and back on), app version, macOS version, CPU architecture, timezone, upload timestamp, daily active seconds and view counts by source (app or Quick Look) with a random daily counter ID and update sequence, and one-time first-use lifecycle event metadata (event ID, timestamp, source, identity origin). Document paths, titles, and contents are never collected.", comment: "Telemetry field details"))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
            }
            .font(.caption)
        }
        .onAppear { refreshAvailability() }
        .onReceive(NotificationCenter.default.publisher(for: UsageTelemetry.settingsChanged)) { _ in
            refreshAvailability()
        }
        .onReceive(DistributedNotificationCenter.default().publisher(for: UsageTelemetry.distributedSettingsChanged)) { _ in
            refreshAvailability()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshAvailability()
        }
    }
}

/// Single shared relaunch coordinator preventing duplicate `/usr/bin/open -n -a` spawns across
/// repeated "Restart Now" clicks and ensuring no replacement process starts before a cancellable
/// quit decision is confirmed (H9-17, H10-21).
@MainActor
final class AppRelaunchCoordinator: ObservableObject {
    static let shared = AppRelaunchCoordinator(deferLaunchUntilTerminationConfirmed: true)
    @Published private(set) var isRelaunching = false
    private(set) var pendingConfirmedBundleURL: URL?
    /// Active relaunch request identifier invalidated on cancellation so late flush callbacks
    /// from a cancelled Restart Now can never recreate `pendingConfirmedBundleURL` or terminate (H11-04).
    private var activeRequestID: UUID?
    /// Tracks which active relaunch request is explicitly awaiting confirmation from a diagnostic
    /// history warning so a cancelled or superseded warning closure can never reactivate relaunch (H22-61).
    private var awaitingHistoryWarningRequestID: UUID?
    var hasPendingConfirmedRelaunch: Bool { pendingConfirmedBundleURL != nil }
    func setPendingConfirmedBundleURLForTesting(_ url: URL?) { pendingConfirmedBundleURL = url }

    private let flushPreferencesDetailed: (@escaping (AppearancePreference.SharedPreferenceFlushResult) -> Void) -> Void
    private let launchReplacement: (URL, @escaping (Bool, Error?) -> Void) -> Void
    private let terminateApp: () -> Void
    private let presentFailure: (ErrorIncident, String, @escaping () -> Void) -> Void
    private let presentHistoryWarning: (ErrorIncident, Bool, @escaping () -> Void) -> Void
    private let deferLaunchUntilTerminationConfirmed: Bool
    private let synchronizeStandardDefaults: @Sendable () -> Bool
    private let standardDefaultsSyncTimeout: TimeInterval

    init(
        flushPreferences: ((@escaping (Bool) -> Void) -> Void)? = nil,
        flushPreferencesDetailed: ((@escaping (AppearancePreference.SharedPreferenceFlushResult) -> Void) -> Void)? = nil,
        launchReplacement: @escaping (URL, @escaping (Bool, Error?) -> Void) -> Void = AppRelaunchCoordinator.defaultLaunchReplacement,
        terminateApp: @escaping () -> Void = { MainActor.assumeIsolated { NSApp.terminate(nil) } },
        presentFailure: @escaping (ErrorIncident, String, @escaping () -> Void) -> Void = { incident, title, recovery in
            ErrorFeedback.present(incident, recoveryTitle: title, recovery: recovery)
        },
        presentHistoryWarning: @escaping (ErrorIncident, Bool, @escaping () -> Void) -> Void = { incident, historyUnreadableOnDisk, proceed in
            let guidance = historyUnreadableOnDisk
                ? "Your preferences were saved and the existing diagnostic history file was preserved unchanged. You can restart now or report this problem."
                : "Your preferences were saved, but diagnostic history persistence could not be confirmed. You can restart now or report this problem."
            ErrorFeedback.present(
                incident,
                title: "Preferences saved, but diagnostic history could not be updated",
                guidance: guidance,
                recoveryTitle: "Restart Now",
                recovery: proceed
            )
        },
        deferLaunchUntilTerminationConfirmed: Bool = false,
        synchronizeStandardDefaults: @escaping @Sendable () -> Bool = { UserDefaults.standard.synchronize() },
        standardDefaultsSyncTimeout: TimeInterval = 2.5
    ) {
        if let flushPreferencesDetailed {
            self.flushPreferencesDetailed = flushPreferencesDetailed
        } else if let flushPreferences {
            self.flushPreferencesDetailed = { cb in
                flushPreferences { ok in
                    cb(AppearancePreference.SharedPreferenceFlushResult(
                        preferencesSaved: ok,
                        historySaved: ok,
                        historyUnreadableOnDisk: false
                    ))
                }
            }
        } else {
            self.flushPreferencesDetailed = { cb in
                AppearancePreference.shared.flushSharedPreferencesDetailedAsync(timeout: 3.0, completion: cb)
            }
        }
        self.launchReplacement = launchReplacement
        self.terminateApp = terminateApp
        self.presentFailure = presentFailure
        self.presentHistoryWarning = presentHistoryWarning
        self.deferLaunchUntilTerminationConfirmed = deferLaunchUntilTerminationConfirmed
        self.synchronizeStandardDefaults = synchronizeStandardDefaults
        self.standardDefaultsSyncTimeout = max(0.05, standardDefaultsSyncTimeout)
    }

    /// Runs `UserDefaults.standard.synchronize()` off the main actor under a bounded wall-clock
    /// deadline so slow or wedged cfprefsd storage never freezes the UI before or during quit (R42 Host F-11).
    private func synchronizeStandardDefaultsOffMain(
        completion: @escaping @MainActor (Bool, Error?) -> Void
    ) {
        let syncBlock = synchronizeStandardDefaults
        let timeoutSeconds = standardDefaultsSyncTimeout
        final class SyncOnceBox: @unchecked Sendable {
            let lock = NSLock()
            var settled = false
            func claim() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                guard !settled else { return false }
                settled = true
                return true
            }
        }
        let once = SyncOnceBox()
        let timeoutWork = DispatchWorkItem {
            guard once.claim() else { return }
            let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
            Task { @MainActor in
                completion(false, timeoutErr)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutWork)
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = syncBlock()
            guard once.claim() else { return }
            timeoutWork.cancel()
            Task { @MainActor in
                completion(ok, nil)
            }
        }
    }

    private func presentPreferenceSaveFailure(error: Error? = nil) {
        activeRequestID = nil
        awaitingHistoryWarningRequestID = nil
        isRelaunching = false
        pendingConfirmedBundleURL = nil
        // R42 Host F-10: Capture from cached preferences so stalled storage never blocks error recovery.
        let incident = ErrorFeedback.capture(.relaunch, error: error, reason: .operationFailed, stage: "preference-save", useCachedPreferences: true)
        presentFailure(incident, "Try Again") { [weak self] in
            self?.requestRelaunch()
        }
    }

    private func continueRelaunchAfterPreferencesSaved(requestID: UUID) {
        guard activeRequestID == requestID else { return }
        isRelaunching = true
        // H-13 & R42 Host F-11: Verify standard UserDefaults synchronization OFF the main actor
        // under a bounded deadline, rechecking request identity on completion.
        synchronizeStandardDefaultsOffMain { [weak self] synced, syncError in
            guard let self, self.activeRequestID == requestID else { return }
            guard synced else {
                self.presentPreferenceSaveFailure(error: syncError)
                return
            }
            let bundleURL = Bundle.main.bundleURL
            if self.deferLaunchUntilTerminationConfirmed {
                // Defer launching the replacement instance until `applicationShouldTerminate`
                // confirms termination, so cancelling quit never leaves two live host apps (H10-21).
                self.pendingConfirmedBundleURL = bundleURL
                self.terminateApp()
                return
            }
            self.launchReplacement(bundleURL) { [weak self] succeeded, error in
                Task { @MainActor [weak self] in
                    guard let self, self.activeRequestID == requestID else { return }
                    if succeeded {
                        self.terminateApp()
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.activeRequestID == requestID else { return }
                            self.isRelaunching = false
                        }
                    } else {
                        self.activeRequestID = nil
                        self.isRelaunching = false
                        let incident = ErrorFeedback.capture(.relaunch, error: error, stage: "relaunch", useCachedPreferences: true)
                        self.presentFailure(incident, "Quit FluxMarkdown") { [weak self] in
                            self?.terminateApp()
                        }
                    }
                }
            }
        }
    }

    func requestRelaunch() {
        guard !isRelaunching else { return }
        isRelaunching = true
        let requestID = UUID()
        activeRequestID = requestID
        awaitingHistoryWarningRequestID = nil
        flushPreferencesDetailed { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.activeRequestID == requestID else { return }
                guard result.preferencesSaved else {
                    self.activeRequestID = nil
                    self.awaitingHistoryWarningRequestID = nil
                    self.isRelaunching = false
                    self.pendingConfirmedBundleURL = nil
                    let incident = ErrorFeedback.capture(.relaunch, reason: .operationFailed, stage: "preference-save", useCachedPreferences: true)
                    self.presentFailure(incident, "Try Again") { [weak self] in
                        self?.requestRelaunch()
                    }
                    return
                }
                if !result.historySaved {
                    // Preferences saved, while diagnostic history (e.g. preserved future-schema file) could not update.
                    // Identify diagnostic history explicitly and offer to proceed with Restart Now (Q11-07).
                    // Require the exact active request AND awaiting-confirmation state so a cancelled
                    // or superseded warning closure can never bypass a fresh preference flush (H22-61).
                    self.isRelaunching = false
                    self.pendingConfirmedBundleURL = nil
                    self.awaitingHistoryWarningRequestID = requestID
                    let incident = ErrorFeedback.capture(.relaunch, reason: .operationFailed, stage: "diagnostic-history-save", useCachedPreferences: true)
                    self.presentHistoryWarning(incident, result.historyUnreadableOnDisk) { [weak self] in
                        guard let self,
                              self.activeRequestID == requestID,
                              self.awaitingHistoryWarningRequestID == requestID else { return }
                        self.awaitingHistoryWarningRequestID = nil
                        self.continueRelaunchAfterPreferencesSaved(requestID: requestID)
                    }
                    return
                }
                self.continueRelaunchAfterPreferencesSaved(requestID: requestID)
            }
        }
    }

    /// Cancels a deferred relaunch and retires any in-flight preference flush so a late callback
    /// cannot re-arm relaunch or trigger a second quit (H10-21, H11-04, H22-61).
    func cancelPendingRelaunch() {
        activeRequestID = nil
        awaitingHistoryWarningRequestID = nil
        pendingConfirmedBundleURL = nil
        isRelaunching = false
    }

    /// Launches the replacement instance ONLY after termination persistence checks and user confirmation
    /// succeed. Invokes `completion(true)` to let the old instance finish terminating, or `completion(false)`
    /// (presenting failure recovery) if spawning the replacement failed. If the user selects Quit FluxMarkdown
    /// inside a synchronous failure alert, maps that choice directly to `completion(true)` without issuing a
    /// nested `terminateApp()` before the pending termination reply resolves (H10-21, H12-22).
    func launchPendingReplacementAfterConfirmedTermination(completion: @escaping (Bool) -> Void) {
        guard let bundleURL = pendingConfirmedBundleURL else {
            completion(true)
            return
        }
        let capturedRequestID = activeRequestID
        // H-13 & R42 Host F-11: Re-verify standard-domain synchronization OFF the main actor under
        // a bounded deadline right before launching the replacement so slow defaults never freeze
        // the termination reply and cancelled requests never launch a late replacement.
        synchronizeStandardDefaultsOffMain { [weak self] synced, syncError in
            guard let self else {
                completion(false)
                return
            }
            guard self.activeRequestID == capturedRequestID,
                  self.pendingConfirmedBundleURL == bundleURL else {
                completion(false)
                return
            }
            guard synced else {
                self.presentPreferenceSaveFailure(error: syncError)
                completion(false)
                return
            }
            self.pendingConfirmedBundleURL = nil
            self.launchReplacement(bundleURL) { [weak self] succeeded, error in
                Task { @MainActor [weak self] in
                    guard let self else {
                        completion(succeeded)
                        return
                    }
                    if succeeded {
                        completion(true)
                    } else {
                        self.activeRequestID = nil
                        self.isRelaunching = false
                        let incident = ErrorFeedback.capture(.relaunch, error: error, stage: "relaunch", useCachedPreferences: true)
                        var completionDelivered = false
                        var userChoseQuitSynchronously = false
                        self.presentFailure(incident, "Quit FluxMarkdown") { [weak self] in
                            self?.pendingConfirmedBundleURL = nil
                            if !completionDelivered {
                                userChoseQuitSynchronously = true
                            } else {
                                DispatchQueue.main.async { [weak self] in
                                    self?.terminateApp()
                                }
                            }
                        }
                        completionDelivered = true
                        completion(userChoseQuitSynchronously)
                    }
                }
            }
        }
    }

    private nonisolated static func defaultLaunchReplacement(bundleURL: URL, completion: @escaping @Sendable (Bool, Error?) -> Void) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["-n", "-a", bundleURL.path]

        final class OnceBox: @unchecked Sendable {
            let lock = NSLock()
            var completed = false
        }
        let once = OnceBox()
        @Sendable func finish(succeeded: Bool, error: Error?) {
            once.lock.lock()
            guard !once.completed else { once.lock.unlock(); return }
            once.completed = true
            once.lock.unlock()
            completion(succeeded, error)
        }

        let timeout = DispatchWorkItem {
            if task.isRunning { task.terminate() }
            finish(succeeded: false, error: nil)
        }
        task.terminationHandler = { process in
            timeout.cancel()
            finish(succeeded: process.terminationStatus == 0, error: nil)
        }

        do {
            try task.run()
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 5, execute: timeout)
        } catch {
            timeout.cancel()
            finish(succeeded: false, error: error)
        }
    }
}
