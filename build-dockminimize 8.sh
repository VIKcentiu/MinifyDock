#!/bin/bash
# Builds DockMinimize.app into ~/Applications
set -e
APP="$HOME/Applications/DockMinimize.app"
TMP="$(mktemp -d)"

cat > "$TMP/main.swift" <<'SWIFT'
import Cocoa
import ApplicationServices

func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success ? value : nil
}

// The running app whose Dock icon is at this screen point, if any
func dockApp(at p: CGPoint) -> NSRunningApplication? {
    var found: AXUIElement?
    let system = AXUIElementCreateSystemWide()
    guard AXUIElementCopyElementAtPosition(system, Float(p.x), Float(p.y), &found) == .success,
          let item = found,
          attr(item, kAXSubroleAttribute) as? String == "AXApplicationDockItem",
          let url = attr(item, kAXURLAttribute) as? URL else { return nil }
    let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
    let id = Bundle(url: url)?.bundleIdentifier
    // Match by location first, then by app ID (some apps run from a different path)
    return running.first { $0.bundleURL?.standardizedFileURL.path == url.standardizedFileURL.path }
        ?? running.first { id != nil && $0.bundleIdentifier == id }
}

// The app plus its helper processes (Steam's windows may belong to "Steam Helper")
func family(of app: NSRunningApplication) -> [NSRunningApplication] {
    return NSWorkspace.shared.runningApplications.filter { other in
        if other.processIdentifier == app.processIdentifier { return true }
        if let id = app.bundleIdentifier, let o = other.bundleIdentifier,
           o.lowercased().hasPrefix(id.lowercased() + ".") { return true }
        if let name = app.localizedName, let o = other.localizedName,
           o.hasPrefix(name + " Helper") { return true }
        return false
    }
}

func windows(of app: NSRunningApplication) -> [AXUIElement] {
    // Ignore invisible helper windows and panels
    return family(of: app).flatMap { ownWindows(of: $0) }.filter {
        attr($0, kAXSubroleAttribute) as? String == "AXStandardWindow"
            || attr($0, kAXMinimizeButtonAttribute) != nil
            || isMinimized($0) || isFullScreen($0)
    }
}

// Is a normal window of this app really on screen right now?
func isOnScreen(_ app: NSRunningApplication) -> Bool {
    let pids = Set(family(of: app).map { $0.processIdentifier })
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                          kCGNullWindowID) as? [[String: Any]] ?? []
    return list.contains { info in
        guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid),
              info[kCGWindowLayer as String] as? Int == 0,
              let box = info[kCGWindowBounds as String] as? [String: CGFloat] else { return false }
        return (box["Width"] ?? 0) > 100 && (box["Height"] ?? 0) > 100
    }
}

func ownWindows(of app: NSRunningApplication) -> [AXUIElement] {
    let el = AXUIElementCreateApplication(app.processIdentifier)
    // Asks Electron apps such as Discord to expose their windows fully
    AXUIElementSetAttributeValue(el, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    return attr(el, kAXWindowsAttribute) as? [AXUIElement] ?? []
}

func isMinimized(_ w: AXUIElement) -> Bool {
    attr(w, kAXMinimizedAttribute) as? Bool ?? false
}

func set(_ w: AXUIElement, _ name: String, _ on: Bool) {
    AXUIElementSetAttributeValue(w, name as CFString, (on ? kCFBooleanTrue : kCFBooleanFalse)!)
}

func isFullScreen(_ w: AXUIElement) -> Bool {
    attr(w, "AXFullScreen") as? Bool ?? false
}

// Windows to put back into full screen when restored
var wasFullScreen: [AXUIElement] = []

// Windows this app minimized and has not restored yet
var minimizedByUs: [AXUIElement] = []

func isOurs(_ w: AXUIElement) -> Bool {
    minimizedByUs.contains { CFEqual($0, w) }
}

// The exit animation takes a moment, so keep trying until the window minimizes
func minimizeAfterFullScreen(_ w: AXUIElement, tries: Int = 16) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
        guard isOurs(w) else { return }   // restored in the meantime
        if !isFullScreen(w) { set(w, kAXMinimizedAttribute, true) }
        if !isMinimized(w) && tries > 1 { minimizeAfterFullScreen(w, tries: tries - 1) }
    }
}

func setMinimized(_ list: [AXUIElement], _ on: Bool) {
    for w in list {
        minimizedByUs.removeAll { CFEqual($0, w) }
        if on { minimizedByUs.append(w) }
        if on && isFullScreen(w) {
            wasFullScreen.append(w)
            set(w, "AXFullScreen", false)
            minimizeAfterFullScreen(w)
            continue
        }
        set(w, kAXMinimizedAttribute, on)
        if on {
            // If that was ignored, press the window's own yellow button
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                if isOurs(w), !isMinimized(w), let b = attr(w, kAXMinimizeButtonAttribute) {
                    AXUIElementPerformAction(b as! AXUIElement, kAXPressAction as CFString)
                }
            }
        }
        if !on, let i = wasFullScreen.firstIndex(where: { CFEqual($0, w) }) {
            wasFullScreen.remove(at: i)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { set(w, "AXFullScreen", true) }
        }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var restoredFirst: pid_t?
    var pending: (app: NSRunningApplication, point: CGPoint, time: Date, minimize: Bool)?
    let defaults = UserDefaults.standard
    var enabled: Bool { !defaults.bool(forKey: "disabled") }
    var doubleMode: Bool { defaults.bool(forKey: "double") }

    func applicationDidFinishLaunching(_ note: Notification) {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "⤓"
        buildMenu()

        // Don't let an unresponsive app stall clicks for long
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.3)
        startTap()
    }

    var tap: CFMachPort?

    // Sees each click BEFORE the Dock does (needed for tap to click), then passes it on unchanged
    func startTap() {
        let mask = CGEventMask(1 << CGEventType.leftMouseDown.rawValue)
                 | CGEventMask(1 << CGEventType.leftMouseUp.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, ref in
            let me = Unmanaged<AppDelegate>.fromOpaque(ref!).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let t = me.tap { CGEvent.tapEnable(tap: t, enable: true) }
            } else if let e = NSEvent(cgEvent: event) {
                me.handle(e)
            }
            return Unmanaged.passUnretained(event)
        }
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                options: .defaultTap, eventsOfInterest: mask, callback: callback,
                                userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let t = tap else {   // permission not granted yet: try again shortly
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.startTap() }
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, t, 0), .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
    }

    func handle(_ e: NSEvent) {
        guard enabled, let point = e.cgEvent?.location else { return }
        if e.type == .leftMouseDown {
            pending = nil
            let mods: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
            guard e.modifierFlags.intersection(mods).isEmpty, let app = dockApp(at: point) else { return }
            let hasOpen = windows(of: app).contains { !isMinimized($0) }
            let showing = hasOpen && isOnScreen(app)
            if doubleMode {
                let willRestore = !hasOpen || windows(of: app).contains { isOurs($0) && isMinimized($0) }
                if e.clickCount == 1 {
                    // Remember if this click restores, so the second one can't undo it
                    restoredFirst = willRestore ? app.processIdentifier : nil
                    if willRestore { pending = (app, point, Date(), false) }
                } else if e.clickCount == 2 && showing && restoredFirst != app.processIdentifier {
                    pending = (app, point, Date(), true)
                }
            } else {
                let restoreOurs = windows(of: app).contains { isOurs($0) && isMinimized($0) }
                let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
                let front = family(of: app).contains { $0.processIdentifier == frontPID }
                // Front app with windows: minimize. All minimized: restore.
                if restoreOurs || !hasOpen { pending = (app, point, Date(), false) }
                else if front && showing && e.clickCount == 1 { pending = (app, point, Date(), true) }
            }
        } else if let p = pending {
            pending = nil
            // Ignore drags and long presses
            guard hypot(point.x - p.point.x, point.y - p.point.y) < 6,
                  Date().timeIntervalSince(p.time) < 0.5 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                setMinimized(windows(of: p.app), p.minimize)
            }
        }
    }

    func buildMenu() {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, _ on: Bool) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.state = on ? .on : .off
        }
        add("Enabled", #selector(toggle), enabled)
        menu.addItem(.separator())
        add("Single click", #selector(useSingle), !doubleMode)
        add("Double click", #selector(useDouble), doubleMode)
        menu.addItem(.separator())
        add("Quit", #selector(quit), false)
        statusItem.menu = menu
    }

    @objc func toggle() { defaults.set(enabled, forKey: "disabled"); buildMenu() }
    @objc func useSingle() { defaults.set(false, forKey: "double"); buildMenu() }
    @objc func useDouble() { defaults.set(true, forKey: "double"); buildMenu() }
    @objc func quit() { NSApp.terminate(nil) }
}

// Only one copy may run: quit if another is already open
let mine = NSRunningApplication.current
if let id = Bundle.main.bundleIdentifier,
   NSRunningApplication.runningApplications(withBundleIdentifier: id)
       .contains(where: { $0.processIdentifier != mine.processIdentifier }) {
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
SWIFT

mkdir -p "$APP/Contents/MacOS"
swiftc -O "$TMP/main.swift" -o "$APP/Contents/MacOS/DockMinimize"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.dockminimize</string>
  <key>CFBundleName</key><string>DockMinimize</string>
  <key>CFBundleExecutable</key><string>DockMinimize</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST

codesign --force --sign - "$APP"
rm -rf "$TMP"
echo "Built $APP"
STAGE="$(mktemp -d)"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname DockMinimize -srcfolder "$STAGE" -ov -format UDZO "$HOME/Desktop/DockMinimize.dmg"
rm -rf "$STAGE"
echo "Created DockMinimize.dmg on your Desktop"
pkill -x DockMinimize || true
sleep 1
open "$APP"
