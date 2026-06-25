//
//  Clipboardy — a Win+V-style clipboard history for macOS.
//
//  This whole app is one file on purpose: storage, watcher, hotkey, UI, and
//  entry point are tiny enough that splitting them into modules costs more
//  in scaffolding than it saves in clarity. If any section grows past
//  ~200 lines, that's the signal to split it out.
//
//  Architecture (top-to-bottom in this file):
//    1. History        — in-memory list + JSON persistence (Application Support).
//    2. Watcher        — polls NSPasteboard.changeCount on a Timer.
//    3. Hotkey         — Carbon RegisterEventHotKey wrapper (system-global).
//    4. PopupView      — SwiftUI list + search + settings pane.
//    5. PopupPanel     — borderless NSPanel that floats above other apps.
//    6. AppController  — wires everything; owns the status-bar menu item.
//    7. Entry point    — bootstraps NSApplication in `.accessory` mode.
//

import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

// MARK: - Constants

/// Default cap on the number of remembered clips, until the user changes it.
let kDefaultMax = 20

/// Upper bound the UI is allowed to set. Keeps the popup readable and the
/// JSON file small. Raise if you ever want more — nothing in the code cares.
let kHardCap = 50

/// How often we poll the pasteboard.
///
/// macOS has no public "pasteboard changed" notification, so polling is
/// the standard approach. 0.4s is fast enough that copy→hotkey feels instant
/// and slow enough to be invisible in Activity Monitor.
let kPollInterval: TimeInterval = 0.4

// MARK: - Storage

/// On-disk shape of the history. Kept deliberately small so a future schema
/// bump is cheap.
struct Persisted: Codable {
    var items: [String]
    var max: Int
}

/// The clipboard history model.
///
/// `@Published` properties drive the SwiftUI view; mutations from the
/// pasteboard watcher are funneled through `push(_:)` so the dedupe-and-truncate
/// invariant lives in one place.
///
/// Persistence: writes the whole file on every change. With a 50-item cap and
/// typical clip sizes that's microseconds — no need for a debounce.
/// ponytail: re-evaluate if someone starts copying multi-MB blobs.
final class History: ObservableObject {
    /// Most-recent first. Index 0 is the freshest clip.
    @Published var items: [String] = []

    /// User-configured cap. Clamped to `[1, kHardCap]` by `setMax`.
    @Published var max: Int = kDefaultMax

    /// `~/Library/Application Support/Clipboardy/history.json`. Created lazily
    /// on first read; the directory is mkdir-p'd here so `save()` never has
    /// to think about it.
    private let url: URL = {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first!.appending(path: "Clipboardy", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(
            at: base, withIntermediateDirectories: true)
        return base.appending(path: "history.json")
    }()

    /// Load the previous session's history if the file exists and parses;
    /// otherwise start empty with the default cap. Corrupt files are silently
    /// ignored — losing history isn't a data-integrity event worth surfacing.
    init() {
        if let data = try? Data(contentsOf: url),
           let p = try? JSONDecoder().decode(Persisted.self, from: data) {
            items = p.items
            max = p.max
        }
    }

    /// Add a new clip to the front of the history.
    ///
    /// Rules:
    ///   - Empty / whitespace-only clips are ignored (think accidental copy of
    ///     a blank selection).
    ///   - If the clip is identical to the current top, do nothing (avoids the
    ///     duplicate that fires when an app re-asserts the same selection).
    ///   - Otherwise dedupe across the whole list so picking an older clip
    ///     and re-copying it moves it to the top instead of creating a twin.
    func push(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if items.first == text { return }
        items.removeAll { $0 == text }
        items.insert(text, at: 0)
        if items.count > max { items.removeLast(items.count - max) }
        save()
    }

    /// Update the maximum number of clips to keep, clamping to the legal range
    /// and trimming any overflow immediately so the UI updates in one beat.
    func setMax(_ n: Int) {
        max = Swift.max(1, Swift.min(kHardCap, n))
        if items.count > max { items.removeLast(items.count - max) }
        save()
    }

    /// Wipe history. `max` is preserved.
    func clear() {
        items.removeAll()
        save()
    }

    /// Atomic write so a crash mid-encode can't truncate the file.
    private func save() {
        let p = Persisted(items: items, max: max)
        if let data = try? JSONEncoder().encode(p) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

// MARK: - Clipboard watcher

/// Polls `NSPasteboard.general` and forwards new text to `History`.
///
/// Uses `changeCount` (a monotonically-increasing counter that AppKit bumps on
/// every pasteboard mutation, including writes by other apps) so we only read
/// the actual content when something changed.
final class Watcher {
    /// Last `changeCount` we observed. Seeded at construction so the very
    /// first tick doesn't re-ingest whatever was on the pasteboard at launch.
    private var lastChange: Int

    /// Strongly held timer; releasing this stops polling.
    private var timer: Timer?

    private let history: History

    init(_ history: History) {
        self.history = history
        self.lastChange = NSPasteboard.general.changeCount
    }

    /// Start the polling loop on the main run loop.
    /// Must be called after `NSApp.run()` has begun (i.e. from `start()`).
    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: kPollInterval, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    /// One poll cycle: bail unless the pasteboard changed; otherwise grab the
    /// string flavor (we don't support images/files yet) and feed it in.
    private func tick() {
        let pb = NSPasteboard.general
        guard pb.changeCount != lastChange else { return }
        lastChange = pb.changeCount
        if let s = pb.string(forType: .string) {
            history.push(s)
        }
    }
}

// MARK: - Global hotkey (Carbon)

/// Thin wrapper around the legacy-but-rock-solid Carbon `RegisterEventHotKey`
/// API. We use Carbon (not `NSEvent.addGlobalMonitorForEvents`) because:
///   - It does not require Accessibility / Input Monitoring permission.
///   - It actually swallows the keypress, so the host app never sees ⌘⇧V.
///
/// Each instance owns one hotkey. The class-level `instances` dictionary lets
/// the single C event handler route incoming presses to the right callback.
final class Hotkey {
    /// Opaque Carbon ref returned by `RegisterEventHotKey`. Used to unregister
    /// on `deinit`.
    private var ref: EventHotKeyRef?

    /// What to do when the hotkey fires. Runs on the main thread because the
    /// Carbon event loop is bridged into NSApp's run loop.
    private let onPress: () -> Void

    /// One C handler is enough for every hotkey in the process — install once.
    private static var handlerInstalled = false

    /// id → instance, so the handler can dispatch.
    private static var instances: [UInt32: Hotkey] = [:]

    /// Source of fresh ids. Increment-only; no need to recycle.
    private static var nextID: UInt32 = 1

    /// Register a system-global hotkey.
    ///
    /// - Parameters:
    ///   - keyCode: a `kVK_…` virtual key code from `Carbon.HIToolbox`.
    ///   - modifiers: bitwise OR of `cmdKey`, `shiftKey`, `optionKey`, `controlKey`.
    ///   - onPress: invoked on the main thread each time the combo fires.
    init(keyCode: UInt32, modifiers: UInt32, onPress: @escaping () -> Void) {
        self.onPress = onPress
        Self.installHandlerIfNeeded()
        let id = Self.nextID
        Self.nextID += 1
        Self.instances[id] = self

        // The signature is a four-char-code "CLBP" — purely cosmetic, Carbon
        // only requires uniqueness if you register multiple hotkeys with the
        // same id.
        let hotKeyID = EventHotKeyID(signature: 0x434C4250 /* "CLBP" */, id: id)
        let status = RegisterEventHotKey(keyCode, modifiers, hotKeyID,
                                         GetApplicationEventTarget(), 0, &ref)
        if status != noErr {
            // Most likely cause: another app already grabbed the combo, or
            // a system service (e.g. "Paste and Match Style" overridden globally).
            NSLog("Clipboardy: RegisterEventHotKey failed: \(status) — likely another app owns this combo")
        } else {
            NSLog("Clipboardy: hotkey registered (id=\(id))")
        }
    }

    deinit {
        if let r = ref { UnregisterEventHotKey(r) }
    }

    /// Install the single shared C handler. Idempotent.
    /// The handler runs on the main thread (Carbon bridges into NSRunLoop).
    private static func installHandlerIfNeeded() {
        guard !handlerInstalled else { return }
        handlerInstalled = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hkID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject),
                              EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hkID)
            Hotkey.instances[hkID.id]?.onPress()
            return noErr
        }, 1, &spec, nil, nil)
    }
}

// MARK: - UI

/// The popup's SwiftUI root. Two modes:
///   - **List**: search box on top, scrollable clip list below.
///   - **Settings**: max-items stepper + clear button.
///
/// State lives here for simplicity; the only model dependency is `History`.
struct PopupView: View {
    @ObservedObject var history: History

    /// Live search query (case-insensitive substring match).
    @State private var query: String = ""

    /// Toggles between list and settings pane.
    @State private var showSettings: Bool = false

    /// Called with the clip text when the user clicks an item.
    var onPick: (String) -> Void

    /// Filtered (offset, text) pairs preserving the original index so paste
    /// callbacks work without a separate id type. Offset is unused right now
    /// but kept because `ForEach` likes a stable, hashable key.
    var filtered: [(Int, String)] {
        let q = query.lowercased()
        return history.items.enumerated()
            .filter { q.isEmpty || $0.element.lowercased().contains(q) }
            .map { ($0.offset, $0.element) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("Search clips…", text: $query)
                    .textFieldStyle(.plain)
                    .padding(6)
                    .background(.white.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                Button(action: { showSettings.toggle() }) {
                    Image(systemName: "gear")
                }
                .buttonStyle(.borderless)
            }
            .padding(10)
            Divider().opacity(0.2)

            if showSettings {
                settings
            } else {
                list
            }
        }
        .frame(width: 380, height: 520)
        .background(.ultraThinMaterial)
        .preferredColorScheme(.dark)
    }

    /// Scrollable list of clips.
    var list: some View {
        ScrollView {
            LazyVStack(spacing: 2) {
                if filtered.isEmpty {
                    Text(history.items.isEmpty ? "No clips yet — copy something." : "No matches.")
                        .foregroundStyle(.secondary)
                        .padding(.top, 40)
                } else {
                    ForEach(filtered, id: \.0) { _, text in
                        Button(action: { onPick(text) }) {
                            // Truncate giant clips so a 500KB paste doesn't
                            // murder the layout. Full text is still in the
                            // tooltip via `.help`.
                            Text(text.count > 200 ? String(text.prefix(200)) + "…" : text)
                                .font(.system(.caption, design: .monospaced))
                                .lineLimit(3)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                                .background(.white.opacity(0.001)) // makes the whole row clickable
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(text)
                    }
                }
            }
            .padding(4)
        }
    }

    /// Settings pane.
    var settings: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Max items")
                Spacer()
                Stepper(value: Binding(
                    get: { history.max },
                    set: { history.setMax($0) }
                ), in: 1...kHardCap) {
                    Text("\(history.max)").monospacedDigit()
                }
                .labelsHidden()
                Text("\(history.max)").monospacedDigit().frame(width: 28, alignment: .trailing)
            }
            Button("Clear history", role: .destructive) { history.clear() }
            Spacer()
            Text("Hotkey: ⌘⇧V · Esc to close")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
        }
        .padding(16)
    }
}

// MARK: - Window

/// A borderless, floating, non-activating panel.
///
/// Non-activating means showing the panel does NOT change the app that owns
/// the keyboard focus — which is what we want so the user can pick a clip
/// and immediately ⌘V back into their previous app.
///
/// `hidesOnDeactivate = true` is what makes the popup vanish when the user
/// clicks somewhere else.
final class PopupPanel: NSPanel {
    init(view: NSView) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 520),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        contentView = view
        isFloatingPanel = true
        level = .floating
        backgroundColor = .clear  // lets `.ultraThinMaterial` show through.
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = true
        isReleasedWhenClosed = false
        // `.transient` ensures the panel doesn't show up in Mission Control
        // or app switchers, behaving like the popover it is.
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    }

    /// Borderless windows need this to receive keyboard input (search box,
    /// Esc key, etc.).
    override var canBecomeKey: Bool { true }
}

// MARK: - App

/// Tiny Obj-C bridge so menu items (which need `@objc` targets) can call back
/// into our Swift controller without us having to subclass `NSApp` or use
/// strings everywhere.
final class StatusActions: NSObject {
    static let shared = StatusActions()
    weak var controller: AppController?
    @objc func show() { controller?.toggle() }
}

/// Owns every long-lived object in the app and wires them together.
final class AppController {
    let history = History()
    let watcher: Watcher
    var hotkey: Hotkey?
    var panel: PopupPanel?

    /// Held strongly because `NSStatusBar` only keeps a weak reference; dropping
    /// it would make the menu-bar icon disappear.
    var statusItem: NSStatusItem?

    init() {
        watcher = Watcher(history)
    }

    /// Called from `applicationDidFinishLaunching`. Order matters:
    ///   1. `.accessory` policy first so we never flash a dock icon.
    ///   2. Wire the obj-c bridge before installing the status menu.
    ///   3. Start the watcher so we start collecting clips immediately.
    ///   4. Register the hotkey.
    ///   5. Build the panel (lazily presented).
    ///   6. Install the menu-bar item — the user's safety net if the hotkey
    ///      ever fails to register.
    func start() {
        NSApp.setActivationPolicy(.accessory)
        StatusActions.shared.controller = self
        watcher.start()

        let cmd = UInt32(cmdKey)
        let shift = UInt32(shiftKey)
        hotkey = Hotkey(keyCode: UInt32(kVK_ANSI_V), modifiers: cmd | shift) { [weak self] in
            // Hop to main even though Carbon already runs us there — defensive
            // against future refactors that might move event delivery.
            DispatchQueue.main.async { self?.toggle() }
        }

        let host = NSHostingView(rootView: PopupView(history: history) { [weak self] text in
            self?.pick(text)
        })
        panel = PopupPanel(view: host)

        // Status-bar item: a tiny clipboard icon in the top-right of the screen.
        // Contains a Show entry (manual fallback for the hotkey) and Quit.
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "doc.on.clipboard",
                                   accessibilityDescription: "Clipboardy")
        }
        let menu = NSMenu()
        let showItem = NSMenuItem(title: "Show (⌘⇧V)",
                                  action: #selector(StatusActions.show),
                                  keyEquivalent: "")
        showItem.target = StatusActions.shared
        menu.addItem(showItem)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Clipboardy",
                     action: #selector(NSApp.terminate(_:)),
                     keyEquivalent: "q")
        item.menu = menu
        statusItem = item
        NSLog("Clipboardy: status item installed")
    }

    /// Show the panel if hidden, hide it if visible.
    ///
    /// We re-center on every show because the user may have changed displays
    /// or rotated to a different screen geometry since last time. Position is
    /// slightly above center because that's where eyes land naturally and it
    /// leaves room for the dock.
    func toggle() {
        guard let panel else { return }
        if panel.isVisible { panel.orderOut(nil); return }
        if let screen = NSScreen.main {
            let r = screen.visibleFrame
            let w = panel.frame.width, h = panel.frame.height
            panel.setFrameOrigin(NSPoint(
                x: r.midX - w / 2,
                y: r.midY - h / 2 + r.height * 0.15
            ))
        }
        // `ignoringOtherApps: true` is needed for the non-activating panel to
        // come to the foreground when triggered from a global hotkey.
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    /// User picked a clip: copy it back to the system clipboard and dismiss
    /// the panel. The actual paste is up to the user (⌘V) — auto-paste would
    /// require Accessibility permission, which we deliberately don't request
    /// in v1.
    func pick(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        panel?.orderOut(nil)
    }
}

// MARK: - Entry point

/// Standard AppKit bootstrap. We don't use `@main` because top-level code in
/// `main.swift` is conventional for AppKit binaries and avoids the
/// `@MainActor` ceremony that `@main` triggers under Swift 6 strict concurrency.
let app = NSApplication.shared
let controller = AppController()

/// Minimal delegate that only exists to forward `applicationDidFinishLaunching`
/// to our controller. Everything app-lifecycle-y lives in `AppController.start`.
class Delegate: NSObject, NSApplicationDelegate {
    let controller: AppController
    init(_ c: AppController) { self.controller = c }
    func applicationDidFinishLaunching(_ n: Notification) { controller.start() }
}

let delegate = Delegate(controller)
app.delegate = delegate

// Local key monitor — fires only while our app has key focus, i.e. when the
// popup is visible. Carbon hotkey covers the global case (open/close); this
// covers Esc-to-dismiss while the panel is the key window.
NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
    if event.keyCode == UInt16(kVK_Escape) {
        controller.panel?.orderOut(nil)
        return nil // swallow the event
    }
    return event
}

app.run()
