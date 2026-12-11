import AppKit
import Combine
import Foundation
import MemeDockBridge

enum AppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return L10n.text(.system)
        case .light: return L10n.text(.light)
        case .dark: return L10n.text(.dark)
        }
    }

    var appearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

enum LanguageMode: String, CaseIterable, Identifiable {
    case system
    case chinese
    case english

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return L10n.text(.system)
        case .chinese: return L10n.text(.chinese)
        case .english: return L10n.text(.english)
        }
    }

    /// Resolved language for `system`, which follows the first preferred
    /// system language and falls back to English.
    var resolved: Language {
        switch self {
        case .chinese: return .chinese
        case .english: return .english
        case .system:
            let preferred = Locale.preferredLanguages.first ?? "en"
            return preferred.hasPrefix("zh") ? .chinese : .english
        }
    }
}

/// User choices that live outside the library database. They are stored in
/// user defaults, so they survive library deletion and stay per-user.
///
/// Every change is applied here as well as stored, so the appearance and the
/// language hold whether the settings window is opened next to the library or
/// on its own; views only need to observe this object to be re-rendered.
@MainActor
final class Preferences: ObservableObject {
    static let shared = Preferences()

    private enum Key {
        static let appearance = "appearance"
        static let language = "language"
        static let copyPreset = "copyPreset"
        static let sharePreset = "sharePreset"
        static let dragPreset = "dragPreset"
        static let gifSizeLimitEnabled = "gifSizeLimitEnabled"
        static let gifSizeLimitMiB = "gifSizeLimitMiB"
        static let tileSize = "tileSize"
        static let showDockIcon = "showDockIcon"
        static let anchorToInput = "anchorToInput"
        static let shortcutHintDismissed = "shortcutHintDismissed"
        static let hideRegionUnavailable = "hideRegionUnavailable"
        static let restrictedRegionDemoMode = "restrictedRegionDemoMode"
    }

    private let defaults: UserDefaults
    @Published var shortcutHintDismissed: Bool {
        didSet { defaults.set(shortcutHintDismissed, forKey: Key.shortcutHintDismissed) }
    }
    @Published var anchorToInput: Bool {
        didSet { defaults.set(anchorToInput, forKey: Key.anchorToInput) }
    }
    @Published var hideRegionUnavailable: Bool {
        didSet { defaults.set(hideRegionUnavailable, forKey: Key.hideRegionUnavailable) }
    }
    @Published var restrictedRegionDemoMode: Bool {
        didSet { defaults.set(restrictedRegionDemoMode, forKey: Key.restrictedRegionDemoMode) }
    }
    @Published var showDockIcon: Bool {
        didSet {
            defaults.set(showDockIcon, forKey: Key.showDockIcon)
            NSApp.setActivationPolicy(showDockIcon ? .regular : .accessory)
        }
    }
    @Published var appearance: AppearanceMode {
        didSet {
            persist()
            apply()
        }
    }
    @Published var language: LanguageMode {
        didSet {
            persist()
            apply()
        }
    }

    /// What copying an image or a file hands over unless the detail pane
    /// overrides it.
    @Published var copyPreset: ExportPreset {
        didSet { persist() }
    }
    @Published var copyAnimatedPreset: ExportPreset { didSet { persist() } }
    /// What sharing and saving hand over; both produce one file for somewhere
    /// else, so they share the choice.
    @Published var sharePreset: ExportPreset {
        didSet { persist() }
    }
    @Published var shareAnimatedPreset: ExportPreset { didSet { persist() } }
    /// What a sticker dragged into another app hands over. The detail pane's
    /// temporary choice never changes it.
    @Published var dragPreset: ExportPreset {
        didSet { persist() }
    }
    @Published var dragAnimatedPreset: ExportPreset { didSet { persist() } }

    /// Global byte ceiling for Best Compatibility GIF exports (default 5 MiB).
    @Published var gifSizeLimitEnabled: Bool {
        didSet { defaults.set(gifSizeLimitEnabled, forKey: Key.gifSizeLimitEnabled) }
    }
    @Published var gifSizeLimitMiB: Int {
        didSet { defaults.set(gifSizeLimitMiB, forKey: Key.gifSizeLimitMiB) }
    }
    static let gifSizeLimitRange: ClosedRange<Int> = 1 ... 10
    static let defaultGifSizeLimitMiB = 5
    var effectiveGifMaxBytes: UInt64? {
        gifSizeLimitEnabled ? UInt64(gifSizeLimitMiB) * 1024 * 1024 : nil
    }

    /// How wide one grid tile aims to be, within `tileSizeRange`. A grid
    /// density is a display choice, so it survives relaunches.
    @Published var tileSize: CGFloat {
        didSet { persist() }
    }

    static var defaultTileSize: CGFloat { 112 }
    static let tileSizeRange: ClosedRange<CGFloat> = 80 ... 200
    private static let tileSizeStep: CGFloat = 16

    func largerStickers() {
        tileSize = min(Self.tileSizeRange.upperBound, tileSize + Self.tileSizeStep)
    }

    func smallerStickers() {
        tileSize = max(Self.tileSizeRange.lowerBound, tileSize - Self.tileSizeStep)
    }

    func resetStickerSize() {
        tileSize = Self.defaultTileSize
    }

    func displayCollectionName(_ rawName: String) -> String {
        Self.displayCollectionName(rawName, demoMode: restrictedRegionDemoMode)
    }

    static func displayCollectionName(_ rawName: String, demoMode: Bool) -> String {
        guard demoMode else { return rawName }
        let afterPrefix = stripTelegramPrefix(rawName)
        let cleaned = stripTelegramHandles(afterPrefix)
        return cleaned.isEmpty ? afterPrefix : cleaned
    }

    private static func stripTelegramPrefix(_ rawName: String) -> String {
        let trimmedStart = rawName.drop(while: \.isWhitespace)
        let prefix = "telegram"
        guard trimmedStart.count > prefix.count,
              trimmedStart.prefix(prefix.count).lowercased() == prefix else {
            return rawName
        }
        let afterWord = trimmedStart.dropFirst(prefix.count)
        guard let first = afterWord.first,
              first == "-" || first == "–" || first == "—" || first == ":" || first == "：" || first.isWhitespace else {
            return rawName
        }
        var remainder = afterWord.drop(while: \.isWhitespace)
        if let sep = remainder.first, sep == "-" || sep == "–" || sep == "—" || sep == ":" || sep == "：" {
            remainder = remainder.dropFirst().drop(while: \.isWhitespace)
        }
        return remainder.isEmpty ? rawName : String(remainder)
    }

    private static let bracketedHandleRegex = try! NSRegularExpression(
        pattern: #"(?i)\s*(?:[-–—|·/]\s*)?(?:by\s+)?[\(\（\[\【]\s*(?:by\s+)?@[A-Za-z0-9_]+\s*[\)\）\]\】]"#
    )
    private static let standaloneHandleRegex = try! NSRegularExpression(
        pattern: #"(?i)(?<![A-Za-z0-9_])(?:(?:[-–—|·/]\s*)?(?:by\s+)?)?@[A-Za-z0-9_]+"#
    )
    private static let multiSpaceRegex = try! NSRegularExpression(pattern: #"\s{2,}"#)
    private static let danglingEdgeCharacters = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "-–—|·/:："))

    private static func stripTelegramHandles(_ text: String) -> String {
        var result = text
        for regex in [bracketedHandleRegex, standaloneHandleRegex] {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: " ")
        }
        guard result != text else { return text }
        let range = NSRange(result.startIndex..<result.endIndex, in: result)
        result = multiSpaceRegex.stringByReplacingMatches(in: result, range: range, withTemplate: " ")
        return result.trimmingCharacters(in: danglingEdgeCharacters)
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.shortcutHintDismissed = defaults.bool(forKey: Key.shortcutHintDismissed)
        self.showDockIcon = defaults.object(forKey: Key.showDockIcon) as? Bool ?? true
        self.anchorToInput = defaults.object(forKey: Key.anchorToInput) as? Bool ?? true
        self.hideRegionUnavailable = defaults.object(forKey: Key.hideRegionUnavailable) as? Bool ?? true
        self.restrictedRegionDemoMode = defaults.object(forKey: Key.restrictedRegionDemoMode) as? Bool ?? false
        self.appearance = AppearanceMode(rawValue: defaults.string(forKey: Key.appearance) ?? "") ?? .system
        self.language = LanguageMode(rawValue: defaults.string(forKey: Key.language) ?? "") ?? .system
        OutputDefaultsV0_1_0ToV0_1_2.migrate(defaults)
        self.copyPreset = Self.loadOutput(defaults, Key.copyPreset, animated: false)
        self.copyAnimatedPreset = Self.loadOutput(defaults, Key.copyPreset, animated: true)
        self.sharePreset = Self.loadOutput(defaults, Key.sharePreset, animated: false)
        self.shareAnimatedPreset = Self.loadOutput(defaults, Key.sharePreset, animated: true)
        self.dragPreset = Self.loadOutput(defaults, Key.dragPreset, animated: false)
        self.dragAnimatedPreset = Self.loadOutput(defaults, Key.dragPreset, animated: true)
        self.gifSizeLimitEnabled = defaults.object(forKey: Key.gifSizeLimitEnabled) as? Bool ?? true
        let storedGifMiB = defaults.object(forKey: Key.gifSizeLimitMiB) as? Int ?? Self.defaultGifSizeLimitMiB
        self.gifSizeLimitMiB = min(Self.gifSizeLimitRange.upperBound, max(Self.gifSizeLimitRange.lowerBound, storedGifMiB))
        let storedSize = defaults.object(forKey: Key.tileSize) as? Double
        self.tileSize = min(
            Self.tileSizeRange.upperBound,
            max(Self.tileSizeRange.lowerBound, storedSize.map { CGFloat($0) } ?? Self.defaultTileSize)
        )
    }

    /// Applies to the running app. The language is read at render time, so no
    /// relaunch is involved: the published change re-renders every window.
    func apply() {
        NSApp.appearance = appearance.appearance
        L10n.language = language.resolved
    }

    private func persist() {
        defaults.set(appearance.rawValue, forKey: Key.appearance)
        defaults.set(language.rawValue, forKey: Key.language)
        for (key, still, animated) in [(Key.copyPreset, copyPreset, copyAnimatedPreset), (Key.sharePreset, sharePreset, shareAnimatedPreset), (Key.dragPreset, dragPreset, dragAnimatedPreset)] {
            defaults.set(StickerExport.storageKey(still), forKey: Self.outputKey(key, animated: false))
            defaults.set(StickerExport.storageKey(animated), forKey: Self.outputKey(key, animated: true))
        }
        defaults.set(Double(tileSize), forKey: Key.tileSize)
    }

    private static func outputKey(_ legacyKey: String, animated: Bool) -> String {
        "\(legacyKey).\(animated ? "animated" : "static")"
    }

    private static func loadOutput(_ defaults: UserDefaults, _ key: String, animated: Bool) -> ExportPreset {
        StickerExport.preset(storageKey: defaults.string(forKey: outputKey(key, animated: animated)), animated: animated) ?? .bestCompatibility
    }

    /// One transition from the initial release's preference shape to 0.1.2.
    /// Each destination key is written independently, making interrupted and
    /// repeated migration safe. Legacy keys remain intact; no downgrade promise.
    @MainActor private enum OutputDefaultsV0_1_0ToV0_1_2 {
        static func migrate(_ defaults: UserDefaults) {
            for key in [Key.copyPreset, Key.sharePreset, Key.dragPreset] {
                let old = defaults.string(forKey: key)
                for animated in [false, true] {
                    let destination = outputKey(key, animated: animated)
                    guard defaults.object(forKey: destination) == nil else { continue }
                    let preset: ExportPreset
                    if old == "original" { preset = .original }
                    else if old == "whiteBackground" || old == "smallJpeg" {
                        preset = animated ? .original : (old == "whiteBackground" ? .whiteBackground : .smallJpeg)
                    } else { preset = .bestCompatibility }
                    defaults.set(StickerExport.storageKey(preset), forKey: destination)
                }
            }
        }
    }
}
