// VibePADAppMain.swift
// VibePAD V5 — Entry Point, Menu Bar PeaceIconAnimator (#43 Spring Coil + Occlusion Pause),
// Global Hotkey (⌥⇧V), Right-Click Menu (Keyboard Mode + Per-Device Bluetooth Sync),
// Finder .vibepad Document Open (#81), and Signal-Safe Shutdown.

import AppKit
import Carbon.HIToolbox
import Foundation
import QuartzCore
import SwiftUI

// MARK: - Animated Peace-Sign Menu Bar Icon (#43 Spring Coil + Full-Screen Occlusion Pause)

@MainActor
final class PeaceIconAnimator {
    private weak var button: NSStatusBarButton?
    private var timer: DispatchSourceTimer?

    private var targetEnergy: Double = 0
    private var smoothEnergy: Double = 0
    private var targetRiser: Double = 0
    private var smoothRiser: Double = 0
    private var targetBloom: Double = 0
    private var smoothBloom: Double = 0
    private var phase: Double = 0
    private var isActiveVisual: Bool = true
    private var isDimPaused: Bool = false

    private lazy var staticActiveImage: NSImage = renderPeace(dx: 0, dy: 0, tilt: 0, scale: 1.0, alpha: 1.0)
    private lazy var staticPausedImage: NSImage = renderPeace(dx: 0, dy: 0, tilt: 0, scale: 1.0, alpha: 0.56)
    private lazy var staticOffImage: NSImage    = renderPeace(dx: 0, dy: 0, tilt: 0, scale: 1.0, alpha: 0.36)

    init(button: NSStatusBarButton?) {
        self.button = button
        button?.image = staticActiveImage
    }

    func stop() {
        stopTimer()
    }

    func update(energy: Float, riserTension: Float = 0, dropBloom: Float = 0, enabled: Bool, sleepingOrPaused: Bool) {
        isActiveVisual = enabled
        isDimPaused = sleepingOrPaused

        if button?.image == nil {
            applyStaticImage()
        }

        // Section 3.0.B #4: Pause 22x18 CoreGraphics icon rasterization completely when the menu bar
        // is occluded in full-screen movies or games (0 WindowServer composites/sec!).
        if let win = button?.window, !win.occlusionState.contains(.visible) {
            stopTimer()
            return
        }

        let clamped = (enabled && !sleepingOrPaused) ? Double(max(0, min(1, energy))) : 0.0
        targetEnergy = clamped
        targetRiser = (enabled && !sleepingOrPaused) ? Double(max(0, min(1, riserTension))) : 0.0
        targetBloom = (enabled && !sleepingOrPaused) ? Double(max(0, min(1, dropBloom))) : 0.0

        if clamped > 0.015 || targetRiser > 0.15 || targetBloom > 0.15 {
            ensureTimerRunning()
        } else if timer == nil {
            applyStaticImage()
        }
    }

    private func ensureTimerRunning() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(flags: [], queue: .main)
        t.schedule(deadline: .now(), repeating: .milliseconds(33), leeway: .milliseconds(4))
        t.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.step()
            }
        }
        timer = t
        t.resume()
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
    }

    private func applyStaticImage() {
        if !isActiveVisual {
            button?.image = staticOffImage
        } else if isDimPaused {
            button?.image = staticPausedImage
        } else {
            button?.image = staticActiveImage
        }
    }

    private func step() {
        if let win = button?.window, !win.occlusionState.contains(.visible) {
            stopTimer()
            return
        }

        let dt = 0.033
        let coeff = targetEnergy > smoothEnergy ? 0.42 : 0.16
        smoothEnergy += (targetEnergy - smoothEnergy) * coeff
        smoothRiser += (targetRiser - smoothRiser) * 0.20
        smoothBloom += (targetBloom - smoothBloom) * 0.35

        if targetEnergy <= 0.01 && smoothEnergy < 0.012 && smoothRiser < 0.04 && smoothBloom < 0.04 {
            smoothEnergy = 0
            smoothRiser = 0
            smoothBloom = 0
            phase = 0
            stopTimer()
            applyStaticImage()
            return
        }

        phase += dt * (26.0 + smoothEnergy * 24.0 + smoothRiser * 14.0)
        let amp = smoothEnergy
        let dx = sin(phase) * (0.32 + amp * 1.05)
        let dy = cos(phase * 1.37) * (0.16 + amp * 0.46)
        let tilt = sin(phase * 0.71) * (0.04 + amp * 0.13)

        // #43 Riser "Spring Coil" inward pull (-9% coil) -> crisp Drop-Bloom outward pop (+12%)!
        let coilScale = 1.0 - smoothRiser * 0.09 + smoothBloom * 0.12 + amp * 0.048
        button?.image = renderPeace(dx: dx, dy: dy, tilt: tilt, scale: coilScale, alpha: 1.0)
    }

    private func renderPeace(dx: Double, dy: Double, tilt: Double, scale: Double, alpha: CGFloat) -> NSImage {
        let size = NSSize(width: 22, height: 18)
        let img = NSImage(size: size, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.saveGState()

            ctx.translateBy(x: rect.midX + CGFloat(dx), y: rect.midY + CGFloat(dy))
            ctx.rotate(by: CGFloat(tilt))
            ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))

            let r: CGFloat = 6.2
            let diag: CGFloat = r * 0.70710678

            ctx.setStrokeColor(NSColor.black.withAlphaComponent(alpha).cgColor)
            ctx.setLineWidth(1.5)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            ctx.addEllipse(in: CGRect(x: -r, y: -r, width: r * 2, height: r * 2))
            ctx.move(to: CGPoint(x: 0, y: r))
            ctx.addLine(to: CGPoint(x: 0, y: -r))
            ctx.move(to: CGPoint(x: 0, y: 0))
            ctx.addLine(to: CGPoint(x: -diag, y: -diag))
            ctx.move(to: CGPoint(x: 0, y: 0))
            ctx.addLine(to: CGPoint(x: diag, y: -diag))

            ctx.strokePath()
            ctx.restoreGState()
            return true
        }
        img.isTemplate = true
        return img
    }
}

// MARK: - Global Hotkey Manager (⌥⇧V via Carbon — Zero Accessibility Permission)

final class GlobalHotKey: @unchecked Sendable {
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private let onTrigger: @MainActor () -> Void

    init(keyCode: UInt32 = UInt32(kVK_ANSI_V),
         modifiers: UInt32 = UInt32(optionKey | shiftKey),
         onTrigger: @escaping @MainActor () -> Void) {
        self.onTrigger = onTrigger
        register(keyCode: keyCode, modifiers: modifiers)
    }

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let eventHandlerRef { RemoveEventHandler(eventHandlerRef) }
    }

    private func register(keyCode: UInt32, modifiers: UInt32) {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData -> OSStatus in
                guard let userData else { return noErr }
                let instance = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
                DispatchQueue.main.async {
                    instance.onTrigger()
                }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &eventHandlerRef
        )

        let hotKeyID = EventHotKeyID(signature: 0x56504144, id: 1) // 'VPAD'
        RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
    }
}

// MARK: - App Delegate, Signal Safety, .vibepad Open & Menu Bar Host

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {

    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var controller: VibeController!
    private var iconAnimator: PeaceIconAnimator!
    private var hotKey: GlobalHotKey?
    private var outsideClickMonitor: Any?
    private var sigTermSource: DispatchSourceSignal?
    private var sigIntSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        VibeFonts.registerBundledFonts()
        NSApp.setActivationPolicy(.accessory)
        if let appIcon = Bundle.main.image(forResource: "AppIcon") {
            NSApp.applicationIconImage = appIcon
        }

        controller = VibeController()
        installEmergencySignalHandlers()

        // 1. Menu Bar Status Item with Animated Peace-Sign Vector Icon (#43)
        statusItem = NSStatusBar.system.statusItem(withLength: 26)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(handleStatusBarClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "VibePAD \(kVibePADVersionTag) — acoustics you can feel (⌥⇧V)"
        }

        iconAnimator = PeaceIconAnimator(button: statusItem.button)
        iconAnimator.update(
            energy: 0,
            enabled: controller.anyEngineEnabled,
            sleepingOrPaused: controller.isPausedByAutomation && !controller.shouldRunKeyboardLighting
        )

        controller.onMenuBarPulse = { [weak self] level, riser, bloom, enabled, sleepingOrPaused in
            self?.iconAnimator.update(
                energy: level,
                riserTension: riser,
                dropBloom: bloom,
                enabled: enabled,
                sleepingOrPaused: sleepingOrPaused
            )
        }

        controller.onRequestDismissPopover = { [weak self] in
            self?.closePopover()
        }

        controller.onRequestOpenPopoverToSection = { [weak self] section in
            guard let self, let button = self.statusItem.button else { return }
            self.controller.activeSection = section
            self.openPopover(anchor: button)
        }

        // 2. VP-5 Stable Auto-Sizing Popover (screen-safe maxHeight, zero top-header clipping)
        let rootView = VibePopoverView(
            controller: controller,
            onThemeChange: { [weak self] theme in
                self?.applyPopoverAppearance(for: theme)
            },
            onQuit: { [weak self] in
                self?.quitApp()
            }
        )

        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = .preferredContentSize

        popover = NSPopover()
        popover.contentViewController = hosting
        popover.behavior = controller.hasCompletedFirstTimeSetup ? .transient : .applicationDefined
        popover.animates = true
        popover.delegate = self

        controller.onFirstTimeSetupCompleted = { [weak self] in
            guard let self else { return }
            self.popover.behavior = .transient
            if self.popover.isShown {
                self.installOutsideMonitor()
            }
        }

        let initialTheme = AppTheme.fromStored(UserDefaults.standard.string(forKey: VibeDefaultsKeys.theme))
        applyPopoverAppearance(for: initialTheme)

        // 3. Global Hotkey: ⌥⇧V (Option + Shift + V)
        hotKey = GlobalHotKey { [weak self] in
            self?.controller.toggleEnabled(withFeedback: true)
        }

        // 4. First-Time Setup Auto-Open (fresh installs only; migrated V4 users skip cleanly)
        if !controller.hasCompletedFirstTimeSetup {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, !self.controller.hasCompletedFirstTimeSetup, let button = self.statusItem.button else { return }
                self.openPopover(anchor: button)
            }
        }
    }

    /// #81 Handles Finder Double-Click on `.vibepad` preset files!
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.pathExtension.lowercased() == "vibepad" {
            controller?.importStudioRigFromFileURL(url, openStudioTab: true)
            break
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        removeOutsideMonitor()
        sigTermSource?.cancel()
        sigIntSource?.cancel()
        iconAnimator?.stop()
        controller?.shutdown()
    }

    private func installEmergencySignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.iconAnimator?.stop()
                self?.controller?.shutdown()
                exit(0)
            }
        }
        term.resume()
        sigTermSource = term

        signal(SIGINT, SIG_IGN)
        let intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intr.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.iconAnimator?.stop()
                self?.controller?.shutdown()
                exit(0)
            }
        }
        intr.resume()
        sigIntSource = intr
    }

    private func applyPopoverAppearance(for theme: AppTheme) {
        guard let popover else { return }
        switch theme {
        case .blackWhite, .accent, .studioBlack:
            popover.appearance = NSAppearance(named: .darkAqua)
        case .clear, .liquidGlass:
            popover.appearance = nil
        }
        if let win = popover.contentViewController?.view.window {
            PopoverWindowStyler.applyChrome(to: win, theme: theme)
        }
    }

    // MARK: - Popover & Quick Right-Click Menu

    @objc private func handleStatusBarClick(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showQuickContextMenu(anchor: sender)
            return
        }
        togglePopover(anchor: sender)
    }

    private func openPopover(anchor: NSStatusBarButton) {
        guard !popover.isShown else { return }
        controller.setPopoverVisible(true)
        popover.behavior = controller.hasCompletedFirstTimeSetup ? .transient : .applicationDefined
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        if let win = popover.contentViewController?.view.window {
            let activeTheme = AppTheme.fromStored(UserDefaults.standard.string(forKey: VibeDefaultsKeys.theme))
            PopoverWindowStyler.applyChrome(to: win, theme: activeTheme)
            win.makeKey()
        }
        if controller.hasCompletedFirstTimeSetup {
            installOutsideMonitor()
        }
    }

    private func togglePopover(anchor: NSStatusBarButton) {
        if popover.isShown { closePopover() } else { openPopover(anchor: anchor) }
    }

    private func closePopover() {
        popover.performClose(nil)
        controller.setPopoverVisible(false)
        removeOutsideMonitor()
    }

    func popoverDidClose(_ notification: Notification) {
        controller.setPopoverVisible(false)
        removeOutsideMonitor()
    }

    private func installOutsideMonitor() {
        removeOutsideMonitor()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, self.popover.isShown else { return }
            self.closePopover()
        }
    }

    private func removeOutsideMonitor() {
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
    }

    private func showQuickContextMenu(anchor: NSStatusBarButton) {
        closePopover()
        controller.refreshBluetoothSyncStatus()
        let menu = NSMenu()

        let toggleTitle = controller.isDrawMode
            ? "Exit Draw Mode  (⌥⇧V)"
            : (controller.isEnabled ? "Turn Off Vibe Haptics  (⌥⇧V)" : "Turn On Vibe Haptics  (⌥⇧V)")
        let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(menuToggle), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)

        let kbItem = NSMenuItem(
            title: controller.keyboardLightEnabled ? "Turn Off Vibe Light" : "Turn On Vibe Light",
            action: #selector(menuToggleKeyboardLighting),
            keyEquivalent: ""
        )
        kbItem.target = self
        menu.addItem(kbItem)

        // V5: Keyboard Mode Submenu (all 6 modes)
        let kbModeItem = NSMenuItem(title: "Keyboard Mode", action: nil, keyEquivalent: "")
        let kbSubmenu = NSMenu()
        for mode in KeyboardLightMode.allCases {
            let mi = NSMenuItem(title: mode.title, action: #selector(menuSelectKeyboardMode(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = mode.rawValue
            mi.state = (controller.activeStudioRigID == nil && controller.keyboardLightMode == mode) ? .on : .off
            kbSubmenu.addItem(mi)
        }
        kbModeItem.submenu = kbSubmenu
        menu.addItem(kbModeItem)

        // V5: Per-Device Bluetooth Sync Submenu (-50ms...+100ms in 10 ms steps)
        let btTitle = controller.isBluetoothOutput
            ? "Bluetooth Sync (+\(controller.activeBluetoothDelayMs) ms)"
            : "Bluetooth Sync (Wired)"
        let btMenuItem = NSMenuItem(title: btTitle, action: nil, keyEquivalent: "")
        let btSubmenu = NSMenu()
        for offset in stride(from: -50, through: 100, by: 10) {
            let label = offset == 0 ? "Auto (0 ms)" : (offset > 0 ? "+\(offset) ms" : "\(offset) ms")
            let oi = NSMenuItem(title: label, action: #selector(menuSelectBluetoothOffset(_:)), keyEquivalent: "")
            oi.target = self
            oi.tag = offset
            oi.state = (controller.bluetoothOffsetMs == offset) ? .on : .off
            btSubmenu.addItem(oi)
        }
        btMenuItem.submenu = btSubmenu
        menu.addItem(btMenuItem)

        menu.addItem(.separator())

        let drawItem = NSMenuItem(title: "Draw Mode (\(controller.drawTexture.title))", action: #selector(menuToggleDraw), keyEquivalent: "")
        drawItem.target = self
        drawItem.state = controller.isDrawMode ? .on : .off
        menu.addItem(drawItem)

        let textureMenuItem = NSMenuItem(title: "Draw Texture", action: nil, keyEquivalent: "")
        let textureSubmenu = NSMenu()
        for tex in DrawTexture.allCases {
            let ti = NSMenuItem(title: tex.title, action: #selector(menuSelectDrawTexture(_:)), keyEquivalent: "")
            ti.target = self
            ti.representedObject = tex.rawValue
            ti.state = (controller.drawTexture == tex) ? .on : .off
            textureSubmenu.addItem(ti)
        }
        textureMenuItem.submenu = textureSubmenu
        menu.addItem(textureMenuItem)

        menu.addItem(.separator())

        for preset in FeelPreset.allCases {
            let item = NSMenuItem(title: preset.title, action: #selector(menuSelectPreset(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = preset.rawValue
            item.state = (!controller.isDrawMode && controller.activeStudioRigID == nil && controller.preset == preset) ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let updateItem = NSMenuItem(title: "Check for Updates...", action: #selector(menuCheckForUpdates), keyEquivalent: "")
        updateItem.target = self
        menu.addItem(updateItem)

        let quitItem = NSMenuItem(title: "Quit VibePAD \(kVibePADVersionTag)", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        anchor.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func menuToggle() {
        controller.toggleEnabled(withFeedback: true)
    }

    @objc private func menuToggleKeyboardLighting() {
        controller.toggleKeyboardLighting()
    }

    @objc private func menuSelectKeyboardMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = KeyboardLightMode(rawValue: raw) else { return }
        controller.selectKeyboardLightMode(mode)
    }

    @objc private func menuSelectBluetoothOffset(_ sender: NSMenuItem) {
        controller.setBluetoothOffsetMs(sender.tag)
    }

    @objc private func menuToggleDraw() {
        controller.toggleDrawMode()
    }

    @objc private func menuSelectDrawTexture(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let tex = DrawTexture(rawValue: raw) else { return }
        controller.selectDrawTexture(tex)
    }

    @objc private func menuSelectPreset(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let chosen = FeelPreset(rawValue: raw) else { return }
        if controller.isDrawMode { controller.isDrawMode = false }
        controller.selectPreset(chosen)
    }

    @objc private func menuCheckForUpdates() {
        if let button = statusItem.button {
            openPopover(anchor: button)
        }
        controller.checkForUpdates()
    }

    @objc private func quitApp() {
        iconAnimator?.stop()
        controller.shutdown()
        NSApp.terminate(nil)
    }
}

// MARK: - App Entry Point

@main
struct VibePADMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
