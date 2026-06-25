# Clipboardy

A `Win+V`-style clipboard history for macOS. Press <kbd>⌘</kbd><kbd>⇧</kbd><kbd>V</kbd>, pick a previous clip, paste it.

Single-file Swift app, no external dependencies, ~400 lines.

## Features

- Remembers the last **20** things you copied (configurable, max 50).
- Global hotkey <kbd>⌘</kbd><kbd>⇧</kbd><kbd>V</kbd> to open the popup from anywhere.
- Live search across history.
- Menu-bar icon as a manual fallback if the hotkey ever fails.
- History persists across restarts (JSON in Application Support).
- Runs as a background "accessory" — no Dock icon, no app switcher clutter.
- Native SwiftUI + AppKit. No webview, no Electron, no Tauri.

## Requirements

- macOS 13 (Ventura) or later
- Xcode 15+ / Swift 5.9+

## Build & run

```sh
swift build               # ~2 seconds on a clean machine
.build/debug/Clipboardy    # launches as a background process
```

Or just:

```sh
swift run
```

To stop the app, click the clipboard icon in the menu bar → **Quit Clipboardy**, or `pkill Clipboardy`.

## Usage

| Action | How |
|---|---|
| Open the popup | <kbd>⌘</kbd><kbd>⇧</kbd><kbd>V</kbd> — or click the menu-bar icon → **Show** |
| Pick a clip | Click it. It's now on your clipboard; paste with <kbd>⌘</kbd><kbd>V</kbd> |
| Search | Just start typing |
| Close the popup | <kbd>Esc</kbd>, or click anywhere outside it |
| Change max items / clear history | Click the ⚙ icon in the popup |
| Quit | Menu-bar icon → **Quit Clipboardy** |

## Where things live

- **Source**: `Sources/Clipboardy/main.swift` (everything is here — see the file header for a tour)
- **History**: `~/Library/Application Support/Clipboardy/history.json`
- **Build output**: `.build/`

## Why no `.app` bundle?

For a single-developer utility, `swift build` + a launchd plist (or just running it from the terminal) is enough. If you want a double-clickable app, wrap the binary in an `.app` and add an `Info.plist` with `LSUIElement = true`. Not needed for the app itself to work — `NSApp.setActivationPolicy(.accessory)` already handles the dock-icon suppression at runtime.

## Sharing it with someone else  / Deployment

Three options, easiest first.

### 1. Send them the source (best if they're a developer)

If your friend has Xcode installed:

```sh
git clone <your-repo> clipboardy
cd clipboardy
swift run
```

That's it. No packaging, no Gatekeeper drama.

### 2. Send them the compiled binary (one-friend distribution)

Build a release binary, zip it, send it (AirDrop, email, etc.):

```sh
swift build -c release
cd .build/release
zip Clipboardy.zip Clipboardy
```

On the receiving end, macOS will mark the binary as "quarantined" (came from outside). They have two ways to launch:

```sh
unzip Clipboardy.zip
xattr -d com.apple.quarantine Clipboardy   # strip the quarantine flag
./Clipboardy
```

Or right-click the binary → **Open** the first time (Gatekeeper shows a one-time confirmation dialog).

Fine for a friend. Don't post this to the internet — strangers will not trust an unsigned binary, and rightly so.

### 3. Real distribution: signed & notarized `.app` bundle

The only path that "just works" for arbitrary users on modern macOS. Roughly:

1. **Wrap the binary in an `.app` bundle.** A minimal Mac app is a folder named `Clipboardy.app/` with this layout:
   ```
   Clipboardy.app/
   └── Contents/
       ├── Info.plist
       └── MacOS/
           └── Clipboardy        # the swift build -c release binary
   ```
   The `Info.plist` needs at least:
   - `CFBundleIdentifier` (e.g. `com.yourname.clipboardy`)
   - `CFBundleExecutable = Clipboardy`
   - `CFBundlePackageType = APPL`
   - `LSUIElement = true`  (no Dock icon — matches our `.accessory` policy)
   - `LSMinimumSystemVersion = 13.0`

2. **Sign with a Developer ID certificate** (requires a $99/year Apple Developer membership):
   ```sh
   codesign --deep --force --options runtime \
       --sign "Developer ID Application: Your Name (TEAMID)" \
       Clipboardy.app
   ```

3. **Notarize** (Apple scans for malware, attaches a ticket):
   ```sh
   ditto -c -k --keepParent Clipboardy.app Clipboardy.zip
   xcrun notarytool submit Clipboardy.zip \
       --apple-id you@example.com --team-id TEAMID --password app-specific-pw \
       --wait
   xcrun stapler staple Clipboardy.app
   ```

4. **Ship** the `.app` (zip it or drop it in a `.dmg`). Users double-click, macOS verifies, app launches with no warnings.

This is an afternoon of work the first time and ~30 seconds per release after that (script it). Worth it if you're publishing; overkill for one friend.

## Roadmap / known gaps

- **No auto-paste after picking.** Picking a clip copies it; the user still has to ⌘V. Auto-paste would require the Accessibility permission. Intentionally deferred.
- **Text only.** Images, files, and rich text are ignored. Easy to add — `Watcher.tick()` would also check `NSPasteboard.PasteboardType.tiff` / `.fileURL`.
- **`Fn+V` hotkey** (the literal Windows `Win+V` analogue) needs a `CGEventTap` instead of Carbon and is not implemented. `⌘⇧V` is the convention used by every other Mac clipboard manager.
- **No app-bundle / signing / notarization.** Fine for personal use; needed for distribution.
