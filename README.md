# Tapo Bar

A native macOS menu-bar app for controlling a TP-Link Tapo light bulb over your local network. Built for personal use with the Tapo L535E, using SwiftUI, AppKit, and a small Python helper powered by `python-kasa`.

Although the L535E supports Matter, this app uses Tapo’s local protocol, not Matter. No separate smart-home hub or re-pairing is required, and an existing Tapo or Google Home setup can stay in place.

<img src="assets/screenshot.png" alt="Tapo Bar showing brightness, white temperature, color controls, and saved presets" width="342">

## Features

- Power toggle and brightness control.
- White-temperature slider with warm, neutral, and cool shortcuts.
- Hue, saturation, and color swatches.
- Named presets that capture the bulb’s current power, brightness, and white temperature or color.
- Right-click the menu-bar icon to apply a saved preset; left-click for full controls.
- Local device discovery, optional manual IP address, and bulb selection.
- Tapo credentials stored in macOS Keychain.

Controls are shown according to the capabilities reported by the device. Other compatible bulbs may work but have not been verified.

## Requirements

- Apple Silicon Mac. The build script currently targets `arm64` only.
- macOS 13 or newer as the build target. Development has been on macOS 15.8.2 with Xcode 15.4.
- Xcode or the Xcode Command Line Tools with Swift and the macOS SDK.
- `uv` installed and available on your `PATH`.
- A bulb already configured in Tapo and reachable on the Mac’s local network.
- The Tapo account email and password associated with the bulb.

The initial build requires internet access to download Python and its dependencies.

## Build and run

From the project directory:

```sh
bash build.sh
open 'build/Tapo Bar.app'
```

The build script downloads a uv-managed Python 3.11 runtime if needed, copies the runtime into the app, installs `python-kasa`, compiles the native interface, and ad-hoc signs the resulting app.

The app runs in the menu bar, not the Dock. It is a local development build, not a notarized distribution.

## Connect a bulb

1. Click the lightbulb icon in the menu bar.
2. Enter your Tapo email and password in the app.
3. Optionally enter the bulb’s local IP address to connect directly instead of using broadcast discovery.
4. Click **Save & connect**.

Allow local-network access if macOS asks. Credentials are saved only after a compatible bulb is found successfully.

For later discovery using saved credentials, open the gear menu and click **Discover** without entering the password again. Use **Forget saved credentials** to remove the app’s Keychain entry.

### Troubleshooting

- Keep the Mac and bulb on the same reachable local network. Guest-network isolation, VLAN rules, or VPN routing can prevent discovery and control.
- If discovery fails, find the bulb’s IP address in Tapo or your router and enter it manually.
- If authentication fails, verify the Tapo account credentials. If available, check **Tapo → Tapo Lab → Third-Party Compatibility**.
- Device firmware and authentication changes can affect compatibility with `python-kasa`.
- If the bulb’s address changes, discover it again. A DHCP reservation can keep its address stable.

## Presets

1. Set the bulb to the lighting you want.
2. Enter a name under **Presets** and click **Save current**.
3. Click a preset in the controls, or right-click the menu-bar icon and select it.

Saving reads the actual bulb state before creating the preset. Presets retain power, brightness, and the active white-temperature or color settings. They are stored on the Mac, not on the bulb, and apply to the selected bulb. Use the trash button to delete a preset.

## Privacy and credentials

- The app stores the Tapo email and password in macOS Keychain, not in source files or app preferences.
- Credentials are passed to the Python helper through a standard-input pipe, not command-line arguments.
- The helper authenticates directly with devices on the local network. The app does not implement a Tapo cloud-control path or analytics.
- The selected bulb IP address and named presets are stored in local macOS preferences.
- `build/`, `.venv/`, and Python caches are excluded from Git. Do not include local credentials, preference exports, or diagnostic captures in public contributions.

This is a personal-use project, not an official TP-Link application or a guarantee of compatibility with every firmware version.

## Development

The native app lives in `Sources/TapoBar.swift`. It launches the JSON-over-stdin helper in `helper/bulb.py` for discovery, state reads, and control operations. Each request opens and closes its device connections.

Create a development Python environment and run the helper tests:

```sh
uv venv --python 3.11 .venv
uv pip install --python .venv/bin/python -r requirements.txt
.venv/bin/python -m unittest discover -s helper -v
```

The helper tests use mocked devices and do not require credentials or change a real bulb. They cover request validation, controls, preset restoration, partial discovery failures, sanitized errors, and connection cleanup.

Re-run `bash build.sh` after source changes, then quit and reopen the app to use the new build. The script pins `python-kasa`; transitive dependencies are not currently locked.
