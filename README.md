# Signalman

A menu bar app that switches the Mac's default audio output. One click, no System Settings.

![The Signalman menu](assets/menu.png)

![Signalman settings](assets/settings.png)

- The menu lists every output device the system offers: built-in speakers, displays over HDMI or DisplayPort, USB devices, and AirPlay receivers.
- The current device carries a checkmark. Each row shows its sample rate and channel count.
- A mute button and volume slider control the current device. Dragging the slider while muted unmutes.
- The menu bar icon shows a slashed speaker whenever the current output is muted, from any source: this app, the keyboard keys, or Control Centre.
- Volume changes from the keyboard keys or elsewhere are reflected in the menu.
- An Output preference list in Settings ranks the outputs. When the selected output is unavailable — powered down, unplugged, asleep — Signalman switches to the highest-ranked connected device. A device that comes back does not yank the audio back; the choice stays until you make another.
- Use the pencil button beside a device in the Output preference list to rename it. The name is Signalman's own; the system keeps its hardware name.
- An About pane with version and source-code link, as in every Jorvik app.
- About, Settings… and Quit are standard menu items, arranged the way every Jorvik app arranges them, with ⌘, and ⌘Q.
- Signalman never touches per-app volume or routing. That needs a virtual audio driver, and this is not that app.

Requires macOS 14 or later. Universal binary (Apple silicon and Intel).

## Installation

Two formats on every release — both signed and notarised, pick whichever suits:

- **[Installer (`.pkg`)](https://github.com/PerpetualBeta/Signalman/releases/latest/download/Signalman.pkg)** — recommended for first-time installs. Double-click to run; macOS Installer places the app in `/Applications` without quarantine or App Translocation.
- **[Download (`.zip`)](https://github.com/PerpetualBeta/Signalman/releases/latest)** — unzip and drag `Signalman.app` to your Applications folder.

Or install it with [Homebrew](https://brew.sh):

    brew install --cask perpetualbeta/jorvik/signalman

## Building from source

Signalman is a Swift app with no dependencies beyond macOS system frameworks. No Xcode project is required.

The build is driven by the shared [`release.mk`](https://github.com/PerpetualBeta/jorvik-release) Make include, so `jorvik-release` has to be checked out **beside this repo** — the Makefile looks for it at `../jorvik-release/`. macOS ships GNU Make 3.81 as `make`, which is too old, so `gmake` comes from [Homebrew](https://brew.sh).

```bash
brew install make
git clone https://github.com/PerpetualBeta/jorvik-release.git
cd Signalman
gmake build
```

The build lands in `.build/Signalman.app`. macOS 27 destroys the menu bar icon of an app run from anywhere other than `/Applications`, so for daily use copy it there once.

## Settings

Open at login is offered in the Settings window and is off by default.

## Troubleshooting

Diagnostic logging is off by default. To turn it on:

    defaults write cc.jorviksoftware.Signalman debugLogging -bool YES

Lines are timestamped and appended to `~/Library/Logs/Signalman/signalman.log`. The log rotates at 4 MB and keeps one previous generation. To change the limit:

    defaults write cc.jorviksoftware.Signalman debugLogMaxBytes -int 20971520

To turn logging off:

    defaults delete cc.jorviksoftware.Signalman debugLogging
