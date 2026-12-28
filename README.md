# MinifyDock

A small macOS menu bar app that minimizes an app’s windows when you click its Dock icon.

## Features

- **Single click** or **double click** mode
- Click a minimized app’s Dock icon to restore it
- Handles full-screen windows: exits full screen, minimizes, and returns to full screen on restore
- Works with tap to click

## Requirements

- Apple’s Command Line Tools: `xcode-select --install`
- Accessibility permission

## Install

1. Download and open `MinifyDock.dmg` and drag **MinifyDock** into **Applications**.
2. Open TapDrag and allow it under **Privacy & Security > System & App Protection Override**, click **Allow System & App Protection Override** in the bottom left corner and press **OK** to everything, then open it again. If it isn’t listed, click **+** and add it from `~/Applications`.
3. If clicks have no effect, quit MinifyDock and open it again.
4. Optional: add it under **General > Login Items** to start it at login.

After rebuilding, remove MinifyDock from the Accessibility list and add it again.

## Usage

Click **⤓** in the menu bar:

| Menu item | Action |
| --- | --- |
| Enabled | Turns MinifyDock on or off |
| Single click | Clicking the active app’s Dock icon minimizes it |
| Double click | Double-clicking an app’s Dock icon minimizes it |
| Quit MinifyDock | Closes the app |

To start it at login, add it under **System Settings → General → Login Items**.

## Limitations

- The app is not notarized. On another Mac, you may need to allow it under **Privacy & Security → Open Anyway**.
- Apps or games with custom window or full-screen handling may not respond.

## Uninstall

Quit MinifyDock from the menu bar, remove it from **Login Items** and **System & App Protection Override**, and delete it from Applications.
