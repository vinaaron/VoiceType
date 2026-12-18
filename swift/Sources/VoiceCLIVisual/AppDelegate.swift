import AppKit
import Carbon
import SwiftUI
import ServiceManagement

/// Owns the HUD window, the long-lived daemon subscription, and the
/// global hotkey. Replaces Raycast as the entry point.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var hud: HUDWindow!
    private var client: DaemonClient!
    private var hotkey: HotKey!
    private var statusItem: NSStatusItem!
    private var resolvedHotkey: HotkeyConfig.Resolved!
    private let viewModel = HUDViewModel()
    private var pressTarget: NSRunningApplication?
    private var pasteTarget: NSRunningApplication?

    func applicationDidFinishLaunching(_ notification: Notification) {
        hud = HUDWindow(viewModel: viewModel)

        client = DaemonClient(viewModel: viewModel) { [weak self] event in
            DispatchQueue.main.async {
                guard let self else { return }
                switch event {
                case .recordingStarted:
                    self.hud.show(near: NSEvent.mouseLocation)
                case .recordingEnded, .sessionFailed:
                    self.hud.hideAfter(delay: 0.4)
                case .transcript(let text, let enter):
                    self.hud.hideAfter(delay: 0.4)
                    self.paste(text, enter: enter)
                case .toggled(let state):
                    if state == "recording" { self.pasteTarget = self.pressTarget }
                case .level, .transcribing, .subscribed:
                    break
                }
            }
        }
        client.start()

        let trusted = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        appLog("Accessibility trusted=\(trusted)")

        // Make sure the daemon is up at startup, so the first hotkey
        // press doesn't pay full cold-start. (The daemon idle-reapers
        // models internally if unused for 30 min; the process itself
        // stays alive.)
        DaemonLauncher.ensureRunning()

        // Resolve the hotkey from ~/.voice-cli/config.yaml (falls back
        // to ⌃⌥V if unset). To change, edit `swift_hotkey:` in that file
        // and restart this app — no rebuild needed.
        let resolved = HotkeyConfig.load()
        hotkey = HotKey(keyCode: resolved.keyCode, modifiers: resolved.modifiers)
        hotkey.onPressed = { [weak self] in
            self?.handleHotkey()
        }
        if !hotkey.register() {
            appLog("failed to register hotkey \(resolved.display)")
        } else {
            appLog("\(resolved.display) registered")
        }
        self.resolvedHotkey = resolved

        // Menu bar status item — gives a way to quit, toggle login item,
        // and verify the app is running. Since LSUIElement=true we have
        // no Dock icon, so this is the only visible affordance.
        installStatusItem()
    }

    private func handleHotkey() {
        pressTarget = NSWorkspace.shared.frontmostApplication
        appLog("hotkey pressed, frontmost=\(pressTarget?.bundleIdentifier ?? "none")")
        DaemonLauncher.ensureRunning()
        client.sendToggle(ensureDaemon: DaemonLauncher.ensureRunning)
    }

    private func paste(_ text: String, enter: Bool) {
        let target = pasteTarget?.bundleIdentifier ?? "frontmost"
        guard AXIsProcessTrusted() else {
            if !text.isEmpty {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            appLog("paste skipped, Accessibility not granted; \(text.count) chars left on the clipboard")
            return
        }
        var delay = 0.0
        if let app = pasteTarget, !app.isActive {
            appLog("activating \(target) for paste: \(app.activate())")
            delay = 0.15
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            if !text.isEmpty {
                let pasteboard = NSPasteboard.general
                let saved = pasteboard.pasteboardItems?.map { item in
                    let copy = NSPasteboardItem()
                    for type in item.types {
                        if let data = item.data(forType: type) { copy.setData(data, forType: type) }
                    }
                    return copy
                }
                pasteboard.clearContents()
                pasteboard.setString(text, forType: .string)
                let ours = pasteboard.changeCount
                Self.postKey(CGKeyCode(kVK_ANSI_V), flags: .maskCommand)
                // WHY: the target reads the pasteboard after the key event; restoring sooner pastes the old contents.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    guard pasteboard.changeCount == ours, let saved else { return }
                    pasteboard.clearContents()
                    pasteboard.writeObjects(saved)
                }
            }
            if enter {
                DispatchQueue.main.asyncAfter(deadline: .now() + (text.isEmpty ? 0 : 0.35)) {
                    Self.postKey(CGKeyCode(kVK_Return), flags: [])
                }
            }
            appLog("pasted \(text.count) chars enter=\(enter) into \(target)")
        }
    }

    // WHY: explicit flags, because the hotkey's Control and Option may still be held when the transcript lands.
    private static func postKey(_ key: CGKeyCode, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        DaemonLauncher.stop()
    }

    private func installStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let label = resolvedHotkey?.display ?? "⌃⌥V"
        if let button = statusItem.button {
            button.title = "🎤"
            button.toolTip = "VoiceCLI — \(label) to dictate"
        }
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Voice CLI is listening for \(label)",
                                action: nil, keyEquivalent: ""))
        menu.addItem(.separator())
        let loginItem = NSMenuItem(title: "Open at Login",
                                   action: #selector(toggleLoginItem(_:)),
                                   keyEquivalent: "")
        loginItem.target = self
        loginItem.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        menu.addItem(loginItem)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit", action: #selector(NSApp.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
        statusItem.menu = menu
    }

    @objc private func toggleLoginItem(_ sender: NSMenuItem) {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
                sender.state = .off
            } else {
                try service.register()
                sender.state = .on
            }
        } catch {
            appLog("SMAppService toggle failed: \(error)")
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
