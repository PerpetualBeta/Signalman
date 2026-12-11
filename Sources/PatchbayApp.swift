import AppKit
import ServiceManagement
import SwiftUI

@main
struct PatchbayApp: App {
    private static let defaultWindowWidth: CGFloat = 420
    private static let defaultWindowHeight: CGFloat = 260

    @State private var engine = AudioEngine()

    var body: some Scene {
        // .window style, not the default .menu: the menu renders the content as a native
        // NSMenu, which flattens the row labels to plain text and cannot host a Slider.
        // The window style renders it as a popover with full SwiftUI, so the checkmark,
        // sample-rate detail, mute button and volume slider all draw.
        //
        // The bar icon follows the mute state: a slashed speaker when the current output
        // is muted, whatever set the mute (this app, the keyboard keys, Control Centre).
        MenuBarExtra {
            MenuContent(engine: engine)
        } label: {
            // Label closure, not the systemImage: parameter. Reading the observable
            // mute state through systemImage: prevented the status item from being
            // created at all (bisected 2026-12-11); the label closure updates live.
            Image(systemName: engine.isMuted ? "speaker.slash" : "speaker.wave.2")
        }
        .menuBarExtraStyle(.window)

        Window("Patchbay", id: SettingsView.windowID) {
            SettingsView(engine: engine)
        }
        .defaultSize(width: Self.defaultWindowWidth, height: Self.defaultWindowHeight)
        .windowToolbarStyle(.unified)
    }
}

// MARK: - Menu bar popover

struct MenuContent: View {
    private static let panelWidth: CGFloat = 280

    let engine: AudioEngine
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if engine.devices.isEmpty {
                Text("No output devices")
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                ForEach(engine.devices) { device in
                    Button {
                        engine.select(device.id)
                    } label: {
                        DeviceRow(device: device, isDefault: device.id == engine.defaultDeviceID)
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider().padding(.vertical, 5)

            VolumeRow(engine: engine)

            Divider().padding(.vertical, 5)

            // About is the estate-standard pane, vendored byte-identical from
            // JorvikKit. repoName points at the eventual public repo; the link is
            // dead until Patchbay is published, which is fine for a private v0.1.
            Button("About Patchbay") {
                JorvikAboutView.showWindow(appName: "Patchbay", repoName: "Patchbay")
            }

            HStack {
                Button("Settings…") {
                    openWindow(id: SettingsView.windowID)
                    NSApp.activate()
                }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(10)
        .frame(width: Self.panelWidth)
    }
}

/// One output device row: checkmark column, name, and the sample-rate / channel detail.
struct DeviceRow: View {
    let device: OutputDevice
    let isDefault: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark")
                .opacity(isDefault ? 1 : 0)
                .frame(width: 14)
                .accessibilityLabel(isDefault ? "Current output" : "")
            VStack(alignment: .leading, spacing: 1) {
                Text(device.name)
                if !device.detail.isEmpty {
                    Text(device.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isDefault ? Color.accentColor.opacity(0.18) : .clear))
        .contentShape(RoundedRectangle(cornerRadius: 6))
    }
}

/// Mute button and volume slider for the current device.
struct VolumeRow: View {
    let engine: AudioEngine

    var body: some View {
        HStack(spacing: 8) {
            Button {
                engine.setMuted(!engine.isMuted)
            } label: {
                Image(systemName: engine.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .frame(width: 16)
            }
            .buttonStyle(.borderless)
            .disabled(!engine.supportsMute)
            .help(engine.isMuted ? "Unmute" : "Mute")

            if let volume = engine.volume {
                Slider(
                    value: Binding(get: { volume }, set: { engine.setVolume($0) }),
                    in: 0...1)
            } else {
                Text("Volume not adjustable")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 2)
    }
}

// MARK: - Settings window

struct SettingsView: View {
    static let windowID = "settings"

    let engine: AudioEngine
    @State private var launchAtLogin = false

    var body: some View {
        Form {
            Section {
                Toggle("Open at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in
                        setLaunchAtLogin(on)
                    }
            } footer: {
                Text("Patchbay switches the Mac's default audio output. It never changes per-app volume or routing.")
                    .foregroundStyle(.secondary)
            }

            Section("Current state") {
                if let current = engine.devices.first(where: { $0.id == engine.defaultDeviceID }) {
                    LabeledContent("Output", value: current.name)
                    LabeledContent("Sample rate", value: current.sampleRateHz.map { OutputDevice.format($0) } ?? "Unknown")
                    LabeledContent("Channels", value: "\(current.channelCount)")
                } else {
                    Text("No output device selected").foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            pbLog("launch at login -> \(enabled)")
        } catch {
            pbLog("launch at login FAILED: \(error.localizedDescription)")
            // Snap the toggle back to reality if the service refused.
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }
}
