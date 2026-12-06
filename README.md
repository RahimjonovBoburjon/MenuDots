# MenuDots

[![Build](https://github.com/RahimjonovBoburjon/MenuDots/actions/workflows/build.yml/badge.svg)](https://github.com/RahimjonovBoburjon/MenuDots/actions/workflows/build.yml)
![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

A small, free menu bar manager for macOS. MenuDots hides the menu bar icons you don't
need behind a **•••** button. It also brings back the icons that macOS drops behind the
MacBook notch.

When a menu bar is too full, macOS hides whatever doesn't fit behind the notch, and you
can't see or click those icons. MenuDots lists every hidden icon in a small panel under
the menu bar. Click one and its menu opens, as if you had clicked the icon itself.

## Features

- **Hide any icon** behind •••, and choose which ones with a ⌘-drag.
- **Reach icons lost behind the notch**, or off the edge of a crowded menu bar.
- **Open an icon's menu in place.** The menu opens where it always does and the mouse
  pointer doesn't move.
- **Real icons in the panel**, captured from the menu bar. This is optional and needs
  Screen Recording; without it the panel shows app icons.
- **Opens at login.** You can turn this off from the menu.
- **Universal app** for Apple Silicon and Intel.
- **No network access and no analytics.** It's about 1,500 lines of Swift with no
  dependencies.

## Requirements

- macOS 14 Sonoma or later.
- Developed and tested on macOS 26 Tahoe.

## Install

### One command (recommended)

```sh
curl -fsSL https://raw.githubusercontent.com/RahimjonovBoburjon/MenuDots/main/install.sh | bash
```

This downloads the latest release, installs it to `/Applications` and starts MenuDots. It
doesn't need `sudo`, and you don't get a Gatekeeper warning.

### With the GitHub CLI

This also works while the repository is private, for anyone with access to it:

```sh
gh repo clone RahimjonovBoburjon/MenuDots && ./MenuDots/install.sh
```

### Download manually

1. Download `MenuDots.zip` from the [latest release](https://github.com/RahimjonovBoburjon/MenuDots/releases/latest).
2. Unzip it and move `MenuDots.app` to your Applications folder.
3. MenuDots is not notarized by Apple, because notarization needs a paid developer
   account. So macOS blocks the first launch. To allow it, run:
   ```sh
   xattr -dr com.apple.quarantine /Applications/MenuDots.app
   ```
   Or open it once, then go to **System Settings › Privacy & Security** and click
   **Open Anyway**.

### Build from source

You need the Xcode Command Line Tools (`xcode-select --install`). Full Xcode isn't
needed.

```sh
git clone https://github.com/RahimjonovBoburjon/MenuDots.git
cd MenuDots
./build.sh install
```

| Command | What it does |
| --- | --- |
| `./build.sh` | Builds `build/MenuDots.app` for this Mac. |
| `./build.sh install` | Builds, installs to `/Applications` and launches. |
| `./build.sh release` | Builds a universal app and zips it to `build/MenuDots.zip`. |

## First launch

MenuDots needs one permission, and a second one is optional:

1. **Accessibility (required).** This lets MenuDots find, open and move menu bar icons.
   macOS asks for it on first launch. Turn MenuDots on in **System Settings › Privacy &
   Security › Accessibility**. MenuDots notices the change by itself, so there's no need
   to restart it.
2. **Screen Recording (optional).** This shows the real menu bar icons in the panel.
   MenuDots asks the first time you open the panel. You can also turn it on later with
   right-click **•••** › **Show Real Icons (Screen Recording)…**. macOS may ask you to
   quit and reopen MenuDots afterwards.

   With this permission, MenuDots captures only the menu bar icons, and nothing else on
   your screen. It keeps them on your Mac in `~/Library/Caches/local.menudots/icons`.

## Usage

| Action | What happens |
| --- | --- |
| Click **•••** | Opens the panel with the hidden icons. |
| Click an icon in the panel | Opens that icon's menu. |
| Option-click **•••** | Starts or ends **Arrange** mode. |
| Right-click **•••** | Opens the settings menu. |

### Choosing what to hide

1. Option-click **•••**, or right-click it and choose **Arrange Icons**. A crossed-out
   eye appears in the menu bar.
2. Hold **⌘** and drag icons to either side of it:
   - Icons **left of the eye** are hidden behind •••.
   - Icons **right of the eye** always stay visible.
3. Option-click **•••** again when you're done.

### Settings (right-click •••)

- **Show Only the Picked Icon (moves the pointer).** By default, opening an icon briefly
  brings back all the hidden icons while its menu is open. With this option on, MenuDots
  instead moves only the picked icon next to •••, and moves it back afterwards. It does
  this with a ⌘-drag, so the mouse pointer moves.
- **Arrange Icons:** the same as Option-clicking •••.
- **Refresh Icons:** captures the panel icons again.
- **Open at Login.**
- **Quit MenuDots.**

## How it works

- **Hiding.** MenuDots adds two items to the menu bar: **•••**, and an invisible separator
  just to its left. While icons are hidden, the separator is 5,000 pt wide, which pushes
  every icon to its left off the screen.
- **The panel.** Clicking ••• finds the hidden icons through the Accessibility API and
  shows them in the panel.
- **Opening an icon.** Picking an icon narrows the separator for a moment, so the hidden
  icons come back on screen. MenuDots then presses the icon through Accessibility, and
  its menu opens in its usual place. When the menu closes, the separator widens again.
- **When there's still no room.** If an icon has no room on any screen even then, as can
  happen behind the notch on a full menu bar, MenuDots ⌘-drags it next to •••. It opens
  the menu there and drags the icon back afterwards.
- **Real icons.** macOS can't capture windows that are off screen. So MenuDots captures
  each icon while it is on screen (while arranging or opening an icon) and caches it.

| File | Contents |
| --- | --- |
| `Sources/main.swift` | The app, the panel, and finding the menu bar icons |
| `Sources/Mover.swift` | Moving an icon with a synthetic ⌘-drag |
| `Sources/IconStore.swift` | Capturing and caching the real icons |
| `Tools/make_icon.swift` | Draws the app icon at build time |

## Updating

Run the install command again.

Because MenuDots is ad-hoc signed and not notarized, macOS treats each new version as a
different app. The installer clears the old permission entries, so allow Accessibility
(and Screen Recording, if you use it) again when macOS asks.

## Uninstall

First turn off **Open at Login** (right-click **•••**). Then run:

```sh
pkill -x MenuDots
rm -rf /Applications/MenuDots.app ~/Library/Caches/local.menudots
tccutil reset Accessibility local.menudots
tccutil reset ScreenCapture local.menudots
defaults delete local.menudots
```

## Known limitations

- **Not notarized.** Each update needs the permissions granted again (see
  [Updating](#updating)).
- **Little testing so far.** It has been tested mostly on macOS 26 Tahoe. Reports from
  other macOS versions and from notched MacBooks are very welcome.
- **Synthetic input and a private API.** **Show Only the Picked Icon** and the
  "still no room" fallback post synthetic ⌘-drag events. They also use a private
  CoreGraphics call to hide the pointer while it jumps.

## Releasing

1. Bump `CFBundleShortVersionString` and `CFBundleVersion` in `Info.plist`.
2. Tag the version and push the tag:
   ```sh
   git tag v1.1 && git push origin v1.1
   ```

GitHub Actions then builds the universal app and publishes a release with `MenuDots.zip`.
The install command always installs the latest release.

## License

[MIT](LICENSE)
