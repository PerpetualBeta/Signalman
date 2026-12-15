import AppKit
import CoreAudio
import Sparkle
import SwiftUI

/// Entry point. The shell is AppKit, not SwiftUI's MenuBarExtra: real menu items
/// for About, Settings and Quit, and native checkmarks on the device rows, are
/// what the macOS guidelines and every other Jorvik app do. SwiftUI still draws
/// the settings pane content, hosted by JorvikSettingsView.
@main
enum SignalmanMain {
    static func main() {
        let app = NSApplication.shared
        app.delegate = AppDelegate.shared
        app.run()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    static let shared = AppDelegate()

    static let appName = "Signalman"

    let engine = AudioEngine()
    private var statusItem: NSStatusItem!

    // Sparkle. The controller is lazy, so it must be touched at launch or the
    // updater never starts (the estate's recorded trap).
    private let sparkleUserDriverDelegate = JorvikUserDriverDelegate()
    private lazy var sparkleUpdater = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: nil,
        userDriverDelegate: sparkleUserDriverDelegate
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        migrateLegacyDefaults()

        // An accessory app has no menu bar drawn, but AppKit routes key
        // equivalents (Command+Q and friends) through one.
        JorvikApplicationMenu.install()
        // REQUIRED: `sparkleUpdater` is lazy; without this line Sparkle's
        // updater never starts.
        _ = sparkleUpdater

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // Keeps the item where the user pinned it across launches.
        statusItem.autosaveName = "SignalmanStatusItem"
        statusItem.button?.image = Self.barIcon(muted: engine.isMuted)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        engine.onStateChange = { [weak self] in
            self?.statusItem.button?.image = Self.barIcon(muted: self?.engine.isMuted ?? false)
        }
        sigLog("Signalman started; \(engine.devices.count) output devices")
    }

    /// The bar icon follows the mute state, from any source. Template images so
    /// the system tints them for light and dark menu bars.
    private static func barIcon(muted: Bool) -> NSImage? {
        let image = NSImage(systemSymbolName: muted ? "speaker.slash" : "speaker.wave.2",
                            accessibilityDescription: Self.appName)
        image?.isTemplate = true
        return image
    }

    /// One-time carry-over for installs from the pre-release dev build, which
    /// ran under the bundle id `local.signalman`. Copies the output-preference
    /// ranking and the device aliases into the new domain when the new domain
    /// is still empty, so a rename never costs the user their setup. The old
    /// domain is left in place; nothing reads it again.
    private func migrateLegacyDefaults() {
        let legacy = UserDefaults(suiteName: "local.signalman")
        guard let legacy else { return }
        let standard = UserDefaults.standard
        if standard.stringArray(forKey: "outputPriority") == nil,
           let priority = legacy.stringArray(forKey: "outputPriority") {
            standard.set(priority, forKey: "outputPriority")
        }
        if standard.dictionary(forKey: "deviceAliases") == nil,
           let aliases = legacy.dictionary(forKey: "deviceAliases") as? [String: String] {
            standard.set(aliases, forKey: "deviceAliases")
        }
    }

    // MARK: - Menu

    /// Rebuild the whole menu each time it opens, so checkmarks, sample rates,
    /// volume and mute are exactly current. The estate-standard shape comes
    /// from JorvikMenuBuilder: About → devices → volume → Settings… → Quit.
    ///
    /// The items are created fresh here, never moved across menus: an NSMenuItem
    /// belongs to one menu, and copying finished items from a scratch menu
    /// leaves the live menu empty and nothing draws (measured 2026-12-11).
    func menuNeedsUpdate(_ menu: NSMenu) {
        sigLog("menuNeedsUpdate fired")
        let fresh = JorvikMenuBuilder.buildMenu(
            appName: Self.appName,
            aboutAction: #selector(showAbout),
            settingsAction: #selector(showSettings),
            target: self,
            actions: deviceActions())

        // The builder knows nothing about tags; the device rows carry their
        // Core Audio id in one. Layout: About, separator, then the actions.
        // The rows follow the user's output-preference ranking, not the
        // system's enumeration order.
        for (offset, device) in engine.orderedDevices.enumerated() {
            fresh.items[2 + offset].tag = Int(device.id)
        }

        menu.removeAllItems()
        for (index, item) in fresh.items.enumerated() {
            menu.addItem(Self.itemCopy(of: item))
            // Volume row after the devices, ahead of the builder's Settings separator.
            if !engine.devices.isEmpty && index == 1 + engine.devices.count {
                menu.addItem(NSMenuItem.separator())
                let volumeItem = NSMenuItem()
                volumeItem.view = Self.makeVolumeRow(engine: engine)
                menu.addItem(volumeItem)
            }
        }
        sigLog("menu now has \(menu.items.count) items")
    }

    /// A detached twin of `item`. NSMenuItem belongs to one menu, so the items
    /// the builder made cannot join the live menu directly.
    private static func itemCopy(of item: NSMenuItem) -> NSMenuItem {
        if item.isSeparatorItem { return NSMenuItem.separator() }
        let copy = NSMenuItem()
        copy.title = item.title
        copy.attributedTitle = item.attributedTitle
        copy.state = item.state
        copy.action = item.action
        copy.target = item.target
        copy.keyEquivalent = item.keyEquivalent
        copy.keyEquivalentModifierMask = item.keyEquivalentModifierMask
        copy.tag = item.tag
        copy.isEnabled = item.isEnabled
        return copy
    }

    private func deviceActions() -> [JorvikMenuBuilder.ActionItem] {
        var actions: [JorvikMenuBuilder.ActionItem] = []
        if engine.devices.isEmpty {
            // The builder only uses the selector when the item is enabled; a
            // disabled row never fires it.
            actions.append(JorvikMenuBuilder.ActionItem(
                title: "No output devices",
                action: #selector(selectDevice(_:)), target: self, isEnabled: false))
        }
        for device in engine.orderedDevices {
            actions.append(JorvikMenuBuilder.ActionItem(
                title: engine.displayName(device),
                action: #selector(selectDevice(_:)),
                target: self,
                state: device.id == engine.defaultDeviceID ? .on : .off,
                attributedTitle: Self.deviceTitle(device, displayName: engine.displayName(device))))
        }
        actions.append(JorvikMenuBuilder.ActionItem(
            title: "Check for Updates\u{2026}",
            action: #selector(checkForUpdates(_:)),
            target: self))
        return actions
    }

    /// A device row's two-line title: the name at menu font, the sample-rate and
    /// channel detail below it in the smaller secondary style.
    private static func deviceTitle(_ device: OutputDevice, displayName: String) -> NSAttributedString {
        let name = NSMutableAttributedString(string: displayName, attributes: [
            .font: NSFont.menuFont(ofSize: 0),
        ])
        guard !device.detail.isEmpty else { return name }
        let detail = NSMutableAttributedString(string: "\n\(device.detail)", attributes: [
            .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        // Pull the detail line up under the name; the default leading leaves a
        // gap that reads as a separate item.
        let style = NSMutableParagraphStyle()
        style.maximumLineHeight = round(NSFont.smallSystemFontSize * 1.35)
        detail.addAttribute(.paragraphStyle, value: style,
                            range: NSRange(location: 0, length: detail.length))
        name.append(detail)
        return name
    }

    /// Mute button plus volume slider, as one custom menu item. This is the one
    /// piece a native menu cannot express with standard items, and the reason
    /// the shell is AppKit at all: SwiftUI's MenuBarExtra cannot host a slider
    /// in a menu, and a menu cannot host SwiftUI content.
    private static func makeVolumeRow(engine: AudioEngine) -> NSView {
        let row = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 30))

        let mute = NSButton(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
        mute.isBordered = false
        mute.image = NSImage(systemSymbolName: engine.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                             accessibilityDescription: "Mute")
        mute.image?.isTemplate = true
        mute.target = AppDelegate.shared
        mute.action = #selector(toggleMute(_:))
        mute.isEnabled = engine.supportsMute

        let slider = NSSlider(frame: NSRect(x: 0, y: 0, width: 200, height: 20))
        slider.minValue = 0
        slider.maxValue = 1
        slider.doubleValue = engine.volume ?? 0
        slider.isEnabled = engine.volume != nil
        slider.target = AppDelegate.shared
        slider.action = #selector(setVolume(_:))
        slider.isContinuous = true

        let stack = NSStackView(views: [mute, slider])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(stack)
        // Leading inset lines the controls up under the menu item text.
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 17),
            stack.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -12),
            stack.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])
        return row
    }

    // MARK: - Actions

    @objc private func selectDevice(_ sender: NSMenuItem) {
        guard sender.tag != 0 else { return }
        sigLog("menu: select device tag \(sender.tag)")
        engine.select(AudioObjectID(sender.tag))
    }

    @objc private func toggleMute(_ sender: NSButton) {
        sigLog("menu: mute -> \(!engine.isMuted)")
        engine.setMuted(!engine.isMuted)
        sender.image = NSImage(systemSymbolName: engine.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                               accessibilityDescription: "Mute")
        sender.image?.isTemplate = true
    }

    @objc private func setVolume(_ sender: NSSlider) {
        engine.setVolume(sender.doubleValue)
    }

    @objc private func checkForUpdates(_ sender: Any?) {
        sigLog("menu: check for updates")
        sparkleUpdater.checkForUpdates(sender)
    }

    @objc private func showAbout() {
        sigLog("menu: about")
        JorvikAboutView.showWindow(
            appName: Self.appName,
            repoName: "signalman",
            productPage: "utilities/signalman"
        )
    }

    @objc private func showSettings() {
        sigLog("menu: settings")
        JorvikSettingsView.showWindow(appName: Self.appName) {
            CurrentStateSection(engine: AppDelegate.shared.engine)
            OutputPreferenceSection(engine: AppDelegate.shared.engine)
        }
    }
}

/// The settings pane's app-specific section. Launch at Login comes from the
/// estate shell (JorvikSettingsView), off by default like every other Jorvik app.
struct CurrentStateSection: View {
    let engine: AudioEngine

    var body: some View {
        Section {
            if let current = engine.devices.first(where: { $0.id == engine.defaultDeviceID }) {
                LabeledContent("Output", value: engine.displayName(current))
                LabeledContent("Sample rate", value: current.sampleRateHz.map { OutputDevice.format($0) } ?? "Unknown")
                LabeledContent("Channels", value: "\(current.channelCount)")
            } else {
                Text("No output device selected").foregroundStyle(.secondary)
            }
        } header: {
            Text("Current state")
        }
    }
}

/// The output-preference ranking. Rows in ranking order with up/down buttons;
/// the engine stores the order as device UIDs and reroutes to the highest
/// ranked connected device when the active one goes away.
struct OutputPreferenceSection: View {
    let engine: AudioEngine

    var body: some View {
        let ordered = engine.orderedDevices
        Section {
            if ordered.isEmpty {
                Text("No output devices").foregroundStyle(.secondary)
            } else {
                ForEach(Array(ordered.enumerated()), id: \.element.uid) { index, device in
                    HStack {
                        Text(engine.displayName(device))
                        Spacer()
                        Button {
                            Self.presentRenameDialog(for: device, engine: engine)
                        } label: {
                            Image(systemName: "square.and.pencil")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Rename \(engine.displayName(device))")
                        Button {
                            engine.moveDevice(device.uid, by: -1)
                        } label: {
                            Image(systemName: "chevron.up")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Move \(engine.displayName(device)) up")
                        .disabled(index == 0)
                        Button {
                            engine.moveDevice(device.uid, by: 1)
                        } label: {
                            Image(systemName: "chevron.down")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Move \(engine.displayName(device)) down")
                        .disabled(index == ordered.count - 1)
                    }
                }
            }
        } header: {
            Text("Output preference")
        } footer: {
            Text("When the selected output is unavailable, Signalman switches to the highest-ranked connected device.")
                .foregroundStyle(.secondary)
        }
    }

    /// The rename dialog. Prefilled with what Signalman currently shows, so
    /// clearing the field and confirming returns the system name; the explicit
    /// button does the same in one click when an alias exists.
    static func presentRenameDialog(for device: OutputDevice, engine: AudioEngine) {
        let alert = NSAlert()
        alert.messageText = "Rename \(engine.displayName(device))"
        alert.informativeText = "Only Signalman shows this name. The system keeps its own."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 22))
        field.stringValue = engine.displayName(device)
        field.selectText(nil)
        alert.accessoryView = field
        // The first added button is the default and sits rightmost.
        alert.addButton(withTitle: "Rename")
        if engine.aliases[device.uid] != nil {
            alert.addButton(withTitle: "Use system name")
        }
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            engine.setAlias(device.uid, field.stringValue)
        case .alertSecondButtonReturn where engine.aliases[device.uid] != nil:
            engine.setAlias(device.uid, "")
        default:
            break
        }
    }
}