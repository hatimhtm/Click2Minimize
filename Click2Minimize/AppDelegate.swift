import Cocoa
import CoreGraphics
import SwiftUI
import ApplicationServices
import ServiceManagement
import Foundation
import os.log

private let log = Logger(subsystem: "com.idemfactor.Click2Minimize", category: "app")

/// Dock items we never act on — these have no useful "active windows" semantic.
private let ignoredDockItems: Set<String> = ["Launchpad", "Trash", "Downloads"]

@main // This indicates that this is the entry point of the application
struct Click2MinimizeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        MenuBarExtra {
            StatusText(delegate: appDelegate)
            Divider()
            Button(action: appDelegate.openPopupWindow, label: { Text("Settings") })
            Divider()
            
            // New button to open System Preferences for Accessibility
            Button(action: appDelegate.openAccessibilityPreferences, label: { Text("Accessibility Preferences") })

            // New button to open System Preferences for Automation
            Divider()

            Button(action: appDelegate.quitApp, label: { Text("Quit") })
        } label: {
            StatusIcon(delegate: appDelegate)
        }
    }

    init() {
        // Retrieve the current version and build number from Info.plist
        if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
           let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String {
            appDelegate.currentVersion = "\(version).\(build)" // Combine version and build number
        }
        appDelegate.checkForUpdates()
    }
}

/// Menu-bar icon: normal glyph when the tap is live, warning/pause glyph otherwise.
struct StatusIcon: View {
    @ObservedObject var delegate: AppDelegate
    var body: some View {
        switch delegate.status {
        case .active: Image("MenuBarIcon")
        case .paused: Image(systemName: "pause.circle")
        case .noPermission, .tapFailed: Image(systemName: "exclamationmark.triangle.fill")
        }
    }
}

struct StatusText: View {
    @ObservedObject var delegate: AppDelegate
    var body: some View { Text(delegate.status.rawValue) }
}

class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    enum Status: String {
        case active = "● Active"
        case paused = "○ Paused (disabled in Settings)"
        case noPermission = "⚠ Not working: Accessibility permission missing"
        case tapFailed = "⚠ Not working: event tap unavailable"
    }
    /// Cap on each accessibility call made inside the tap callback, so a hung
    /// target app cannot stall the callback long enough for macOS to disable the tap.
    static let axTimeout: Float = 0.5
    @Published var status: Status = .tapFailed
    private var statusTimer: Timer?
    var eventTap: CFMachPort?
    var mainWindow: NSWindow?
    private var isClickToMinimizeEnabled: Bool = {
        if UserDefaults.standard.object(forKey: "ClickToMinimizeEnabled") == nil {
            UserDefaults.standard.set(true, forKey: "ClickToMinimizeEnabled")
            return true
        }
        return UserDefaults.standard.bool(forKey: "ClickToMinimizeEnabled")
    }()
    var currentVersion: String = ""
     
    @objc func quitApp() {
        NSApplication.shared.terminate(self)
    }
    
    func openSettingsWindow() {
        if let window = mainWindow {
            window.makeKeyAndOrderFront(nil)
        } else {
            let contentView = ContentView()
            let hostingController = NSHostingController(rootView: contentView)
            let window = NSWindow(contentViewController: hostingController)
            window.title = "Version \(currentVersion)"
            window.styleMask = [.titled, .closable]
            window.center()
            window.makeKeyAndOrderFront(nil)
            self.mainWindow = window
        }
    }
    
    @objc func openPopupWindow() {
        openSettingsWindow()
        if let w = self.mainWindow {
            w.level = .floating // make it stay on top of others
        }
    }
    
    func applicationDidFinishLaunching(_ aNotification: Notification) {
        // Check for accessibility permissions
        if !isAccessibilityEnabled() {
            promptForAccessibilityPermission()
        }

        // Set the application to be an accessory application
        NSApplication.shared.setActivationPolicy(.accessory)

        // Register for ClickToHideStateChanged notifications
        NotificationCenter.default.addObserver(self, selector: #selector(updateClickToHideState(_:)), name: NSNotification.Name("ClickToHideStateChanged"), object: nil)

        if launchAtLoginEnabled {
            registerLoginItem()
        }
        log.info("Click2Minimize launched")

        // Watchdog: macOS can disable the tap (timeout, secure input) or the
        // permission can be granted/revoked after launch. Re-check every few
        // seconds, self-heal, and publish the state to the menu bar.
        refreshStatus()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.refreshStatus()
        }
    }

    /// Whether the user has opted in to launch-at-login. Default: false.
    /// Was unconditionally enabled in older builds; respect existing state.
    var launchAtLoginEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: "LaunchAtLoginEnabled") == nil { return false }
            return UserDefaults.standard.bool(forKey: "LaunchAtLoginEnabled")
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "LaunchAtLoginEnabled")
            do {
                if newValue {
                    if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
                } else {
                    if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
                }
            } catch {
                log.error("launch-at-login toggle failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func refreshStatus() {
        var new: Status
        if !AXIsProcessTrusted() {
            // A tap created under a revoked grant never delivers again; drop it
            // so a fresh one is created once permission is back.
            if let tap = eventTap { CFMachPortInvalidate(tap); eventTap = nil }
            new = .noPermission
        } else {
            if eventTap == nil { setupEventTap() }
            if let tap = eventTap {
                if !CGEvent.tapIsEnabled(tap: tap) {
                    log.info("event tap was disabled — re-enabling")
                    CGEvent.tapEnable(tap: tap, enable: true)
                }
                new = CGEvent.tapIsEnabled(tap: tap) ? .active : .tapFailed
            } else {
                new = .tapFailed
            }
        }
        if new == .active && !isClickToMinimizeEnabled { new = .paused }
        if new != status { status = new }
    }

    func setupEventTap() {
        let eventMask: CGEventMask = (1 << CGEventType.leftMouseDown.rawValue) // Capture only left mouse clicks
        
        // Create the event tap
        guard let eventTap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .tailAppendEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: { (proxy, type, event, refcon) -> Unmanaged<CGEvent>? in
                // Retrieve the AppDelegate from refcon
                let appDelegate = Unmanaged<AppDelegate>.fromOpaque(refcon!).takeUnretainedValue()
                return AppDelegate.eventTapCallback(proxy: proxy, type: type, event: event, appDelegate: appDelegate)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque() // Pass the AppDelegate as userInfo
        ) else {
            log.error("failed to create event tap — accessibility permission missing?")
            return
        }

        let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)

        self.eventTap = eventTap
        log.info("event tap installed")
    }

    static func eventTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent?, appDelegate: AppDelegate) -> Unmanaged<CGEvent>? {
        guard let event = event else { return nil }

        // macOS disables a tap whose callback was too slow, or during secure
        // input. Without this the app silently stops working until relaunch.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = appDelegate.eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }

        // Only minimize when the user clicks the dock icon of the already-active app
        // (matching the Windows-taskbar behaviour). Otherwise let the default click through.
        // Dock hit-test comes first: it only talks to the Dock, so ordinary
        // clicks never wait on a (possibly hung) frontmost app.
        guard appDelegate.isClickToMinimizeEnabled,
              let app = AppDelegate.runningApp(atDockPoint: event.location),
              app.isActive, !app.isHidden,
              !appDelegate.isFrontmostAppFullscreen() else {
            return Unmanaged.passUnretained(event)
        }

        let minimized = AppDelegate.minimizeAppWindows(for: app)
        if minimized {
            log.debug("minimized windows for: \(app.localizedName ?? "Unknown", privacy: .public)")
            return nil
        }
        return Unmanaged.passUnretained(event)
    }

    /// The running app whose Dock icon is at `point`, asked live from the Dock's
    /// accessibility tree (no cached rects, no AppleScript, no name matching).
    static func runningApp(atDockPoint point: CGPoint) -> NSRunningApplication? {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return nil }
        let dockElement = AXUIElementCreateApplication(dock.processIdentifier)
        AXUIElementSetMessagingTimeout(dockElement, axTimeout)

        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(dockElement, Float(point.x), Float(point.y), &hit) == .success,
              let item = hit else { return nil }

        var subrole: CFTypeRef?, urlRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(item, kAXSubroleAttribute as CFString, &subrole) == .success,
              subrole as? String == "AXApplicationDockItem",
              AXUIElementCopyAttributeValue(item, kAXURLAttribute as CFString, &urlRef) == .success,
              let url = (urlRef as? URL)?.standardizedFileURL else { return nil }

        return NSWorkspace.shared.runningApplications.first { $0.bundleURL?.standardizedFileURL == url }
    }

    static func minimizeAppWindows(for app: NSRunningApplication) -> Bool {
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, axTimeout)
        var windowsRef: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef)
        
        guard result == .success, let windows = windowsRef as? [AXUIElement] else {
            return false
        }
        
        var minimizedAny = false
        for window in windows {
            var minimizedRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimizedRef) == .success,
               let isMinimized = minimizedRef as? Bool, isMinimized == false {
                
                let setStatus = AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, true as CFTypeRef)
                if setStatus == .success {
                    minimizedAny = true
                }
            }
        }
        return minimizedAny
    }

    /// True if the frontmost (non-Click2Minimize) app has at least one fullscreen window.
    /// We don't want to click-minimize a fullscreen window — that interrupts the user.
    private func isFrontmostAppFullscreen() -> Bool {
        guard let frontApp = NSWorkspace.shared.frontmostApplication else { return false }
        let element = AXUIElementCreateApplication(frontApp.processIdentifier)
        AXUIElementSetMessagingTimeout(element, AppDelegate.axTimeout)

        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement] else {
            return false
        }

        for window in windows {
            var fullscreenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &fullscreenRef) == .success,
               let isFullscreen = fullscreenRef as? Bool, isFullscreen {
                return true
            }
        }
        return false
    }

    func registerLoginItem() {
        do {
            if SMAppService.mainApp.status != .enabled {
                try SMAppService.mainApp.register()
            }
        } catch {
            log.error("registerLoginItem: \(error.localizedDescription, privacy: .public)")
        }
    }

    @objc func updateClickToHideState(_ notification: Notification) {
        if let enabled = notification.object as? Bool {
            isClickToMinimizeEnabled = enabled
            // Save the new state to UserDefaults
            UserDefaults.standard.set(enabled, forKey: "ClickToMinimizeEnabled")
            refreshStatus()
        }
    }

    func isAccessibilityEnabled() -> Bool {
        return AXIsProcessTrusted()
    }

    func promptForAccessibilityPermission() {
        let alert = NSAlert()
        alert.messageText = "Accessibility Permission Required"
        alert.informativeText = 
        """
        To allow Click2Minimize to control the system dock, please enable accessibility permissions for it in System Preferences.

        It starts working automatically once permission is granted.
        """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Preferences")

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            openAccessibilityPreferences()
        }
    }

    func openAccessibilityPreferences() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }

    func checkForUpdates() {
        let url = URL(string: "https://api.github.com/repos/hatimhtm/Click2Minimize/releases/latest")!
        let task = URLSession.shared.dataTask(with: url) { data, response, error in
            guard let data = data, error == nil else {
                log.error("checkForUpdates: \(error?.localizedDescription ?? "unknown error", privacy: .public)")
                return
            }
            if let releaseInfo = try? JSONDecoder().decode(Release.self, from: data) {
                // Compare with current version and prompt user if an update is available
                if self.isNewerVersion(releaseInfo.tag_name, currentVersion: self.currentVersion) {
                    DispatchQueue.main.async {
                        self.promptUserToUpdate(releaseInfo)
                    }
                }
            }
        }
        task.resume()
    }

    private func isNewerVersion(_ newVersion: String, currentVersion: String) -> Bool {
        let newVersionComponents = newVersion.split(separator: ".").map { Int($0) ?? 0 }
        let currentVersionComponents = currentVersion.split(separator: ".").map { Int($0) ?? 0 }

        for (new, current) in zip(newVersionComponents, currentVersionComponents) {
            if new > current {
                return true
            } else if new < current {
                return false
            }
        }
        return newVersionComponents.count > currentVersionComponents.count
    }

    private func promptUserToUpdate(_ releaseInfo: Release) {
        let alert = NSAlert()
        alert.messageText = "Update Available"
        alert.informativeText = "A new version \(releaseInfo.tag_name) is available. Would you like to update?"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Update")
        alert.addButton(withTitle: "Cancel")

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            // Fetch the latest DMG URL from the release info
            fetchLatestDMG(releaseInfo: releaseInfo)
        }
    }

    private func fetchLatestDMG(releaseInfo: Release) {
        let url = URL(string: "https://api.github.com/repos/hatimhtm/Click2Minimize/releases/latest")!
        let task = URLSession.shared.dataTask(with: url) { data, response, error in
            guard let data = data, error == nil else {
                log.error("fetchLatestDMG: \(error?.localizedDescription ?? "unknown error", privacy: .public)")
                return
            }
            
            if let json = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any],
               let assets = json["assets"] as? [[String: Any]] {
                for asset in assets {
                    if let downloadURL = asset["browser_download_url"] as? String,
                       let name = asset["name"] as? String,
                       name.hasSuffix(".dmg") {
                        self.downloadDMG(from: downloadURL)
                        break
                    }
                }
            }
        }
        task.resume()
    }

    private func downloadDMG(from urlString: String) {
        guard let url = URL(string: urlString) else { return }

        let task = URLSession.shared.downloadTask(with: url) { localURL, response, error in
            guard let localURL = localURL, error == nil else {
                log.error("downloadDMG: \(error?.localizedDescription ?? "unknown error", privacy: .public)")
                self.openBrowserForManualUpgrade()
                return
            }

            let mountTask = Process()
            mountTask.launchPath = "/usr/bin/hdiutil"
            mountTask.arguments = ["attach", localURL.path]

            mountTask.terminationHandler = { process in
                if process.terminationStatus == 0 {
                    let mountedVolumePath = "/Volumes/Click2Minimize"
                    let appDestinationURL = URL(fileURLWithPath: "/Applications/Click2Minimize.app")

                    do {
                        let appSourceURL = URL(fileURLWithPath: "\(mountedVolumePath)/Click2Minimize.app")
                        if FileManager.default.fileExists(atPath: appDestinationURL.path) {
                            try FileManager.default.removeItem(at: appDestinationURL)
                        }
                        try FileManager.default.copyItem(at: appSourceURL, to: appDestinationURL)
                        log.info("installed Click2Minimize to /Applications")

                        DispatchQueue.main.async { self.promptUserToRelaunch() }
                    } catch {
                        log.error("copy to /Applications failed: \(error.localizedDescription, privacy: .public)")
                        self.openBrowserForManualUpgrade()
                    }

                    let unmountTask = Process()
                    unmountTask.launchPath = "/usr/bin/hdiutil"
                    unmountTask.arguments = ["detach", mountedVolumePath]
                    unmountTask.launch()
                    unmountTask.waitUntilExit()
                } else {
                    log.error("failed to mount DMG")
                    self.openBrowserForManualUpgrade()
                }
            }

            mountTask.launch()
        }
        task.resume()
    }

    private func openBrowserForManualUpgrade() {
        if let url = URL(string: "https://github.com/hatimhtm/Click2Minimize/releases") {
            NSWorkspace.shared.open(url)
        }
    }

    private func promptUserToRelaunch() {
        let alert = NSAlert()
        alert.messageText = "Update Successful"
        alert.informativeText = "The application has been successfully updated."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Relaunch")

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            let appURL = URL(fileURLWithPath: "/Applications/Click2Minimize.app")
            NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            NSApplication.shared.terminate(nil)
        }
    }

    struct Release: Codable {
        let tag_name: String
    }
}
